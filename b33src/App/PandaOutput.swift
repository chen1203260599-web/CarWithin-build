// SPDX-FileCopyrightText: 2026 CarWithin contributors
// SPDX-License-Identifier: AGPL-3.0-only
//
// 熊猫车机输出（PandaPlay+ / EasyConn）。
//
// 本文件是按逆向结果重建的实验性实现：类名、方法边界、配置字段与端口来自
// CarWithinPanda 1.0.9(285) 的 Swift 符号表和明文日志，报文格式（握手文本、
// 包头、命令字、触控布局）属于**推测**，未经真机验证。默认不影响其它输出通道，
// 只在设置里选择「熊猫车机」时才启动。
//
// 与上游 1.0.5 时代的 Panda 实现对应的三块：
//   PandaEasyConn   —— EasyConn 传输：控制面 10921、媒体面 10922、探测 10920
//   PandaTranscoder —— 解码 CarPlay 码流，按车机尺寸用 CoreImage 缩放后重编 H.264
//   PandaBitReader  —— 位流读取工具（SPS 解析辅助）

import Foundation
import Network
import VideoToolbox
import CoreImage
import CoreVideo
import CoreGraphics

// MARK: - 位流读取

final class PandaBitReader {
    private let bytes: [UInt8]
    private var bitOffset = 0

    init(_ data: Data) { bytes = [UInt8](data) }

    var isAtEnd: Bool { bitOffset >= bytes.count * 8 }

    func readBit() -> UInt8? {
        guard bitOffset < bytes.count * 8 else { return nil }
        let byte = bytes[bitOffset >> 3]
        let bit: UInt8 = (byte >> (7 - UInt8(bitOffset & 7))) & 1
        bitOffset += 1
        return bit
    }

    func readBits(_ count: Int) -> UInt32? {
        var value: UInt32 = 0
        for _ in 0..<count {
            guard let bit = readBit() else { return nil }
            value = (value << 1) | UInt32(bit)
        }
        return value
    }

    /// 跳过 Exp-Golomb 编码的无符号整数，返回其值。
    func readUE() -> UInt32? {
        var zeros = 0
        while let bit = readBit(), bit == 0 {
            zeros += 1
            if zeros > 31 { return nil }
        }
        guard zeros <= 31 else { return nil }
        guard let remainder = readBits(zeros) else { return nil }
        return ((1 << zeros) - 1) + remainder
    }

    func skipBits(_ count: Int) { bitOffset = min(bitOffset + count, bytes.count * 8) }
}

// MARK: - 转码

/// 把 CarPlay 的 H.264 码流解码成画面，缩放后按车机尺寸重新编码。
final class PandaTranscoder {
    private let queue = DispatchQueue(label: "CarWithin.panda.transcode", qos: .userInitiated)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var decoder: TailingH264Decoder?
    private var encoder: H264Encoder?
    private var parameters = VideoParameterSets(codec: .h264)
    private var renderBuffer: CVPixelBuffer?

    private var active = false
    private var waitingForIDR = true
    private var encodeCount = 0
    private var keyframeCount = 0
    private var lastFailure: String?

    private(set) var outWidth: Int
    private(set) var outHeight: Int

    var onFrame: ((Data, Bool) -> Void)?
    var onKeyframeRequest: (() -> Void)?
    var onLog: ((String) -> Void)?

    init(width: Int, height: Int) {
        outWidth = max(64, width)
        outHeight = max(64, height)
    }

    func setActive(_ value: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.active = value
            if !value {
                self.decoder?.invalidate(); self.decoder = nil
                self.encoder?.invalidate(); self.encoder = nil
                self.renderBuffer = nil
                self.waitingForIDR = true
            }
        }
    }

    func setSize(width: Int, height: Int) {
        queue.async { [weak self] in
            guard let self else { return }
            self.outWidth = max(64, width)
            self.outHeight = max(64, height)
            self.renderBuffer = nil
            self.encoder?.invalidate(); self.encoder = nil
        }
    }

    func append(_ data: Data, keyframe: Bool) {
        queue.async { [weak self] in
            guard let self, self.active else { return }
            do {
                let units = try AnnexB.units(in: data)
                var pictures: [Data] = []
                var changed = false
                for unit in units {
                    if VideoCodec.h264.parameterSet(unit) != nil {
                        if self.parameters.absorb(unit) { changed = true }
                    } else {
                        pictures.append(unit)
                    }
                }
                if self.parameters.isComplete, self.decoder == nil || changed {
                    guard keyframe else { self.onKeyframeRequest?(); return }
                    self.decoder?.invalidate()
                    self.decoder = try TailingH264Decoder(
                        configuration: self.parameters.decoderConfigurationRecord(),
                        output: { [weak self] buffer in self?.encode(buffer) },
                        failure: { [weak self] error in self?.fail(error) })
                    self.onLog?("[panda] 转码解码器已按 CarPlay 参数集重建")
                    self.waitingForIDR = true
                }
                guard let decoder = self.decoder, !pictures.isEmpty else { return }
                if self.waitingForIDR, !keyframe {
                    self.onKeyframeRequest?()
                    return
                }
                self.waitingForIDR = false
                try decoder.decode(AnnexB.lengthPrefixed(pictures),
                                   presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000),
                                   isKeyframe: keyframe)
            } catch {
                self.fail(error)
            }
        }
    }

    private func fail(_ error: Error) {
        let text = String(describing: error.localizedDescription)
        if text != lastFailure {
            lastFailure = text
            onLog?("[panda] 转码失败：\(text)")
        }
        waitingForIDR = true
        onKeyframeRequest?()
    }

    private func encode(_ buffer: CVPixelBuffer) {
        guard active else { return }
        let source = CIImage(cvPixelBuffer: buffer)
        let sourceWidth = source.extent.width
        let sourceHeight = source.extent.height
        guard sourceWidth > 0, sourceHeight > 0 else { return }

        if encoder == nil {
            do {
                encoder = try H264Encoder(width: outWidth, height: outHeight, fps: 30,
                                          bitrate: max(800_000, outWidth * outHeight * 3),
                                          output: { [weak self] result in
                                              guard let self else { return }
                                              switch result {
                                              case .success(let frame):
                                                  self.encodeCount += 1
                                                  if frame.isKeyframe { self.keyframeCount += 1 }
                                                  self.onFrame?(frame.data, frame.isKeyframe)
                                              case .failure(let error):
                                                  // 编码器主动丢帧是正常现象，只在非丢帧错误时记录。
                                                  if let typed = error as? H264EncoderError, case .frameDropped = typed { return }
                                                  self.onLog?("[panda] 转码编码失败：\(error.localizedDescription)")
                                              }
                                          })
            } catch {
                onLog?("[panda] 转码编码器创建失败：\(String(describing: error.localizedDescription))")
                return
            }
        }
        guard let encoder else { return }

        if renderBuffer == nil || CVPixelBufferGetWidth(renderBuffer!) != outWidth
            || CVPixelBufferGetHeight(renderBuffer!) != outHeight {
            var created: CVPixelBuffer?
            let attributes: [CFString: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                kCVPixelBufferMetalCompatibilityKey: true
            ]
            let status = CVPixelBufferCreate(kCFAllocatorDefault, outWidth, outHeight,
                                             kCVPixelFormatType_32BGRA, attributes as CFDictionary, &created)
            guard status == kCVReturnSuccess, let created else { return }
            renderBuffer = created
        }
        guard let target = renderBuffer else { return }

        CVPixelBufferLockBaseAddress(target, [])
        if let base = CVPixelBufferGetBaseAddress(target) {
            memset(base, 0, CVPixelBufferGetDataSize(target))
        }
        CVPixelBufferUnlockBaseAddress(target, [])

        let scale = min(CGFloat(outWidth) / sourceWidth, CGFloat(outHeight) / sourceHeight)
        let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let dx = (CGFloat(outWidth) - sourceWidth * scale) / 2
        let dy = (CGFloat(outHeight) - sourceHeight * scale) / 2
        let placed = scaled.transformed(by: CGAffineTransform(translationX: dx, y: dy))
        context.render(placed, to: target,
                       bounds: CGRect(x: 0, y: 0, width: outWidth, height: outHeight),
                       colorSpace: CGColorSpaceCreateDeviceRGB())

        do {
            try encoder.encode(target,
                               presentationTime: CMTime(value: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000),
                                                        timescale: 1_000_000),
                               forceKeyframe: waitingForIDR)
        } catch {
            onLog?("[panda] 转码编码失败：\(error.localizedDescription)")
        }
    }
}

// MARK: - EasyConn 传输

/// 把自己伪装成 EasyConn 的安卓手机端，把 CarPlay 画面推给「熊猫 Play+」车机。
///
/// 报文布局是逆向推测的：`"PNDR"` 魔数 + UInt32 命令字 + UInt32 长度 + 包体。
/// 命令字取自安装包里出现的常量；真机若不应答，只需要改这一处帧封装。
final class PandaEasyConn {
    static let probePort: UInt16 = 10920
    static let controlPort: UInt16 = 10921
    static let mediaPort: UInt16 = 10922

    private static let magic: UInt32 = 0x504E_4452   // "PNDR"
    private enum Command: UInt32 {
        case hello = 0x0001_0001
        case video = 0x0001_0011
        case touch = 0x0001_0021
        case mirrorOn = 0x0001_03F1
        case control = 0x0001_0451
        case keyframe = 0x0002_0001
    }

    private let queue = DispatchQueue(label: "CarWithin.panda", qos: .userInitiated)
    private var transcoder: PandaTranscoder?
    private var control: NWConnection?
    private var media: NWConnection?
    private var running = false
    private var generation = UUID()
    private var host = ""
    private var localIP: String?
    private var controlPort: UInt16 = 10921
    private var mediaPort: UInt16 = 10922
    private var probePort: UInt16 = 10920
    private var lastState = ""
    private var framesSent = 0
    private var lastLog = Date.distantPast

    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onTouches: (([TouchPoint]) -> Void)?
    var onControl: ((CarPlayControl) -> Void)?
    var onKeyframeRequest: ((String) -> Void)?

    func start(host: String, localIP: String?, width: Int, height: Int, fps: Int, ports: [UInt16]? = nil) {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            publish("[panda] 未填写车机 IP，已跳过熊猫输出")
            return
        }
        queue.async { [weak self] in
            guard let self else { return }
            self.stopOnQueue()
            self.running = true
            self.host = trimmed
            self.localIP = localIP
            if let ports, ports.count >= 2 {
                self.controlPort = ports[0]
                self.mediaPort = ports[1]
                self.probePort = ports.count > 2 ? ports[2] : Self.probePort
            }
            let run = UUID()
            self.generation = run

            let transcoder = PandaTranscoder(width: width, height: height)
            transcoder.onLog = { [weak self] in self?.publish($0) }
            transcoder.onKeyframeRequest = { [weak self] in self?.send(command: .keyframe, body: Data(), on: nil) }
            transcoder.onFrame = { [weak self] data, keyframe in
                self?.sendFrame(data, keyframe: keyframe)
            }
            transcoder.setActive(true)
            self.transcoder = transcoder

            self.publish("[panda] 正在连接熊猫车机 \(trimmed)")
            self.publish("[panda] 转码目标尺寸 \(width)×\(height) @ \(fps) FPS")
            self.connectControl(run: run)
            self.connectMedia(run: run)
        }
    }

    func stop() {
        queue.async { [weak self] in self?.stopOnQueue() }
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { return }
        transcoder?.append(data, keyframe: keyframe)
    }

    // MARK: 连接

    private func stopOnQueue() {
        running = false
        generation = UUID()
        transcoder?.setActive(false)
        transcoder = nil
        control?.cancel(); control = nil
        media?.cancel(); media = nil
        framesSent = 0
    }

    private func connectControl(run: UUID) {
        let connection = makeConnection(port: controlPort)
        control = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, self.generation == run else { return }
            switch state {
            case .ready:
                self.publish("[panda] 控制通道已连接 \(self.host):\(self.controlPort)")
                self.handshake(run: run)
                self.receiveControl(run: run)
            case .failed(let error):
                self.publish("[panda] 控制通道失败：\(error.localizedDescription)")
            case .waiting(let error):
                self.publish("[panda] 控制通道等待：\(error.localizedDescription)")
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func connectMedia(run: UUID) {
        let connection = makeConnection(port: mediaPort)
        media = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self, self.generation == run else { return }
            switch state {
            case .ready:
                self.publish("[panda] 媒体通道已连接 \(self.host):\(self.mediaPort)")
            case .failed(let error):
                self.publish("[panda] 媒体通道失败：\(error.localizedDescription)")
            default: break
            }
        }
        connection.start(queue: queue)
    }

    private func makeConnection(port: UInt16) -> NWConnection {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        return NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: parameters)
    }

    /// EasyConn 握手：安装包里出现的 `v4=PandaPlay+ 形态 sf=0 code=1` 与安卓客户端标识。
    private func handshake(run: UUID) {
        var body = Data()
        let lines = [
            "v4=PandaPlay+",
            "sf=0 code=1",
            "phoneType=Android",
            "packageName=net.easyconn.carman.neutral",
            "supportH264IFrame=1",
            "supportScreenMirroring=1",
            "supportScreenTouch=1",
            "appVersionFingerPrint=\(Bundle.main.bundleIdentifier ?? "CarWithin")/\(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0")"
        ]
        body.append(contentsOf: Array(lines.joined(separator: "\n").utf8))
        send(command: .hello, body: body, on: control)
        send(command: .mirrorOn, body: Data(), on: control)
    }

    private func sendFrame(_ data: Data, keyframe: Bool) {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.send(command: .video, body: data, on: self.media)
            self.framesSent += 1
            if keyframe || self.framesSent % 60 == 0 {
                self.publish("[panda] 转码送出 \(self.framesSent) 帧\(keyframe ? "（关键帧）" : "")")
            }
        }
    }

    private func send(command: Command, body: Data, on connection: NWConnection?) {
        guard let connection else { return }
        var packet = Data()
        packet.appendBE32(Self.magic)
        packet.appendBE32(command.rawValue)
        packet.appendBE32(UInt32(body.count))
        packet.append(body)
        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            if let error { self?.publish("[panda] 发送失败：\(error.localizedDescription)") }
        })
    }

    // MARK: 接收

    private func receiveControl(run: UUID) {
        control?.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, self.generation == run, self.running else { return }
            if let data, !data.isEmpty { self.handleControl(data) }
            if let error {
                self.publish("[panda] 控制通道断开：\(error.localizedDescription)")
                return
            }
            if isComplete { return }
            self.receiveControl(run: run)
        }
    }

    private func handleControl(_ data: Data) {
        // 命令字在 0…8 字节内，触控包取命令字 0x00010021。
        var buffer = data
        while buffer.count >= 12 {
            let magic = buffer.readBE32(at: 0)
            let command = buffer.readBE32(at: 4)
            let length = Int(buffer.readBE32(at: 8))
            guard magic == Self.magic, length >= 0, buffer.count >= 12 + length else { break }
            let body = buffer.subdata(in: 12..<(12 + length))
            buffer.removeSubrange(0..<(12 + length))
            switch command {
            case Command.touch.rawValue:
                absorbTouch(body)
            case Command.keyframe.rawValue, Command.control.rawValue:
                onKeyframeRequest?("[panda] 车机请求关键帧")
            default:
                break
            }
        }
    }

    /// 触控包推测布局：`count` + 每指 `id/phase/x/y`，坐标为 0…9999 归一化。
    private func absorbTouch(_ body: Data) {
        guard let count = body.first, count > 0, count <= 10 else { return }
        let stride = 6
        guard body.count >= 1 + Int(count) * stride else { return }
        var points: [TouchPoint] = []
        for index in 0..<Int(count) {
            let base = 1 + index * stride
            let id = Int(body[body.startIndex + base])
            let phase = body[body.startIndex + base + 1]
            let x = Double(body.readBE16(at: base + 2)) / 9999.0
            let y = Double(body.readBE16(at: base + 4)) / 9999.0
            guard phase != 0 else { continue }
            points.append(TouchPoint(id: id, x: min(max(x, 0), 1), y: min(max(y, 0), 1)))
        }
        if !points.isEmpty { onTouches?(points) }
    }

    // MARK: 状态

    private func publish(_ message: String) {
        onLog?(message)
        let state = message.replacingOccurrences(of: "[panda] ", with: "")
        if state != lastState {
            lastState = state
            onState?(state)
        }
    }
}

// MARK: - 小工具

private extension Data {
    mutating func appendBE32(_ value: UInt32) {
        append(contentsOf: [UInt8(value >> 24 & 0xff), UInt8(value >> 16 & 0xff),
                            UInt8(value >> 8 & 0xff), UInt8(value & 0xff)])
    }

    func readBE32(at offset: Int) -> UInt32 {
        guard offset + 4 <= count else { return 0 }
        let start = index(startIndex, offsetBy: offset)
        return (UInt32(self[start]) << 24) | (UInt32(self[start + 1]) << 16)
            | (UInt32(self[start + 2]) << 8) | UInt32(self[start + 3])
    }

    func readBE16(at offset: Int) -> UInt16 {
        guard offset + 2 <= count else { return 0 }
        let start = index(startIndex, offsetBy: offset)
        return (UInt16(self[start]) << 8) | UInt16(self[start + 1])
    }
}
