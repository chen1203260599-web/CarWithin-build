import Foundation

/// Main-queue session for the direct accessory transport.
final class SameDeviceProbe {
    private let transport = DirectAccessoryTransport()
    private var parser = IAP2Parser()
    private var generation = UUID()
    private var active = false
    private var linked = false
    private var authenticated = false
    private var identified = false
    private var sequence: UInt8 = 0x10
    private var acknowledgement: UInt8 = 0
    private var lastPayloadSequence: UInt8?
    private var session: UInt8 = 1
    private var identity: AccessoryIdentity?
    private var configuration: ReceiverConfiguration?
    private var messageBytes = Data()
    private var requested = false
    private var setupReceived = false
    private var controlConnected = false
    private var expectsLocalControl = true
    var onLog: ((String) -> Void)?
    var onFinished: ((String) -> Void)?
    var onStage: ((String) -> Void)?

    private var publicKey = ""
    private var wifiConfigurationSent = false
    private var wifiFallbackSent = false

    func start(configuration: ReceiverConfiguration, identity: AccessoryIdentity, publicKey: String,
               expectsLocalControl: Bool = true) {
        stop(); active = true; self.identity = identity; self.configuration = configuration
        self.expectsLocalControl = expectsLocalControl
        let run = generation
        transport.onData = { [weak self] data in self?.receive(data) }
        do {
            // Use transport type 2 for a Wi-Fi accessory connection.
            try transport.start(withIdentifier: configuration.deviceID, transportType: 2)
            stage(CWL("已创建本机配件端点（传输类型 2），正在建立 iAP2"))
            try transport.send(IAP2Packet.presence)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                do {
                    let syn = IAP2Packet(control: 0x80, sequence: self.sequence, acknowledgement: 0, session: 0,
                        payload: Data([1, 5, 8, 0, 7, 0xd0, 0, 0xfa, 3, 3, 1, 0, 1]))
                    try self.transport.send(syn.encoded())
                } catch { self.finish(CWL("本机传输写入失败：{1}", [String(describing: error.localizedDescription)])) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in
                guard let self, self.active, self.generation == run, !self.requested else { return }
                self.finish(CWL("会话启动超时（链路={1}，认证={2}，识别={3}）", [String(describing: self.linked), String(describing: self.authenticated), String(describing: self.identified)]))
            }
            // 10 秒还没有控制连接，多半是 iPhone 认为“配件 Wi-Fi”和当前网络不是一个，
            // 于是根本不来连 7000。这时把 SSID 清空重发一次，让系统以当前网络为准再拉一次。
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                guard let self, self.active, self.generation == run, self.expectsLocalControl,
                      !self.controlConnected, !self.wifiFallbackSent, let config = self.configuration else { return }
                self.wifiFallbackSent = true
                let empty = try? AccessoryMessages.WiFi(ssid: "", password: "", channel: config.wifiChannel)
                guard let wifi = empty else { return }
                do {
                    try self.send(AccessoryMessages.accessoryWiFiConfiguration(ssid: "", password: "", channel: config.wifiChannel))
                    self.onLog?(CWL("10 秒没有控制连接，已用空 SSID 重发无线配置"))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                        guard let self, self.active, self.generation == run else { return }
                        try? self.send(AccessoryMessages.startSession(address: config.address, port: config.port,
                            deviceID: config.deviceID, publicKey: self.publicKey, wifi: wifi))
                        self.onLog?(CWL("已用当前网络重新请求会话，等待 iPhone 连接"))
                    }
                } catch { self.onLog?(CWL("空 SSID 重发失败：{1}", [String(describing: error.localizedDescription)])) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in
                guard let self, self.active, self.generation == run, self.expectsLocalControl, !self.controlConnected else { return }
                self.finish(CWL("未收到 CarPlay 控制连接，请检查 Wi-Fi 名称和密码后重试。兼容信道通常可保持默认值。"))
            }
        } catch { finish(CWL("本机传输失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    func stop() {
        active = false; generation = UUID(); transport.stop(); transport.onData = nil; parser = IAP2Parser()
        identity = nil; configuration = nil; messageBytes = Data(); sequence = 0x10; acknowledgement = 0
        wifiFallbackSent = false
        session = 1; lastPayloadSequence = nil; linked = false; authenticated = false; identified = false; requested = false; controlConnected = false
    }
    func didConnectControl() {
        guard active else { return }
        controlConnected = true
        setupReceived = false
        stage(CWL("CarPlay 控制连接已建立，正在协商会话"))
        // iOS 16 上一旦半途会话残留，会出现"控制连接建立、pair-verify 通过、但迟迟不下发 SETUP"。
        // 这里 12 秒没有 SETUP 就重发一次会话启动请求，24 秒仍没有则明确报出来。
        let run = generation
        for delay in [12.0, 24.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.active, self.generation == run, self.controlConnected, !self.setupReceived else { return }
                if delay < 20 {
                    self.onLog?(CWL("控制连接 {1} 秒仍无 SETUP，重发会话启动请求", [String(describing: Int(delay))]))
                    try? self.requestSession(self.configuration!)
                } else {
                    self.onLog?(CWL("控制连接 {1} 秒仍无 SETUP，iPhone 侧 CarPlay 会话卡住，建议重启车机与 Wi-Fi 后重试", [String(describing: Int(delay))]))
                }
            }
        }
    }

    func didReceiveSetup() {
        guard active, !setupReceived else { return }
        setupReceived = true
        onLog?(CWL("iPhone 已下发 SETUP，CarPlay 会话进入媒体协商"))
    }
    private func requestSession(_ configuration: ReceiverConfiguration) throws {
        let wifi = try AccessoryMessages.WiFi(ssid: configuration.ssid, password: configuration.password, channel: configuration.wifiChannel)
        if !wifiConfigurationSent {
            try send(AccessoryMessages.accessoryWiFiConfiguration(ssid: wifi.ssid, password: wifi.password, channel: wifi.channel))
            wifiConfigurationSent = true
            // 熊猫是「无线配置写入 → 等回执 → 再 StartSession」。连发两条 iPhone 会当配置未落盘，
            // StartSession 被丢弃，表现就是一直停在等待连接。
            onLog?(CWL("已写入无线配置（SSID={1}），等待其落盘后再请求会话", [wifi.ssid.isEmpty ? CWL("空（跟随当前网络）") : wifi.ssid]))
            let run = generation
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, self.active, self.generation == run else { return }
                do {
                    try self.send(AccessoryMessages.startSession(address: configuration.address, port: configuration.port,
                        deviceID: configuration.deviceID, publicKey: self.publicKey, wifi: wifi))
                    self.onLog?(CWL("无线配置已确认，已发送会话启动请求"))
                } catch { self.finish(CWL("会话启动写入失败：{1}", [String(describing: error.localizedDescription)])) }
            }
            return
        }
        try send(AccessoryMessages.startSession(address: configuration.address, port: configuration.port,
            deviceID: configuration.deviceID, publicKey: publicKey, wifi: wifi))
    }
    private func stage(_ message: String) { onLog?(message); onStage?(message) }
    private func finish(_ message: String) { onLog?(message); stop(); onFinished?(message) }
    private func ack() throws {
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement, session: 0).encoded())
    }
    private func send(_ message: IAP2Message) throws {
        sequence &+= 1
        try transport.send(IAP2Packet(control: 0x40, sequence: sequence, acknowledgement: acknowledgement,
            session: session, payload: message.encoded()).encoded())
        onLog?(String(format: CWL("发送 iAP2 消息 0x%04X"), message.id))
    }
    private func receive(_ data: Data) {
        guard active else { return }
        do {
            for event in try parser.append(data) {
                switch event {
                case .presence: onLog?(CWL("本机 iOS 服务已响应 iAP2 在线探测"))
                case .packet(let packet):
                    acknowledgement = packet.sequence
                    if packet.control & 0x20 != 0 { throw ProtocolError.malformed(CWL("iOS 重置了 iAP2 链路")) }
                    if packet.control & 0x80 != 0 {
                        guard packet.payload.count >= 13 else { throw ProtocolError.malformed(CWL("iAP2 SYN 长度不足")) }
                        session = packet.payload[packet.payload.startIndex + 10]
                        linked = true; try ack(); stage(CWL("本机 iAP2 链路已连接，正在等待配件认证"))
                        continue
                    }
                    guard linked, packet.session == session, !packet.payload.isEmpty else { continue }
                    try ack()
                    if lastPayloadSequence == packet.sequence { continue }
                    lastPayloadSequence = packet.sequence
                    guard messageBytes.count + packet.payload.count <= 65535 else { throw ProtocolError.limitExceeded(CWL("iAP2 控制消息重组")) }
                    messageBytes.append(packet.payload)
                    while messageBytes.count >= 6 {
                        let count = Int(messageBytes[messageBytes.startIndex + 2]) * 256 + Int(messageBytes[messageBytes.startIndex + 3])
                        guard count >= 6 else { throw ProtocolError.malformed(CWL("控制消息长度")) }
                        guard messageBytes.count >= count else { break }
                        let message = try IAP2Message.parse(Data(messageBytes.prefix(count)))
                        messageBytes = Data(messageBytes.dropFirst(count))
                        try handle(message)
                        if !active { return }
                    }
                }
            }
        } catch { finish(CWL("本机配件会话失败：{1}", [String(describing: error.localizedDescription)])) }
    }
    private func handle(_ message: IAP2Message) throws {
        guard let identity, let configuration else { return }
        onLog?(String(format: CWL("收到 iAP2 消息 0x%04X"), message.id))
        switch message.id {
        case 0xaa00:
            try send(IAP2Message(id: 0xaa01, parameters: [IAP2Parameter(id: 0, value: identity.certificateChain)]))
        case 0xaa02:
            guard let challenge = message.parameters.first(where: { $0.id == 0 })?.value else { throw ProtocolError.malformed(CWL("缺少认证挑战")) }
            try send(IAP2Message(id: 0xaa03, parameters: [IAP2Parameter(id: 0, value: identity.sign(challenge: challenge))]))
        case 0xaa04: finish(CWL("iOS 拒绝了配件认证（0xAA04）"))
        case 0xaa05: authenticated = true; stage(CWL("iOS 已接受配件认证"))
        case 0x1d00: try send(AccessoryMessages.identification(name: configuration.name, deviceID: configuration.deviceID))
        case 0x1d02: identified = true; stage(CWL("iOS 已接受配件识别，正在等待 CarPlay 可用通知"))
        case 0x1d03:
            let rejected = message.parameters.map { String(format: "%04X:%@", $0.id, $0.value.prefix(32).map { String(format: "%02X", $0) }.joined()) }.joined(separator: ",")
            finish(CWL("iOS 拒绝了配件识别（0x1D03）：{1}", [String(describing: rejected)]))
        case 0x4300:
            guard authenticated, identified else { throw ProtocolError.malformed(CWL("认证或识别完成前收到 CarPlay 可用通知")) }
            var anyAvailable = false
            for group in message.parameters {
                let nested = try IAP2Parameter.parse(group.value)
                if let value = nested.first(where: { $0.id == 0 })?.value.first {
                    if value != 0 { anyAvailable = true }
                    onLog?(CWL("CarPlay 可用传输 {1}：{2}", [String(describing: group.id), String(describing: value)]))
                }
            }
            // 熊猫只在收到「确实可用」的通知后才发 StartSession；传输位为 0 时抢发，iPhone 会直接忽略。
            guard anyAvailable else {
                onLog?(CWL("CarPlay 传输均不可用，继续等待可用通知"))
                return
            }
            if controlConnected || (!expectsLocalControl && requested) { return }
            try requestSession(configuration)
            if !requested && expectsLocalControl {
                let run = generation
                for delay in [3.0, 6.0, 9.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        guard let self, self.active, self.generation == run, !self.controlConnected else { return }
                        do { try self.requestSession(configuration) }
                        catch { self.finish(CWL("会话重试失败：{1}", [String(describing: error)])) }
                    }
                }
            }
            requested = true
            stage(expectsLocalControl
                ? CWL("已请求在 {1}:{2} 启动 CarPlay，会话正在等待 TCP 连接", [String(describing: configuration.address), String(describing: configuration.port)])
                : CWL("已向 {1}（{2}:{3}）请求 CarPlay。请保持此 App 运行并查看 iPad 画面。", [String(describing: configuration.name), String(describing: configuration.address), String(describing: configuration.port)]))
        default: onLog?(String(format: CWL("未处理的配件消息 0x%04X"), message.id))
        }
    }
}
