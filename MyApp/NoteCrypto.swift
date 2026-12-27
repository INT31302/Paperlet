import CryptoKit
import Foundation
import Security

enum NoteCryptoError: LocalizedError {
    case keychainAccessDenied(OSStatus)
    case keychainReadFailed(OSStatus)
    case keychainWriteFailed(OSStatus)
    case invalidKeyData
    case invalidCiphertext
    case decryptionFailed

    var errorDescription: String? {
        switch self {
        case .keychainAccessDenied:
            "키체인 접근이 거부되어 암호화된 메모를 열지 못했습니다. 키체인 접근을 허용한 뒤 다시 시도해 주세요."
        case .keychainReadFailed(let status):
            "키체인에서 암호화 키를 불러오지 못했습니다. (오류 코드: \(status))"
        case .keychainWriteFailed(let status):
            "키체인에 암호화 키를 저장하지 못했습니다. (오류 코드: \(status))"
        case .invalidKeyData:
            "키체인에 저장된 암호화 키 형식이 올바르지 않습니다."
        case .invalidCiphertext:
            "암호화된 메모 데이터 형식이 올바르지 않습니다."
        case .decryptionFailed:
            "메모를 복호화하지 못했습니다. 기존 암호화 데이터는 안전하게 유지됩니다."
        }
    }
}

protocol NoteEncryptionKeyProvider {
    func loadKey() throws -> SymmetricKey?
    func saveKey(_ key: SymmetricKey) throws
}

struct KeychainNoteKeyStore: NoteEncryptionKeyProvider {
    let service: String
    let account: String
    let label: String

    static let `default` = KeychainNoteKeyStore(
        service: "com.paperlet.notes.encryption",
        account: "aes256-gcm-master-key.v1",
        label: "Paperlet 메모 암호화 키"
    )

    func loadKey() throws -> SymmetricKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true
        ]

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)

        switch status {
        case errSecSuccess:
            guard let data = item as? Data, data.count == 32 else {
                throw NoteCryptoError.invalidKeyData
            }
            return SymmetricKey(data: data)
        case errSecItemNotFound:
            return nil
        case errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed:
            throw NoteCryptoError.keychainAccessDenied(status)
        default:
            throw NoteCryptoError.keychainReadFailed(status)
        }
    }

    func saveKey(_ key: SymmetricKey) throws {
        let keyData = key.withUnsafeBytes { Data($0) }
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrLabel as String: label,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: keyData
        ]

        let status = SecItemAdd(attributes as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NoteCryptoError.keychainWriteFailed(status)
        }
    }
}

final class NoteCrypto {
    // Versioned binary header: "PPLTE1" (Paperlet Encrypted v1) + AES-GCM combined (nonce + ciphertext + tag)
    private static let envelopeMagic = Data("PPLTE1".utf8)

    private let keyProvider: any NoteEncryptionKeyProvider
    private var cachedKey: SymmetricKey?

    init(keyProvider: any NoteEncryptionKeyProvider = KeychainNoteKeyStore.default) {
        self.keyProvider = keyProvider
    }

    func encrypt(_ plaintext: Data) throws -> Data {
        let key = try getOrCreateKey()
        let sealedBox = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealedBox.combined else {
            throw NoteCryptoError.invalidCiphertext
        }
        var envelope = Data(capacity: Self.envelopeMagic.count + combined.count)
        envelope.append(Self.envelopeMagic)
        envelope.append(combined)
        return envelope
    }

    func decrypt(_ envelope: Data) throws -> Data {
        guard envelope.count > Self.envelopeMagic.count,
              envelope.prefix(Self.envelopeMagic.count) == Self.envelopeMagic else {
            throw NoteCryptoError.invalidCiphertext
        }

        let key = try loadExistingKey()
        let combined = envelope.dropFirst(Self.envelopeMagic.count)
        do {
            let sealedBox = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(sealedBox, using: key)
        } catch {
            throw NoteCryptoError.decryptionFailed
        }
    }

    func clearCache() {
        cachedKey = nil
    }

    private func loadExistingKey() throws -> SymmetricKey {
        if let cachedKey {
            return cachedKey
        }
        guard let existing = try keyProvider.loadKey() else {
            throw NoteCryptoError.decryptionFailed
        }
        cachedKey = existing
        return existing
    }

    private func getOrCreateKey() throws -> SymmetricKey {
        if let cachedKey {
            return cachedKey
        }
        if let existing = try keyProvider.loadKey() {
            cachedKey = existing
            return existing
        }
        let freshKey = SymmetricKey(size: .bits256)
        do {
            try keyProvider.saveKey(freshKey)
            cachedKey = freshKey
            return freshKey
        } catch NoteCryptoError.keychainWriteFailed(let status) where status == errSecDuplicateItem {
            if let existing = try keyProvider.loadKey() {
                cachedKey = existing
                return existing
            }
            throw NoteCryptoError.keychainWriteFailed(status)
        }
    }
}
