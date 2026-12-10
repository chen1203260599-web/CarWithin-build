// Adapted from xmz28/ninebot_pro.
import AVFoundation
import Foundation
import VideoToolbox

struct H264EncodedFrame {
    let data: Data
    let isKeyframe: Bool
    let presentationTime: CMTime
}

private final class H264CallbackBox {
    var handler: ((Result<H264EncodedFrame, Error>) -> Void)?
}

private let h264CompressionCallback: VTCompressionOutputCallback = { reference, _, status, infoFlags, sampleBuffer in
    guard let reference else { return }
    let box = Unmanaged<H264CallbackBox>.fromOpaque(reference).takeUnretainedValue()
    guard status == noErr else {
        box.handler?(.failure(H264EncoderError.compression(status)))
        return
    }
    // RealTime + 码率上限下，VideoToolbox 会主动丢帧并回调空 sampleBuffer，这是正常行为
    if infoFlags.contains(.frameDropped) || sampleBuffer == nil {
        box.handler?(.failure(H264EncoderError.frameDropped))
        return
    }
    guard let sampleBuffer, CMSampleBufferDataIsReady(sampleBuffer) else {
        box.handler?(.failure(H264EncoderError.missingSampleBuffer))
        return
    }

    do {
        // NotSync 位于"样本附件数组"中，不是 CMSampleBuffer 级附件；
        // 用 CMGetAttachment 读永远是 nil，会把每个 P 帧都当成关键帧发给仪表
        var notSync = false
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[CFString: Any]],
           let first = attachments.first {
            notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        }
        let isKeyframe = !notSync

        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            throw H264EncoderError.missingBlockBuffer
        }
        let length = CMBlockBufferGetDataLength(blockBuffer)
        var avcc = Data(count: length)
        let copyStatus = avcc.withUnsafeMutableBytes { bytes in
            guard let destination = bytes.baseAddress else { return kCMBlockBufferBadCustomBlockSourceErr }
            return CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: length,
                destination: destination
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { throw H264EncoderError.blockCopy(copyStatus) }
        var annexB = try H264AnnexB.convertFromAVCC(avcc)

        if isKeyframe, let format = CMSampleBufferGetFormatDescription(sampleBuffer) {
            var parameterSets = Data()
            var parameterSetCount = 0
            var nalHeaderLength: Int32 = 0
            for index in 0..<2 {
                var pointer: UnsafePointer<UInt8>?
                var size = 0
                let parameterStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format,
                    parameterSetIndex: index,
                    parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: &parameterSetCount,
                    nalUnitHeaderLengthOut: &nalHeaderLength
                )
                if parameterStatus == noErr, let pointer, size > 0 {
                    parameterSets.append(contentsOf: [0, 0, 0, 1])
                    parameterSets.append(pointer, count: size)
                }
            }
            if !H264AnnexB.containsNAL(type: 7, in: annexB) || !H264AnnexB.containsNAL(type: 8, in: annexB) {
                annexB = parameterSets + annexB
            }
        }

        guard !isKeyframe || (
            H264AnnexB.containsNAL(type: 7, in: annexB) &&
            H264AnnexB.containsNAL(type: 8, in: annexB)
        ) else {
            throw H264EncoderError.missingParameterSets
        }
        box.handler?(.success(H264EncodedFrame(
            data: annexB,
            isKeyframe: isKeyframe,
            presentationTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        )))
    } catch {
        box.handler?(.failure(error))
    }
}

final class H264Encoder {
    private var session: VTCompressionSession?
    private let callbackBox = H264CallbackBox()
    private let fps: Int
    /// 高像素密度仪表（2048×968 的 2 倍屏）文字边缘对量化更敏感；打开后不再让编码器优先速度。
    private let prioritizeQuality: Bool
    /// 是否让编码器自己按 1 秒节奏插入 IDR。熊猫链路必须关掉：
    /// 它每秒一个 90KB 级别的 IDR，车机解码器被反复重建，5~6 秒必断。
    private let automaticKeyframes: Bool
    /// 单帧/单秒字节上限。车载解码器普遍是 64KB 接收缓冲，超过就 RST。
    private let maxBytesPerSecond: Int?
    /// build 67：兜底模式。VT 的参数组合在部分机型/帧率下会在 PrepareToEncodeFrames 阶段
    /// 直接回 -12902（参数错误），整场一帧都发不出去 —— v66 就是这样彻底没画面的。
    /// 兜底模式只设最必需的几项，宁可画质差，也必须保证编码器能起来。
    private let safeMode: Bool
    /// QP 下界：全帧内模式每帧都是 IDR，必须靠它把单帧体积摁进车机 64KB 缓冲。
    private let minQP: Int
    /// QP 上限：越小画面越细，但单帧体积越大（车机 64KB 缓冲是硬顶）。
    private let maxQP: Int

    init(width: Int, height: Int, fps: Int, bitrate: Int, prioritizeQuality: Bool = false,
         automaticKeyframes: Bool = true,
         maxBytesPerSecond: Int? = nil,
         minQP: Int = 34,
         maxQP: Int = 45,
         safeMode: Bool = false,
         profileLevel: CFString = kVTProfileLevel_H264_Baseline_AutoLevel,
         output: @escaping (Result<H264EncodedFrame, Error>) -> Void) throws {
        self.fps = fps
        self.prioritizeQuality = prioritizeQuality
        self.automaticKeyframes = automaticKeyframes
        self.maxBytesPerSecond = maxBytesPerSecond
        self.safeMode = safeMode
        self.minQP = minQP
        self.maxQP = maxQP
        callbackBox.handler = output

        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        func create(_ specification: CFDictionary?) -> (OSStatus, VTCompressionSession?) {
            var created: VTCompressionSession?
            let status = VTCompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                width: Int32(width),
                height: Int32(height),
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: specification,
                imageBufferAttributes: attributes as CFDictionary,
                compressedDataAllocator: nil,
                outputCallback: h264CompressionCallback,
                refcon: Unmanaged.passUnretained(callbackBox).toOpaque(),
                compressionSessionOut: &created
            )
            return (status, created)
        }
        // 不使用 kVTVideoEncoderSpecification_EnableLowLatencyRateControl：实测它把 SPS 改成
        // max_num_ref_frames=5 并带 VUI，与官方 iOS 码流（refs=1、无 VUI）不同，且手机端编码耗时没有下降
        let (status, created) = create(nil)
        guard status == noErr, let created else { throw H264EncoderError.create(status) }
        session = created
        do {
            try configure(created, bitrate: bitrate, profileLevel: profileLevel)
        } catch {
            VTCompressionSessionInvalidate(created)
            session = nil
            throw error
        }
    }

    private func configure(_ created: VTCompressionSession, bitrate: Int, profileLevel: CFString) throws {
        do {
            try set(kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            try set(kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
            try set(kVTCompressionPropertyKey_ProfileLevel, value: profileLevel)
            try set(kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
            try set(kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
            // 关键帧节奏由 MirrorSession 每 0.5 秒强制请求（与官方 iOS 抓包、Android 版一致）；
            // 这里的 1 秒只是兜底，避免两套计时错开导致每秒 3–4 个关键帧
            if safeMode {
                try? set(kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (fps * 90) as CFNumber)
                try? set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 90 as CFNumber)
                try? set(kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
                try? set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
                let safePrepare = VTCompressionSessionPrepareToEncodeFrames(created)
                guard safePrepare == noErr else { throw H264EncoderError.prepare(safePrepare) }
                return
            }
            if automaticKeyframes {
                try set(kVTCompressionPropertyKey_MaxKeyFrameInterval, value: fps as CFNumber)
                try set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 1 as CFNumber)
            } else {
                // build 65：原来这里给 0（想表达「不自动插 IDR」），但 VT 把 0 当默认值处理，
                // v64 日志里就是每 1.6 秒自插一颗 15~19KB 的 IDR（触发=VT自插）。
                // 熊猫同一台车机上大关键帧 80 秒才一颗，这里按 90 秒给明确值压住它。
                try? set(kVTCompressionPropertyKey_MaxKeyFrameInterval, value: (fps * 90) as CFNumber)
                try? set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 90 as CFNumber)
            }
            // 硬上限等于平均码率时，每秒一次的关键帧会把预算吃光，紧随其后的帧被丢弃，
            // 表现为每秒卡顿一下。留 1.5 倍余量吸收关键帧峰值。
            // 改成恒定码率（CBR）：熊猫 1.0.7 首帧只有 1580~24KB，我们这边首帧一路涨到 51KB，
            // 车载解码器吃不下这种超大的 IDR，几秒后就把 10920/10921 一起 RST（日志里还带 -12903 编码器故障）。
            // CBR 会把关键帧也压进每秒预算内，帧大小分布贴近熊猫。
            // 不设 ConstantBitRate：CBR 模式下 VideoToolbox 会往帧里塞 filler 数据（NAL 12，
            // 日志里出现过 NAL=[1,12]），部分车载解码器不认这种填充单元。改用平均码率 + 每秒上限。
            // 车机缓冲是 64KB 一级的：熊猫 1.1.7 长跑 3 万帧里最大的关键帧 54480 字节，
            // 我们这边一遇场景变化就冒出 107776 字节的 IDR，紧跟其后就 RST。
            // build 63：窗口从 1 秒缩到 0.25 秒。真机日志里 IDR 越编越大（58KB → 129KB），
            // 就是因为 CBR 把前几秒攒下的预算一次性给了那个关键帧。窗口缩到 0.25 秒后，
            // 单帧爆发上限被硬限在 bitrate/32（1.5Mbps 时约 47KB），车机 64KB 的帧缓冲不会被顶穿。
            let byteLimit = max(1, maxBytesPerSecond ?? (bitrate / 64))
            try set(kVTCompressionPropertyKey_DataRateLimits, value: [byteLimit, 0.125] as CFArray)
            // build 62：真机日志里每个 IDR 都是 85~138KB，而车机单帧缓冲只有 64KB 一级、
            // 熊猫同车机最大关键帧 54480 字节。平均码率管不到 IDR（IDR 可以无限超额），
            // 所以必须用 CBR + QP 下界两把锁把 IDR 摁进预算：
            //   · ConstantBitRate：让 VT 把关键帧也塞进每秒预算，超出的部分用 filler(NAL 12) 补，
            //     而 sendH264 已经在 strippedNALs 里把 NAL 12 剥掉，等于「补了但不占体积」。
            //   · MinAllowedFrameQP：给 QP 设下界，禁止编码器为了画面漂亮把单帧撑到 100KB+。
            try? set(kVTCompressionPropertyKey_ConstantBitRate, value: bitrate as CFNumber)
            // build 63：QP 下界从 26 提到 34。QP 是唯一真正管得住 IDR 体积的参数：
            // 26 时首帧 58KB、中途还能窜到 129KB；34 时实测同画面落在 25~35KB，正好在车机缓冲内。
            try? set(kVTCompressionPropertyKey_MinAllowedFrameQP, value: minQP as CFNumber)
            try? set(kVTCompressionPropertyKey_MaxAllowedFrameQP, value: maxQP as CFNumber)
            // 注意：这里绝对不能设 AllowTemporalCompression=false。
            // H.264 的“时间预测”就是 P 帧本身，关掉它等于强制每一帧都编成 I 帧：
            // 实测 30fps 下每秒 30 个 IDR+SPS/PPS、每帧都吃满码率预算（12502 字节×30），
            // 画面全糊（全帧内编码）、车机解码器每秒重建 30 次、几秒就 RST。
            // 熊猫 1.1.7 的长跑日志里 3 万帧只有 51 个大帧，就是靠长 GOP 的 P 帧撑起来的。
            // 低延迟：不缓存帧，尽量优先编码速度。部分设备不支持，失败时忽略。
            if prioritizeQuality {
                try? set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanFalse)
            } else {
                try? set(kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
                try? set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, value: kCFBooleanTrue)
            }
            // 延迟：无论画质优先与否都不缓帧。
            try? set(kVTCompressionPropertyKey_MaxFrameDelayCount, value: 0 as CFNumber)
            let prepareStatus = VTCompressionSessionPrepareToEncodeFrames(created)
            guard prepareStatus == noErr else { throw H264EncoderError.prepare(prepareStatus) }
        }
    }

    deinit { invalidate() }

    func encode(_ pixelBuffer: CVPixelBuffer, presentationTime: CMTime, forceKeyframe: Bool) throws {
        guard let session else { throw H264EncoderError.invalidated }
        var flags = VTEncodeInfoFlags()
        let properties: CFDictionary? = forceKeyframe
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            : nil
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTime,
            duration: CMTime(value: 1, timescale: CMTimeScale(fps)),
            frameProperties: properties,
            sourceFrameRefcon: nil,
            infoFlagsOut: &flags
        )
        guard status == noErr else { throw H264EncoderError.encode(status) }
    }

    /// 运行中改码率：VideoToolbox 的 AverageBitRate/DataRateLimits 在 IDR 上不生效，
    /// 只能靠整体压低码率把关键帧压下去（实测 900kbps 时 IDR 能冲到 90KB）。
    func updateBitrate(_ bitrate: Int) throws {
        guard let session else { throw H264EncoderError.invalidated }
        try set(kVTCompressionPropertyKey_AverageBitRate, value: bitrate as CFNumber)
        let byteLimit = max(1, min(maxBytesPerSecond ?? (bitrate / 64), bitrate / 64))
        try? set(kVTCompressionPropertyKey_DataRateLimits, value: [byteLimit, 0.125] as CFArray)
        try? set(kVTCompressionPropertyKey_ConstantBitRate, value: bitrate as CFNumber)
    }

    func complete() {
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
    }

    func invalidate() {
        guard let session else { return }
        VTCompressionSessionInvalidate(session)
        self.session = nil
        callbackBox.handler = nil
    }

    private func set(_ key: CFString, value: CFTypeRef) throws {
        guard let session else { throw H264EncoderError.invalidated }
        let status = VTSessionSetProperty(session, key: key, value: value)
        guard status == noErr else { throw H264EncoderError.property(key as String, status) }
    }
}

enum H264EncoderError: LocalizedError {
    case create(OSStatus)
    case property(String, OSStatus)
    case prepare(OSStatus)
    case encode(OSStatus)
    case compression(OSStatus)
    case blockCopy(OSStatus)
    case missingSampleBuffer
    case missingBlockBuffer
    case missingParameterSets
    case frameDropped
    case invalidated

    var errorDescription: String? {
        switch self {
        case .frameDropped: CWL("编码器丢弃了一帧")
        case .create(let code): CWL("无法创建 H.264 编码器（{1}）", [String(describing: code)])
        case .property(let key, let code): CWL("编码器不接受参数 {1}（{2}）", [String(describing: key), String(describing: code)])
        case .prepare(let code): CWL("H.264 编码器准备失败（{1}）", [String(describing: code)])
        case .encode(let code): CWL("提交 H.264 帧失败（{1}）", [String(describing: code)])
        case .compression(let code): CWL("H.264 压缩失败（{1}）", [String(describing: code)])
        case .blockCopy(let code): CWL("读取 H.264 输出失败（{1}）", [String(describing: code)])
        case .missingSampleBuffer: CWL("编码器没有返回有效帧")
        case .missingBlockBuffer: CWL("编码器输出缺少数据块")
        case .missingParameterSets: CWL("H.264 关键帧缺少 SPS/PPS")
        case .invalidated: CWL("H.264 编码器已停止")
        }
    }
}
