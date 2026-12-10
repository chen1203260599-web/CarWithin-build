import Foundation
import Security
import CryptoKit

// Keep the NS150LA PXC identity separate from the shared legacy 2048-bit identity.
enum NS150LAIdentity {
    private static let lock = NSLock()

    static func load() throws -> TailingIdentity {
        lock.lock()
        defer { lock.unlock() }
        let service = (Bundle.main.bundleIdentifier ?? "com.hanlinzhou.SameDeviceCarPlayPoC") + ".tailing.identity.v1.rsa1024"
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: "identity"]
        var directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                    appropriateFor: nil, create: false)
            .appendingPathComponent("NS150LAIdentity", isDirectory: true)
        let backup = directory.appendingPathComponent("identity.json")
        return try resolve(readKeychain: { try readKeychain(query) }, saveKeychain: { try saveKeychain($0, query: query) },
            readBackup: {
                do { return try Data(contentsOf: backup) }
                catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
            }, saveBackup: { data in
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try directory.setResourceValues(values)
                #if os(iOS)
                try data.write(to: backup, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                #else
                try data.write(to: backup, options: .atomic)
                #endif
            })
    }

    static func resolve(readKeychain: () throws -> Data?, saveKeychain: (Data) throws -> Bool,
                        readBackup: () throws -> Data?, saveBackup: (Data) throws -> Void) throws -> TailingIdentity {
        let backup = try readBackup()
        let existing: Data
        if let current = try readKeychain() {
            existing = current
        } else {
            let proposed = try backup ?? encode(generate())
            _ = try decode(proposed) // Validate the recovery copy before writing to Keychain.
            if try saveKeychain(proposed) {
                existing = proposed
            } else {
                guard let winner = try readKeychain() else {
                    throw TailingError.protocolFailure(CWL("本机身份存储损坏"))
                }
                existing = winner
            }
        }
        let identity = try decode(existing)
        if let backup {
            let previous = try decode(backup)
            guard previous.phoneID == identity.phoneID, try previous.publicKey() == identity.publicKey() else {
                throw TailingError.protocolFailure("NS150LA 身份存储冲突，请恢复原签名后重试")
            }
        } else {
            try saveBackup(existing)
        }
        return identity
    }

    static func fingerprint(_ identity: TailingIdentity) throws -> String {
        try SHA256.hash(data: identity.publicKey()).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func readKeychain(_ query: [String: Any]) throws -> Data? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var stored: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &stored)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw TailingError.system(CWL("读取本机身份"), status) }
        guard let data = stored as? Data else { throw TailingError.protocolFailure(CWL("本机身份存储损坏")) }
        return data
    }

    private static func decode(_ data: Data) throws -> TailingIdentity {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: String],
              let id = object["phoneID"], UUID(uuidString: id) != nil,
              let encoded = object["key"], let bytes = Data(base64Encoded: encoded),
              let key = SecKeyCreateWithData(bytes as CFData,
                [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate] as CFDictionary, nil),
              SecKeyGetBlockSize(key) == 128 else {
            throw TailingError.protocolFailure(CWL("本机身份存储损坏"))
        }
        return TailingIdentity(key: key, phoneID: id)
    }

    private static func encode(_ identity: TailingIdentity) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let bytes = SecKeyCopyExternalRepresentation(identity.key, &error) else { throw error!.takeRetainedValue() }
        return try TailingProtocol.json([
            "phoneID": identity.phoneID, "key": (bytes as Data).base64EncodedString()
        ])
    }

    private static func saveKeychain(_ data: Data, query: [String: Any]) throws -> Bool {
        var item = query
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        item[kSecValueData as String] = data
        let saved = SecItemAdd(item as CFDictionary, nil)
        if saved == errSecDuplicateItem { return false }
        guard saved == errSecSuccess else { throw TailingError.system(CWL("保存本机身份"), saved) }
        return true
    }

    static func generate() throws -> TailingIdentity {
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey([
            kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 1024
        ] as CFDictionary, &error) else { throw error!.takeRetainedValue() }
        return TailingIdentity(key: key, phoneID: UUID().uuidString)
    }
}
