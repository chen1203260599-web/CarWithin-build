import Foundation

/// iAP2 accessory identification and wireless session request fields.
public enum AccessoryMessages {
    public struct WiFi {
        public let ssid: String
        public let password: String
        public let channel: UInt8
        public init(ssid: String, password: String, channel: UInt8 = 36) throws {
            guard (1...32).contains(ssid.utf8.count), !ssid.contains("\0"),
                  password.isEmpty || ((8...63).contains(password.utf8.count) && !password.contains("\0")),
                  (1...196).contains(channel) else {
                throw ProtocolError.malformed("Wi-Fi name, password or channel")
            }
            self.ssid = ssid; self.password = password; self.channel = channel
        }
    }
    private static func string(_ id: UInt16, _ value: String) -> IAP2Parameter {
        IAP2Parameter(id: id, value: Data(value.utf8) + Data([0]))
    }
    private static func group(_ id: UInt16, _ values: [IAP2Parameter]) throws -> IAP2Parameter {
        IAP2Parameter(id: id, value: try values.reduce(into: Data()) { $0.append(try $1.encoded()) })
    }
    public static func identification(name: String, deviceID: String) throws -> IAP2Message {
        let mac = deviceID.split(separator: ":").compactMap { UInt8($0, radix: 16) }
        guard mac.count == 6 else { throw ProtocolError.malformed("accessory device ID") }
        var fields = [string(0, name), string(1, "CP-Receiver-1"), string(2, "OEM"), string(3, "SN000001"),
            string(4, "1.0.0"), string(5, "1.0.0"),
            IAP2Parameter(id: 6, value: Data([0x43, 1])), IAP2Parameter(id: 7, value: Data([0x43, 0])),
            IAP2Parameter(id: 8, value: Data([0])), IAP2Parameter(id: 9, value: Data([0, 0])),
            string(12, "en"), string(13, "en")]
        fields.append(try group(16, [IAP2Parameter(id: 0, value: Data([0, 1])), string(1, "USBHost"),
            IAP2Parameter(id: 2, value: Data()), IAP2Parameter(id: 3, value: Data([1])), IAP2Parameter(id: 4, value: Data())]))
        fields.append(try group(17, [IAP2Parameter(id: 0, value: Data([0, 2])), string(1, "Bluetooth"),
            IAP2Parameter(id: 2, value: Data()), IAP2Parameter(id: 3, value: Data(mac))]))
        fields.append(try group(24, [IAP2Parameter(id: 0, value: Data([0, 3])), string(1, "WiFiCarPlay"),
            IAP2Parameter(id: 2, value: Data()), IAP2Parameter(id: 4, value: Data())]))
        return IAP2Message(id: 0x1d01, parameters: fields)
    }
    /// 0x5703 AccessoryWiFiConfiguration: SSID, passphrase, security and channel told to the iPhone.
    /// Real head units send this before 0x4301; iOS 16.x expects it before it joins the network.
    public static func accessoryWiFiConfiguration(ssid: String, password: String, channel: UInt8) throws -> IAP2Message {
        _ = try WiFi(ssid: ssid, password: password, channel: channel)
        return IAP2Message(id: 0x5703, parameters: [string(1, ssid), string(2, password),
            IAP2Parameter(id: 3, value: Data([password.isEmpty ? 0 : 2])),
            IAP2Parameter(id: 4, value: Data([channel]))])
    }
    public static func startSession(address: String, port: UInt16, deviceID: String, publicKey: String,
                                    wifi: WiFi? = nil) throws -> IAP2Message {
        // Parameter 4 is the AirPlay public key (hex of the 32-byte Ed25519 key, same value as the
        // Bonjour TXT `pk`). iOS 16.x drops a start request with an empty key, so it never dials back.
        guard !publicKey.contains("\0") else { throw ProtocolError.malformed("AirPlay public key") }
        // sendCarPlayStartSessionManual calls appendU32TLV for parameter 2.
        let portBytes = Data([0, 0, UInt8(truncatingIfNeeded: port >> 8), UInt8(truncatingIfNeeded: port)])
        var fields: [IAP2Parameter] = []
        if let wifi {
            // Wireless group with single-byte channel and security fields; the receiver address
            // belongs here (parameter 3), not in parameter 0, which is the wired IPv6 list.
            fields.append(try group(1, [string(0, wifi.ssid), string(1, wifi.password),
                IAP2Parameter(id: 2, value: Data([wifi.channel])), string(3, address),
                IAP2Parameter(id: 4, value: Data([wifi.password.isEmpty ? 0 : 2]))]))
        } else {
            fields.append(try group(0, [string(0, address)]))
        }
        fields += [IAP2Parameter(id: 2, value: portBytes), string(3, deviceID), string(4, publicKey), string(5, "509.11")]
        return IAP2Message(id: 0x4301, parameters: fields)
    }
}
