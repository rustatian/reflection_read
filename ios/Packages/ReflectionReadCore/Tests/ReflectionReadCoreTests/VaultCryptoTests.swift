import CryptoKit
import Foundation
import Testing
@testable import ReflectionReadCore

@Suite("Vault Cryptography and Shared Cross-Platform Vectors")
struct VaultCryptoTests {
    private struct SharedVectors: Decodable {
        let version: Int
        let recoveryKey: RecoveryKeyVector
        let vaultWrap: VaultWrapVector
        let records: [RecordVector]
        let blobs: [BlobVector]

        enum CodingKeys: String, CodingKey {
            case version
            case recoveryKey = "recovery_key"
            case vaultWrap = "vault_wrap"
            case records
            case blobs
        }
    }

    private struct RecoveryKeyVector: Decodable {
        let rawHex: String
        let checksumHex: String
        let encoded: String
        let noisyInput: String

        enum CodingKeys: String, CodingKey {
            case rawHex = "raw_hex"
            case checksumHex = "checksum_hex"
            case encoded
            case noisyInput = "noisy_input"
        }
    }

    private struct VaultWrapVector: Decodable {
        let userID: String
        let vaultVersion: UInt32
        let kdfID: String
        let recoveryKeyHex: String
        let masterKeyHex: String
        let recoverySaltHex: String
        let nonceHex: String
        let derivedWrapKeyHex: String
        let aadHex: String
        let wrappedMasterKeyHex: String

        enum CodingKeys: String, CodingKey {
            case userID = "user_id"
            case vaultVersion = "vault_version"
            case kdfID = "kdf_id"
            case recoveryKeyHex = "recovery_key_hex"
            case masterKeyHex = "master_key_hex"
            case recoverySaltHex = "recovery_salt_hex"
            case nonceHex = "nonce_hex"
            case derivedWrapKeyHex = "derived_wrap_key_hex"
            case aadHex = "aad_hex"
            case wrappedMasterKeyHex = "wrapped_master_key_hex"
        }
    }

    private struct RecordVector: Decodable {
        let name: String
        let userID: String
        let recordID: String
        let version: UInt64
        let masterKeyHex: String
        let saltHex: String
        let nonceHex: String
        let plaintextUTF8: String
        let derivedRecordKeyHex: String
        let aadHex: String
        let envelopeHex: String

        enum CodingKeys: String, CodingKey {
            case name
            case userID = "user_id"
            case recordID = "record_id"
            case version
            case masterKeyHex = "master_key_hex"
            case saltHex = "salt_hex"
            case nonceHex = "nonce_hex"
            case plaintextUTF8 = "plaintext_utf8"
            case derivedRecordKeyHex = "derived_record_key_hex"
            case aadHex = "aad_hex"
            case envelopeHex = "envelope_hex"
        }
    }

    private struct BlobVector: Decodable {
        let name: String
        let userID: String
        let blobID: String
        let chunkSize: UInt32
        let masterKeyHex: String
        let blobSaltHex: String
        let chunkNoncesHex: [String]
        let plaintextHex: String
        let derivedBlobKeyHex: String
        let encryptedBlobHex: String

        enum CodingKeys: String, CodingKey {
            case name
            case userID = "user_id"
            case blobID = "blob_id"
            case chunkSize = "chunk_size"
            case masterKeyHex = "master_key_hex"
            case blobSaltHex = "blob_salt_hex"
            case chunkNoncesHex = "chunk_nonces_hex"
            case plaintextHex = "plaintext_hex"
            case derivedBlobKeyHex = "derived_blob_key_hex"
            case encryptedBlobHex = "encrypted_blob_hex"
        }
    }

    private func loadVectors() throws -> SharedVectors {
        let url = try #require(Bundle.module.url(forResource: "e2ee_v1_vectors", withExtension: "json"))
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(SharedVectors.self, from: data)
    }

    private func hexData(_ hex: String) throws -> Data {
        let chars = Array(hex)
        #expect(chars.count % 2 == 0)
        var out = Data()
        out.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            let pair = String(chars[i..<(i + 2)])
            let byte = try #require(UInt8(pair, radix: 16))
            out.append(byte)
            i += 2
        }
        return out
    }

    private func toHex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    @Test("Shared recovery key vector encodes, parses confusables, and rejects corruption")
    func sharedRecoveryKeyVector() throws {
        let vectors = try loadVectors()
        let raw = try hexData(vectors.recoveryKey.rawHex)

        let checksum = RecoveryKey.computeChecksum(for: raw)
        #expect(toHex(checksum) == vectors.recoveryKey.checksumHex)

        let key = try RecoveryKey(rawData: raw)
        #expect(key.formatted == vectors.recoveryKey.encoded)

        let parsedNoisy = try RecoveryKey(parsing: vectors.recoveryKey.noisyInput)
        #expect(parsedNoisy == key)

        var tampered = Array(vectors.recoveryKey.encoded)
        tampered[0] = tampered[0] == "0" ? "1" : "0"
        #expect(throws: VaultError.invalidRecoveryKeyChecksum) {
            _ = try RecoveryKey(parsing: String(tampered))
        }

        #expect(throws: VaultError.invalidRecoveryKeyFormat) {
            _ = try RecoveryKey(parsing: "SHORT-KEY")
        }
        #expect(throws: VaultError.invalidRecoveryKeyFormat) {
            _ = try RecoveryKey(parsing: String(repeating: "U", count: 56))
        }
    }

    @Test("Shared vault wrap vector matches Go stdlib byte-for-byte")
    func sharedVaultWrapVector() throws {
        let v = try loadVectors().vaultWrap
        let rk = try RecoveryKey(rawData: hexData(v.recoveryKeyHex))
        let mk = try hexData(v.masterKeyHex)
        let salt = try hexData(v.recoverySaltHex)
        let nonce = try hexData(v.nonceHex)

        let wrapKey = try VaultCrypto.deriveWrapKey(recoveryKey: rk, userID: v.userID, recoverySalt: salt)
        let wrapKeyBytes = wrapKey.withUnsafeBytes { Data($0) }
        #expect(toHex(wrapKeyBytes) == v.derivedWrapKeyHex)

        let wrapped = try VaultCrypto.wrapMasterKey(
            mk,
            with: rk,
            userID: v.userID,
            vaultVersion: v.vaultVersion,
            recoverySalt: salt,
            nonce: nonce
        )
        #expect(wrapped.recoverySalt == salt)
        #expect(toHex(wrapped.wrappedMasterKey) == v.wrappedMasterKeyHex)
        #expect(wrapped.wrappedMasterKey.count == VaultCrypto.wrappedMasterKeyV1ByteCount)

        // Verify uppercase UUID input produces identical AAD/HKDF binding.
        let unwrapped = try VaultCrypto.unwrapMasterKey(
            wrapped.wrappedMasterKey,
            with: rk,
            userID: v.userID.uppercased(),
            recoverySalt: salt,
            vaultVersion: v.vaultVersion
        )
        #expect(unwrapped == mk)

        // Wrong user ID must fail authentication.
        #expect(throws: VaultError.authenticationFailed) {
            _ = try VaultCrypto.unwrapMasterKey(
                wrapped.wrappedMasterKey,
                with: rk,
                userID: "00000000-0000-4000-8000-000000000000",
                recoverySalt: salt,
                vaultVersion: v.vaultVersion
            )
        }
    }

    @Test("Shared record encryption vectors match Go stdlib byte-for-byte and enforce AAD")
    func sharedRecordVectors() throws {
        let vectors = try loadVectors()
        for tc in vectors.records {
            let mk = try hexData(tc.masterKeyHex)
            let salt = try hexData(tc.saltHex)
            let nonce = try hexData(tc.nonceHex)
            let plaintext = Data(tc.plaintextUTF8.utf8)

            let recKey = try VaultCrypto.deriveRecordKey(masterKey: mk, recordID: tc.recordID, recordSalt: salt)
            #expect(toHex(recKey.withUnsafeBytes { Data($0) }) == tc.derivedRecordKeyHex)

            let envelope = try VaultCrypto.encryptRecord(
                plaintext,
                masterKey: mk,
                userID: tc.userID,
                recordID: tc.recordID,
                version: tc.version,
                salt: salt,
                nonce: nonce
            )
            #expect(toHex(envelope) == tc.envelopeHex)

            let opened = try VaultCrypto.decryptRecord(
                envelope,
                masterKey: mk,
                userID: tc.userID.uppercased(),
                recordID: tc.recordID.uppercased(),
                version: tc.version
            )
            #expect(opened == plaintext)

            // Version mismatch must fail GCM authentication.
            #expect(throws: VaultError.authenticationFailed) {
                _ = try VaultCrypto.decryptRecord(
                    envelope,
                    masterKey: mk,
                    userID: tc.userID,
                    recordID: tc.recordID,
                    version: tc.version + 1
                )
            }
        }
    }

    @Test("Shared streaming blob vectors match Go stdlib byte-for-byte and reject truncation/tampering")
    func sharedBlobVectors() throws {
        let vectors = try loadVectors()
        for tc in vectors.blobs {
            let mk = try hexData(tc.masterKeyHex)
            let salt = try hexData(tc.blobSaltHex)
            let plaintext = try hexData(tc.plaintextHex)
            let nonces = try tc.chunkNoncesHex.map(hexData)

            let blobKey = try VaultCrypto.deriveBlobKey(masterKey: mk, blobID: tc.blobID, blobSalt: salt)
            #expect(toHex(blobKey.withUnsafeBytes { Data($0) }) == tc.derivedBlobKeyHex)

            let encrypted = try VaultCrypto.encryptBlob(
                plaintext,
                masterKey: mk,
                userID: tc.userID,
                blobID: tc.blobID,
                chunkSize: tc.chunkSize,
                blobSalt: salt,
                chunkNonces: nonces
            )
            #expect(toHex(encrypted) == tc.encryptedBlobHex)

            let decrypted = try VaultCrypto.decryptBlob(
                encrypted,
                masterKey: mk,
                userID: tc.userID.uppercased(),
                blobID: tc.blobID.uppercased()
            )
            #expect(decrypted == plaintext)

            // Truncated stream fails with truncatedStream.
            #expect(throws: VaultError.truncatedStream) {
                _ = try VaultCrypto.decryptBlob(
                    Data(encrypted.dropLast()),
                    masterKey: mk,
                    userID: tc.userID,
                    blobID: tc.blobID
                )
            }

            // Appended trailing byte causes isFinal=0 AAD mismatch on the last chunk.
            var withTrailing = encrypted
            withTrailing.append(0x00)
            #expect(throws: VaultError.authenticationFailed) {
                _ = try VaultCrypto.decryptBlob(
                    withTrailing,
                    masterKey: mk,
                    userID: tc.userID,
                    blobID: tc.blobID
                )
            }

            // Wrong blob ID fails.
            #expect(throws: VaultError.authenticationFailed) {
                _ = try VaultCrypto.decryptBlob(
                    encrypted,
                    masterKey: mk,
                    userID: tc.userID,
                    blobID: "ffffffff-ffff-4fff-8fff-ffffffffffff"
                )
            }
        }
    }

    @Test("Streaming file encryption round-trips empty, exact-boundary, and multi-chunk files")
    func streamingFileRoundTripAndErrorCleanup() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vault-blob-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let masterKey = VaultCrypto.generateMasterKey()
        let userID = UUID().uuidString
        let chunkSize: UInt32 = 4_096

        let cases: [(name: String, byteCount: Int)] = [
            ("empty", 0),
            ("exact_boundary", 4_096),
            ("multi_chunk", 15_000),
        ]

        for tc in cases {
            let blobID = UUID().uuidString
            let plainURL = tmpDir.appendingPathComponent("\(tc.name).m4a")
            let encURL = tmpDir.appendingPathComponent("\(tc.name).enc")
            let outURL = tmpDir.appendingPathComponent("\(tc.name).out")

            let source = Data((0..<tc.byteCount).map { UInt8(($0 * 17 + 3) & 0xFF) })
            try source.write(to: plainURL)

            try VaultCrypto.encryptBlobFile(
                from: plainURL,
                to: encURL,
                masterKey: masterKey,
                userID: userID,
                blobID: blobID,
                chunkSize: chunkSize
            )

            // Verify encrypted file starts with RRE1 magic and does not leak plaintext bytes for non-empty payloads.
            let encryptedBytes = try Data(contentsOf: encURL)
            #expect(encryptedBytes.prefix(4) == VaultCrypto.blobMagic)
            if tc.byteCount >= 32 {
                #expect(encryptedBytes.range(of: source.prefix(32)) == nil)
            }

            try VaultCrypto.decryptBlobFile(
                from: encURL,
                to: outURL,
                masterKey: masterKey,
                userID: userID.lowercased(),
                blobID: blobID.lowercased()
            )
            let decrypted = try Data(contentsOf: outURL)
            #expect(decrypted == source)

            // Tampered encrypted file must fail and remove partial output file.
            var tampered = encryptedBytes
            tampered[tampered.count - 1] ^= 0xFF
            let badEncURL = tmpDir.appendingPathComponent("\(tc.name).bad.enc")
            let badOutURL = tmpDir.appendingPathComponent("\(tc.name).bad.out")
            try tampered.write(to: badEncURL)

            #expect(throws: VaultError.authenticationFailed) {
                try VaultCrypto.decryptBlobFile(
                    from: badEncURL,
                    to: badOutURL,
                    masterKey: masterKey,
                    userID: userID,
                    blobID: blobID
                )
            }
            #expect(FileManager.default.fileExists(atPath: badOutURL.path) == false)

            // Truncated encrypted file fails and cleans up output.
            let truncEncURL = tmpDir.appendingPathComponent("\(tc.name).trunc.enc")
            let truncOutURL = tmpDir.appendingPathComponent("\(tc.name).trunc.out")
            try Data(encryptedBytes.dropLast()).write(to: truncEncURL)
            #expect(throws: VaultError.truncatedStream) {
                try VaultCrypto.decryptBlobFile(
                    from: truncEncURL,
                    to: truncOutURL,
                    masterKey: masterKey,
                    userID: userID,
                    blobID: blobID
                )
            }
            #expect(FileManager.default.fileExists(atPath: truncOutURL.path) == false)

            // Appended trailing byte fails and cleans up output.
            var trailingBytes = encryptedBytes
            trailingBytes.append(0x00)
            let trailEncURL = tmpDir.appendingPathComponent("\(tc.name).trail.enc")
            let trailOutURL = tmpDir.appendingPathComponent("\(tc.name).trail.out")
            try trailingBytes.write(to: trailEncURL)
            #expect(throws: VaultError.authenticationFailed) {
                try VaultCrypto.decryptBlobFile(
                    from: trailEncURL,
                    to: trailOutURL,
                    masterKey: masterKey,
                    userID: userID,
                    blobID: blobID
                )
            }
            #expect(FileManager.default.fileExists(atPath: trailOutURL.path) == false)
        }
    }

    @Test("Recovery key rotation re-wraps master key without invalidating encrypted records")
    func recoveryKeyRotationPreservesRecordAccess() throws {
        let userID = UUID().uuidString
        let recordID = UUID().uuidString
        let masterKey = VaultCrypto.generateMasterKey()
        let oldRK = RecoveryKey.generate()
        let newRK = RecoveryKey.generate()

        let wrapped1 = try VaultCrypto.wrapMasterKey(masterKey, with: oldRK, userID: userID)
        let recordCiphertext = try VaultCrypto.encryptRecord(
            Data("Deep work notes".utf8),
            masterKey: masterKey,
            userID: userID,
            recordID: recordID,
            version: 1
        )

        let recoveredOld = try VaultCrypto.unwrapMasterKey(
            wrapped1.wrappedMasterKey,
            with: oldRK,
            userID: userID,
            recoverySalt: wrapped1.recoverySalt
        )
        let wrapped2 = try VaultCrypto.wrapMasterKey(recoveredOld, with: newRK, userID: userID)

        #expect(throws: VaultError.authenticationFailed) {
            _ = try VaultCrypto.unwrapMasterKey(
                wrapped2.wrappedMasterKey,
                with: oldRK,
                userID: userID,
                recoverySalt: wrapped2.recoverySalt
            )
        }

        let recoveredNew = try VaultCrypto.unwrapMasterKey(
            wrapped2.wrappedMasterKey,
            with: newRK,
            userID: userID,
            recoverySalt: wrapped2.recoverySalt
        )
        #expect(recoveredNew == masterKey)

        let decryptedRecord = try VaultCrypto.decryptRecord(
            recordCiphertext,
            masterKey: recoveredNew,
            userID: userID,
            recordID: recordID,
            version: 1
        )
        #expect(String(decoding: decryptedRecord, as: UTF8.self) == "Deep work notes")
    }
}
