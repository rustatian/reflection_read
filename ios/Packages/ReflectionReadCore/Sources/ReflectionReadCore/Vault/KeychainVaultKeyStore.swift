import Foundation
import Security

public struct KeychainVaultKeyStore: VaultSetupKeyStore {
    public let service: String

    public init(service: String = "com.rustatian.reflectionread.vault") {
        self.service = service
    }

    public func loadKey(for userID: String) throws(VaultError) -> VaultStoredKey? {
        let account = normalizedAccount(for: userID)
        if let synced = try queryKey(account: account, synchronizable: true) {
            return VaultStoredKey(masterKeyData: synced, isSyncedToICloud: true)
        }
        if let local = try queryKey(account: account, synchronizable: false) {
            return VaultStoredKey(masterKeyData: local, isSyncedToICloud: false)
        }
        return nil
    }

    public func saveKey(_ masterKeyData: Data, for userID: String, syncToICloud: Bool) throws(VaultError) {
        guard masterKeyData.count == VaultCrypto.masterKeyByteCount else {
            throw .invalidKeyLength
        }

        let account = normalizedAccount(for: userID)
        let accessibility =
            syncToICloud ? kSecAttrAccessibleAfterFirstUnlock : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        try upsert(masterKeyData, account: account, synchronizable: syncToICloud, accessible: accessibility)
        if syncToICloud {
            try deleteSingleScope(account: account, synchronizable: false, ignoreMissingEntitlement: false)
        }
    }

    public func loadRecovery(for userID: String) throws(VaultError) -> VaultRecoveryRecord? {
        guard let data = try query(account: recoveryAccount(for: userID), synchronizable: false) else {
            return nil
        }
        do {
            return try JSONDecoder().decode(VaultRecoveryRecord.self, from: data)
        } catch {
            throw .invalidEnvelope
        }
    }

    public func saveRecovery(_ record: VaultRecoveryRecord, for userID: String) throws(VaultError) {
        let data: Data
        do {
            data = try JSONEncoder().encode(record)
        } catch {
            throw .invalidEnvelope
        }
        try upsert(
            data,
            account: recoveryAccount(for: userID),
            synchronizable: false,
            accessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        )
    }

    public func deleteRecovery(for userID: String) throws(VaultError) {
        try deleteSingleScope(
            account: recoveryAccount(for: userID), synchronizable: false, ignoreMissingEntitlement: false)
    }

    private func recoveryAccount(for userID: String) -> String {
        "vault-recovery-" + userID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public func deleteKey(for userID: String, includeICloud: Bool) throws(VaultError) {
        let account = normalizedAccount(for: userID)
        try deleteSingleScope(account: account, synchronizable: false, ignoreMissingEntitlement: false)
        if includeICloud {
            try deleteSingleScope(account: account, synchronizable: true, ignoreMissingEntitlement: true)
        }
    }

    private func normalizedAccount(for userID: String) -> String {
        "vault-master-key-\(userID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
    }

    private func queryKey(account: String, synchronizable: Bool) throws(VaultError) -> Data? {
        guard let data = try query(account: account, synchronizable: synchronizable) else { return nil }
        guard data.count == VaultCrypto.masterKeyByteCount else {
            throw .invalidKeyLength
        }
        return data
    }

    private func query(account: String, synchronizable: Bool) throws(VaultError) -> Data? {
        var query = baseQuery(account: account, synchronizable: synchronizable)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        if synchronizable && status == errSecMissingEntitlement {
            return nil
        }
        guard status == errSecSuccess, let data = result as? Data else {
            throw .keychainFailure(status)
        }
        return data
    }

    private func upsert(_ data: Data, account: String, synchronizable: Bool, accessible: CFString) throws(VaultError) {
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessible,
        ]
        let updateStatus = SecItemUpdate(
            baseQuery(account: account, synchronizable: synchronizable) as CFDictionary,
            updateAttributes as CFDictionary
        )
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw .keychainFailure(updateStatus)
        }

        var addQuery = baseQuery(account: account, synchronizable: synchronizable)
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = accessible

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw .keychainFailure(addStatus)
        }
    }

    private func deleteSingleScope(
        account: String,
        synchronizable: Bool,
        ignoreMissingEntitlement: Bool
    ) throws(VaultError) {
        let status = SecItemDelete(baseQuery(account: account, synchronizable: synchronizable) as CFDictionary)
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        if ignoreMissingEntitlement && status == errSecMissingEntitlement {
            return
        }
        throw .keychainFailure(status)
    }

    private func baseQuery(account: String, synchronizable: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: synchronizable ? kCFBooleanTrue! : kCFBooleanFalse!,
        ]
        #if os(macOS)
            if synchronizable {
                query[kSecUseDataProtectionKeychain as String] = kCFBooleanTrue!
            }
        #endif
        return query
    }
}
