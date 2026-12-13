import Foundation
import CryptoKit
import Security

/// 密码优先存钥匙串，同时在 UserDefaults 留一份（重签名后钥匙串常读不到，靠这份兜底）。
enum WiFiCredentials {
    // 自签/重签的包常读不到钥匙串（-34018），所以另有一份 defaults 兜底。
    private static let temporaryLock = NSLock()
    private static var temporaryPasswords: [String: String] = [:]

    static func isTemporary(for ssid: String) -> Bool {
        temporaryLock.lock(); defer { temporaryLock.unlock() }
        return temporaryPasswords[ssid] != nil
    }

    static let temporaryNotice = CWL("当前签名无法访问钥匙串（-34018）。密码仅在本次 App 运行期间保留，App 重新启动后需重新输入。若要长期保存，请使用具有钥匙串访问权限的有效签名重新安装。")

    static func savedMessage(for ssid: String) -> String {
        isTemporary(for: ssid) ? temporaryNotice : CWL("Wi-Fi 密码已保存到 Keychain")
    }

    /// 重签名/重装后钥匙串常读不到（-34018），密码就“丢”了。这里在 UserDefaults 再留一份，
    /// 只对本机有效，重装同一个 BundleID 也能活下来。
    private static func fallbackKey(_ ssid: String) -> String { "wifiPassword.v1." + ssid }
    private static func fallbackRead(_ ssid: String) -> String? {
        guard let text = UserDefaults.standard.string(forKey: fallbackKey(ssid)), !text.isEmpty else { return nil }
        guard let data = Data(base64Encoded: text), let value = String(data: data, encoding: .utf8) else { return nil }
        return value
    }
    private static func fallbackWrite(_ password: String, _ ssid: String) {
        guard !ssid.isEmpty else { return }
        UserDefaults.standard.set(Data(password.utf8).base64EncodedString(), forKey: fallbackKey(ssid))
    }
    private static func fallbackRemove(_ ssid: String) {
        UserDefaults.standard.removeObject(forKey: fallbackKey(ssid))
    }

    private static func query(_ ssid: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.tds.carkit.wifi",
         kSecAttrAccount as String: ssid]
    }
    static func password(for ssid: String) throws -> String? {
        guard !ssid.isEmpty else { return nil }
        temporaryLock.lock()
        let temporary = temporaryPasswords[ssid]
        temporaryLock.unlock()
        if let temporary { return temporary }
        var lookup = query(ssid); lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return fallbackRead(ssid) }
        if status == errSecMissingEntitlement { return fallbackRead(ssid) }
        if status == errSecSuccess, let data = result as? Data, let password = String(data: data, encoding: .utf8) {
            return password
        }
        if let cached = fallbackRead(ssid) { return cached }
        throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
    }
    static func save(_ password: String, for ssid: String) throws {
        let attributes: [String: Any] = [kSecValueData as String: Data(password.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(query(ssid) as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query(ssid).merging(attributes) { _, value in value } as CFDictionary, nil)
        }
        // 钥匙串失败不再当成“存不进去”：UserDefaults 那份已经写好了。
        fallbackWrite(password, ssid)
        if status != errSecSuccess && status != errSecMissingEntitlement {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        temporaryLock.lock(); defer { temporaryLock.unlock() }
        if status == errSecMissingEntitlement { temporaryPasswords[ssid] = password }
        else { temporaryPasswords.removeValue(forKey: ssid) }
    }
    static func forget(_ ssid: String) throws {
        fallbackRemove(ssid)
        let status = SecItemDelete(query(ssid) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        temporaryLock.lock(); defer { temporaryLock.unlock() }
        temporaryPasswords.removeValue(forKey: ssid)
    }
}

/// Persistent receiver key, independent of the accessory certificate identity.
final class AirPlayCredentials {
    let signingKey: Curve25519.Signing.PrivateKey
    let identifier: String
    var publicKeyHex: String {
        signingKey.publicKey.rawRepresentation.map { String(format: "%02x", $0) }.joined()
    }
    private func pairingQuery(_ identifier: String) -> [String: Any] {
        let account = SHA256.hash(data: Data(identifier.utf8)).map { String(format: "%02x", $0) }.joined()
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "local.tds.carkit.controllers", kSecAttrAccount as String: account]
    }
    func controller(_ identifier: String) throws -> Curve25519.Signing.PublicKey? {
        var query = pairingQuery(identifier); query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        return try Curve25519.Signing.PublicKey(rawRepresentation: data)
    }
    func saveController(_ identifier: String, key: Data) throws {
        if let existing = try controller(identifier) {
            guard existing.rawRepresentation == key else { throw ProtocolError.malformed(CWL("已配对控制端的密钥发生变化")) }
            return
        }
        var item = pairingQuery(identifier); item[kSecValueData as String] = key
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
    init() throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "local.tds.carkit.airplay", kSecAttrAccount as String: "identity"]
        var lookup = query; lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecSuccess, let data = result as? Data {
            let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            guard let key = values?["key"] as? Data, let id = values?["id"] as? String else { throw ProtocolError.malformed(CWL("已存储的 AirPlay 身份无效")) }
            signingKey = try Curve25519.Signing.PrivateKey(rawRepresentation: key); identifier = id
        } else if status == errSecItemNotFound {
            signingKey = Curve25519.Signing.PrivateKey(); identifier = UUID().uuidString
            let data = try PropertyListSerialization.data(fromPropertyList: ["key": signingKey.rawRepresentation, "id": identifier], format: .binary, options: 0)
            var item = query; item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let stored = SecItemAdd(item as CFDictionary, nil)
            guard stored == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(stored)) }
        } else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
}
