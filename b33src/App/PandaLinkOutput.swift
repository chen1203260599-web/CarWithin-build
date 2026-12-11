// SPDX-FileCopyrightText: 2026 CarWithin contributors
// SPDX-License-Identifier: AGPL-3.0-only
//
// 熊猫互联（PandaLink）输出。
//
// 移植自「熊猫互联」1.0.7(33) 的熊猫输出通道：车机侧走 EasyConn / PXC 回连协议
// （控制 10922、媒体 10921、视频 10920、探测 10930），手机负责监听这三个端口，
// 先向车机 10930 发一次探测，车机回连后再由它下发媒体配置并逐帧拉 H.264。
//
// 与 33 版原有的「熊猫车机」通道相比，这里有三处来自原包的行为：
//   1. 面板分 5 寸 / 8 寸两档，编码帧率跟车机上报的 fps 走；
//   2. 探测帧是表单编码（phoneType/packageName/support* 等），不是 JSON；
//   3. 身份里上报的 packageName 固定为 EasyConn 安卓端包名 net.easyconn.carman.neutral。
//      车机据此认为是官方安卓客户端，才会下发「手机互联」的媒体配置。
//
// 报文方向、端口和握手顺序沿用 PxcConnection（与春风 / EasyConn 车机同一套引擎），
// 未在本仓库做过真机验证；首次上车请保留日志，必要时导出 panda-link-cmds.json。

import Foundation

/// 熊猫互联的面板规格。宽度 / 高度只是探测前的预估，
/// 实际编码尺寸以车机在 10921 下发的媒体配置为准。
enum PandaLinkSize: Int, CaseIterable {
    case fiveInch = 0
    case eightInch = 1
    case wide1024 = 2
    /// 部分车机面板实际是 1024×500，「熊猫车机」通道就是按这个尺寸起流后长跑的。
    case wide500 = 3
    /// 1024×496 高画质档：码率 4 Mbit/s、QP 上界 36，用来换清晰度。
    case wide496HQ = 4

    var title: String {
        switch self {
        case .fiveInch: return CWL("牛牛 5 寸 800×480")
        case .eightInch: return CWL("牛牛 8 寸 1280×720")
        case .wide1024: return CWL("牛牛 1024×496")
        case .wide500: return CWL("牛牛 1024×500")
        case .wide496HQ: return CWL("牛牛 1024×496 高清")
        }
    }

    var width: Int {
        switch self {
        case .fiveInch: return 800
        case .eightInch: return 1280
        case .wide1024: return 1024
        case .wide500: return 1024
        case .wide496HQ: return 1024
        }
    }

    var height: Int {
        switch self {
        case .fiveInch: return 480
        case .eightInch: return 720
        case .wide1024: return 496
        case .wide500: return 500
        case .wide496HQ: return 496
        }
    }

    /// 车机没上报 fps 时的兜底值。
    var fps: Int {
        switch self {
        case .fiveInch: return 25
        case .eightInch: return 30
        case .wide1024: return 30
        case .wide500: return 30
        case .wide496HQ: return 30
        }
    }

    var bitrate: Int {
        switch self {
        case .fiveInch: return 2_500_000
        case .eightInch: return 4_000_000
        // 车机「熊猫车机」通道实测自适应到 1500 kbps 才能长时间稳住 1024×496@30，
        // 3~4 Mbps 时首帧 I 帧 70KB+，出画几秒就被车机 RST。
        // 2.5 Mbit/s：1.5 M 在 1024×496@30 下 QP 被顶到 40+，就是"糊"的来源。
        // v84：真机证明 2.5M 下关键帧能冲到几十上百 KB，车机 10920 接收缓冲吃不下直接 RST(54)。
        // 压到 1.5 Mbps，配合 QP 下限 42，把 IDR 摁在 20~30KB。
        case .wide1024: return 1_500_000
        case .wide500: return 1_500_000
        case .wide496HQ: return 2_500_000
        }
    }
}

/// 熊猫互联对外的固定标识。原包里这些值都是常量，不随手机型号变化。
enum PandaLinkHandshake {
    static let package = "net.easyconn.carman.neutral"

    /// 10930 探测帧的请求体（表单编码，顺序与原包一致）。
    static let probeForm = [
        "phoneType=Android",
        "packageName=\(package)",
        "supportH264IFrame=1",
        "supportScreenMirroring=1",
        "supportScreenTouch=1",
        "appVersionFingerPrint="
    ].joined(separator: "&")
}

/// 熊猫互联输出通道：把 CarPlay 的 H.264 解回像素、按车机协商尺寸重编码，
/// 再按车机逐帧请求送过去。实际收发全部交给 PxcConnection。
final class PandaLinkOutput {
    private let inner = CfmotoOutput(name: "panda-link")
    private var capture: EasyConnCommandCapture?

    /// 车机触控回传（PXC 媒体通道 0x20），直接转给内层连接。
    var onTouches: (([TouchPoint]) -> Void)? {
        get { inner.onTouches }
        set { inner.onTouches = newValue }
    }

    /// 上一次车机在 10921 里协商出的面板尺寸，下次启动直接按它请求 CarPlay，避免 1024×500 → 1024×496 这种缩放。
    static let negotiatedSizeKey = "pandaLinkNegotiatedSize"

    static func negotiatedSize() -> PandaLinkSize? {
        guard let text = UserDefaults.standard.string(forKey: negotiatedSizeKey) else { return nil }
        let parts = text.split(separator: "x").compactMap { Int($0) }
        guard parts.count == 2 else { return nil }
        return PandaLinkSize.allCases.first { $0.width == parts[0] && $0.height == parts[1] }
    }

    func start(localAddress: String, targetAddress: String, phone: TailingPhoneInfo, size: PandaLinkSize,
               onState: @escaping (String) -> Void, onLog: @escaping (String) -> Void,
               requestKeyframe: @escaping () -> Void, onGiveUp: (() -> Void)? = nil) {
        stop()
        let capture = EasyConnCommandCapture()
        self.capture = capture
        inner.start(localAddress: localAddress, targetAddress: targetAddress, phone: phone,
                    profile: size.profile, onState: onState,
                    onLog: { line in
                        capture.observe(line)
                        if let range = line.range(of: "协商尺寸 ") {
                            let tail = line[range.upperBound...]
                            let parts = tail.prefix { $0 != "@" }.split(separator: "×").compactMap { Int($0) }
                            if parts.count == 2 {
                                UserDefaults.standard.set("\(parts[0])x\(parts[1])", forKey: Self.negotiatedSizeKey)
                            }
                        }
                        onLog(line)
                    },
                    requestKeyframe: requestKeyframe, onGiveUp: onGiveUp)
        onLog("[panda-link] 牛牛车机输出已启动：\(size.title) · EasyConn/PXC · 探测 10930 → 回连 10922/10921/10920")
    }

    func append(_ data: Data, codec: VideoCodec, keyframe: Bool) {
        guard codec == .h264 else { return }
        inner.append(data, codec: codec, keyframe: keyframe)
    }

    func stop() {
        inner.stop()
        capture?.flush()
        capture = nil
    }
}

extension PandaLinkSize {
    var qualityQP: Int? {
        switch self {
        case .wide1024: return 42
        case .wide496HQ: return 38
        default: return nil
        }
    }

    var profile: CfmotoProfile {
        CfmotoProfile(width: width, height: height, fps: fps, bitrate: bitrate, label: title,
                      discoversEasyConn: true, followsReportedFPS: true,
                      easyConnPackage: PandaLinkHandshake.package, easyConnQuery: PandaLinkHandshake.probeForm,
                      bitrateAt30FPS: bitrate, qualityQP: qualityQP)
    }
}

/// 把日志里出现的命令字记成 Documents/panda-link-cmds.json。
/// 原包同样会落一份 easyconn-cmds.json，用于补充未命名命令，
/// 这里保留同一思路：只做记录，不影响投屏。
final class EasyConnCommandCapture {
    private let queue = DispatchQueue(label: "CarWithin.panda-link.capture", qos: .utility)
    private var records: [[String: Any]] = []
    private var lastWrite = Date.distantPast

    private static let commandPattern = try? NSRegularExpression(pattern: "0x([0-9a-fA-F]{8})")
    private static let portPattern = try? NSRegularExpression(pattern: "TCP(\\d{2,5})")

    func observe(_ line: String) {
        guard line.contains("0x") || line.contains("未命名命令") else { return }
        let command = Self.firstMatch(Self.commandPattern, in: line)
        let port = Self.firstMatch(Self.portPattern, in: line)
        guard command != nil || line.contains("未命名命令") else { return }
        let record: [String: Any] = [
            "at": ISO8601DateFormatter().string(from: Date()),
            "port": port.flatMap { Int($0) } ?? 0,
            "command": command ?? "",
            "line": String(line.prefix(400))
        ]
        queue.async { [weak self] in
            guard let self else { return }
            self.records.append(record)
            if self.records.count > 500 { self.records.removeFirst(self.records.count - 500) }
            if Date().timeIntervalSince(self.lastWrite) > 3 { self.writeLocked() }
        }
    }

    func flush() {
        queue.sync { self.writeLocked() }
    }

    private func writeLocked() {
        lastWrite = Date()
        guard !records.isEmpty, let directory = Self.documents() else { return }
        let url = directory.appendingPathComponent("panda-link-cmds.json")
        guard let data = try? JSONSerialization.data(withJSONObject: records, options: [.prettyPrinted]) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private static func documents() -> URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    }

    private static func firstMatch(_ regex: NSRegularExpression?, in text: String) -> String? {
        guard let regex else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges > 1,
              let found = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[found])
    }
}
