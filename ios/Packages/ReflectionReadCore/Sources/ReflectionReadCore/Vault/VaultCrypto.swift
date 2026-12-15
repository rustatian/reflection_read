import CryptoKit
import Foundation
import Security

public enum VaultCrypto {
    public static let currentVaultVersion: UInt32 = 1
    public static let envelopeVersionV1: UInt8 = 0x01
    public static let kdfIDHKDFSHA256V1 = "hkdf-sha256-v1"
    public static let masterKeyByteCount = 32
    public static let saltByteCount = 32
    public static let nonceByteCount = 12
    public static let tagByteCount = 16
    public static let wrappedMasterKeyV1ByteCount = 1 + nonceByteCount + masterKeyByteCount + tagByteCount
    public static let blobMagic = Data("RRE1".utf8)
    public static let blobHeaderByteCount = 4 + 1 + saltByteCount + 4
    public static let defaultBlobChunkSize: UInt32 = 65_536
    public static let minBlobChunkSize: UInt32 = 4_096
    public static let maxBlobChunkSize: UInt32 = 1_048_576

    public static func generateMasterKey() -> Data {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { Data($0) }
    }

    public static func randomBytes(count: Int) throws(VaultError) -> Data {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { buffer -> OSStatus in
            guard let base = buffer.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        guard status == errSecSuccess else {
            throw .keychainFailure(status)
        }
        return data
    }

    public static func deriveWrapKey(
        recoveryKey: RecoveryKey,
        userID: String,
        recoverySalt: Data
    ) throws(VaultError) -> SymmetricKey {
        guard recoverySalt.count == saltByteCount else {
            throw .invalidEnvelope
        }
        let info = Data("rr-v1:vault-wrap:\(normalizedID(userID))".utf8)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: recoveryKey.symmetricKey,
            salt: recoverySalt,
            info: info,
            outputByteCount: masterKeyByteCount
        )
    }

    public static func deriveRecordKey(
        masterKey: Data,
        recordID: String,
        recordSalt: Data
    ) throws(VaultError) -> SymmetricKey {
        guard masterKey.count == masterKeyByteCount else {
            throw .invalidKeyLength
        }
        guard recordSalt.count == saltByteCount else {
            throw .invalidEnvelope
        }
        let info = Data("rr-v1:rec:\(normalizedID(recordID))".utf8)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: masterKey),
            salt: recordSalt,
            info: info,
            outputByteCount: masterKeyByteCount
        )
    }

    public static func deriveBlobKey(
        masterKey: Data,
        blobID: String,
        blobSalt: Data
    ) throws(VaultError) -> SymmetricKey {
        guard masterKey.count == masterKeyByteCount else {
            throw .invalidKeyLength
        }
        guard blobSalt.count == saltByteCount else {
            throw .invalidEnvelope
        }
        let info = Data("rr-v1:blob:\(normalizedID(blobID))".utf8)
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: masterKey),
            salt: blobSalt,
            info: info,
            outputByteCount: masterKeyByteCount
        )
    }

    public static func wrapMasterKey(
        _ masterKey: Data,
        with recoveryKey: RecoveryKey,
        userID: String,
        vaultVersion: UInt32 = currentVaultVersion
    ) throws(VaultError) -> (recoverySalt: Data, wrappedMasterKey: Data) {
        let salt = try randomBytes(count: saltByteCount)
        let nonceBytes = try randomBytes(count: nonceByteCount)
        return try wrapMasterKey(
            masterKey,
            with: recoveryKey,
            userID: userID,
            vaultVersion: vaultVersion,
            recoverySalt: salt,
            nonce: nonceBytes
        )
    }

    static func wrapMasterKey(
        _ masterKey: Data,
        with recoveryKey: RecoveryKey,
        userID: String,
        vaultVersion: UInt32,
        recoverySalt: Data,
        nonce: Data
    ) throws(VaultError) -> (recoverySalt: Data, wrappedMasterKey: Data) {
        guard masterKey.count == masterKeyByteCount else {
            throw .invalidKeyLength
        }
        guard vaultVersion == currentVaultVersion else {
            throw .invalidEnvelope
        }
        guard recoverySalt.count == saltByteCount, nonce.count == nonceByteCount else {
            throw .invalidEnvelope
        }

        let wrapKey = try deriveWrapKey(recoveryKey: recoveryKey, userID: userID, recoverySalt: recoverySalt)
        let aad = vaultWrapAAD(userID: userID, vaultVersion: vaultVersion)
        let sealed = try sealAESGCM(plaintext: masterKey, key: wrapKey, nonceBytes: nonce, aad: aad)

        var envelope = Data()
        envelope.reserveCapacity(wrappedMasterKeyV1ByteCount)
        envelope.append(envelopeVersionV1)
        envelope.append(nonce)
        envelope.append(sealed.ciphertext)
        envelope.append(sealed.tag)
        return (recoverySalt, envelope)
    }

    public static func unwrapMasterKey(
        _ wrappedMasterKey: Data,
        with recoveryKey: RecoveryKey,
        userID: String,
        recoverySalt: Data,
        vaultVersion: UInt32 = currentVaultVersion
    ) throws(VaultError) -> Data {
        guard vaultVersion == currentVaultVersion,
            recoverySalt.count == saltByteCount,
            wrappedMasterKey.count == wrappedMasterKeyV1ByteCount,
            wrappedMasterKey[wrappedMasterKey.startIndex] == envelopeVersionV1
        else {
            throw .invalidEnvelope
        }

        let wrapKey = try deriveWrapKey(recoveryKey: recoveryKey, userID: userID, recoverySalt: recoverySalt)
        let aad = vaultWrapAAD(userID: userID, vaultVersion: vaultVersion)
        let start = wrappedMasterKey.startIndex
        let nonceBytes = Data(wrappedMasterKey[(start + 1)..<(start + 1 + nonceByteCount)])
        let ciphertext = Data(
            wrappedMasterKey[(start + 1 + nonceByteCount)..<(wrappedMasterKey.endIndex - tagByteCount)])
        let tag = Data(wrappedMasterKey[(wrappedMasterKey.endIndex - tagByteCount)..<wrappedMasterKey.endIndex])

        let plaintext = try openAESGCM(ciphertext: ciphertext, tag: tag, key: wrapKey, nonceBytes: nonceBytes, aad: aad)
        guard plaintext.count == masterKeyByteCount else {
            throw .invalidKeyLength
        }
        return plaintext
    }

    public static func encryptRecord(
        _ plaintext: Data,
        masterKey: Data,
        userID: String,
        recordID: String,
        version: UInt64
    ) throws(VaultError) -> Data {
        let recordSalt = try randomBytes(count: saltByteCount)
        let nonceBytes = try randomBytes(count: nonceByteCount)
        return try encryptRecord(
            plaintext,
            masterKey: masterKey,
            userID: userID,
            recordID: recordID,
            version: version,
            salt: recordSalt,
            nonce: nonceBytes
        )
    }

    static func encryptRecord(
        _ plaintext: Data,
        masterKey: Data,
        userID: String,
        recordID: String,
        version: UInt64,
        salt: Data,
        nonce: Data
    ) throws(VaultError) -> Data {
        guard salt.count == saltByteCount, nonce.count == nonceByteCount else {
            throw .invalidEnvelope
        }

        let recordKey = try deriveRecordKey(masterKey: masterKey, recordID: recordID, recordSalt: salt)
        let aad = recordAAD(userID: userID, recordID: recordID, version: version)
        let sealed = try sealAESGCM(plaintext: plaintext, key: recordKey, nonceBytes: nonce, aad: aad)

        var envelope = Data()
        envelope.reserveCapacity(1 + saltByteCount + nonceByteCount + plaintext.count + tagByteCount)
        envelope.append(envelopeVersionV1)
        envelope.append(salt)
        envelope.append(nonce)
        envelope.append(sealed.ciphertext)
        envelope.append(sealed.tag)
        return envelope
    }

    public static func decryptRecord(
        _ envelope: Data,
        masterKey: Data,
        userID: String,
        recordID: String,
        version: UInt64
    ) throws(VaultError) -> Data {
        let minLength = 1 + saltByteCount + nonceByteCount + tagByteCount
        guard envelope.count >= minLength,
            envelope[envelope.startIndex] == envelopeVersionV1
        else {
            throw .invalidEnvelope
        }

        let start = envelope.startIndex
        let saltStart = start + 1
        let nonceStart = saltStart + saltByteCount
        let ctStart = nonceStart + nonceByteCount
        let tagStart = envelope.endIndex - tagByteCount

        let recordSalt = Data(envelope[saltStart..<nonceStart])
        let nonceBytes = Data(envelope[nonceStart..<ctStart])
        let ciphertext = Data(envelope[ctStart..<tagStart])
        let tag = Data(envelope[tagStart..<envelope.endIndex])

        let recordKey = try deriveRecordKey(masterKey: masterKey, recordID: recordID, recordSalt: recordSalt)
        let aad = recordAAD(userID: userID, recordID: recordID, version: version)
        return try openAESGCM(ciphertext: ciphertext, tag: tag, key: recordKey, nonceBytes: nonceBytes, aad: aad)
    }

    public static func encryptBlob(
        _ plaintext: Data,
        masterKey: Data,
        userID: String,
        blobID: String,
        chunkSize: UInt32 = defaultBlobChunkSize
    ) throws(VaultError) -> Data {
        guard chunkSize >= minBlobChunkSize && chunkSize <= maxBlobChunkSize else {
            throw .invalidChunkSize
        }
        let salt = try randomBytes(count: saltByteCount)
        let chunkLimit = Int(chunkSize)
        let chunkCount = max((plaintext.count + chunkLimit - 1) / chunkLimit, 1)
        var nonces: [Data] = []
        nonces.reserveCapacity(chunkCount)
        for _ in 0..<chunkCount {
            nonces.append(try randomBytes(count: nonceByteCount))
        }
        return try encryptBlob(
            plaintext,
            masterKey: masterKey,
            userID: userID,
            blobID: blobID,
            chunkSize: chunkSize,
            blobSalt: salt,
            chunkNonces: nonces
        )
    }

    static func encryptBlob(
        _ plaintext: Data,
        masterKey: Data,
        userID: String,
        blobID: String,
        chunkSize: UInt32,
        blobSalt: Data,
        chunkNonces: [Data]
    ) throws(VaultError) -> Data {
        guard chunkSize >= minBlobChunkSize && chunkSize <= maxBlobChunkSize else {
            throw .invalidChunkSize
        }

        let blobKey = try deriveBlobKey(masterKey: masterKey, blobID: blobID, blobSalt: blobSalt)
        let chunkLimit = Int(chunkSize)
        let chunkCount = max((plaintext.count + chunkLimit - 1) / chunkLimit, 1)

        guard chunkNonces.count == chunkCount else {
            throw .invalidEnvelope
        }

        var output = Data()
        output.reserveCapacity(blobHeaderByteCount + plaintext.count + chunkCount * (4 + nonceByteCount + tagByteCount))
        output.append(blobMagic)
        output.append(envelopeVersionV1)
        output.append(blobSalt)
        appendBigEndian(chunkSize, to: &output)

        for chunkIndex in 0..<chunkCount {
            let rangeStart = plaintext.startIndex + (chunkIndex * chunkLimit)
            let rangeEnd = min(rangeStart + chunkLimit, plaintext.endIndex)
            let chunk = Data(plaintext[rangeStart..<rangeEnd])
            let isFinal = chunkIndex == (chunkCount - 1)
            let nonceBytes = chunkNonces[chunkIndex]
            guard nonceBytes.count == nonceByteCount else {
                throw .invalidEnvelope
            }

            let aad = blobChunkAAD(userID: userID, blobID: blobID, chunkIndex: UInt32(chunkIndex), isFinal: isFinal)
            let sealed = try sealAESGCM(plaintext: chunk, key: blobKey, nonceBytes: nonceBytes, aad: aad)
            appendBigEndian(UInt32(chunk.count), to: &output)
            output.append(nonceBytes)
            output.append(sealed.ciphertext)
            output.append(sealed.tag)
        }

        return output
    }

    public static func decryptBlob(
        _ encrypted: Data,
        masterKey: Data,
        userID: String,
        blobID: String
    ) throws(VaultError) -> Data {
        let header = try parseBlobHeader(encrypted)
        let blobKey = try deriveBlobKey(masterKey: masterKey, blobID: blobID, blobSalt: header.blobSalt)

        var output = Data()
        var offset = encrypted.startIndex + blobHeaderByteCount
        var chunkIndex: UInt32 = 0

        while true {
            guard offset + 4 + nonceByteCount + tagByteCount <= encrypted.endIndex else {
                throw .truncatedStream
            }
            let ctLen = readBigEndianUInt32(encrypted, at: offset)
            guard ctLen <= header.chunkSize else {
                throw .invalidEnvelope
            }
            offset += 4
            let frameEnd = offset + nonceByteCount + Int(ctLen) + tagByteCount
            guard frameEnd <= encrypted.endIndex else {
                throw .truncatedStream
            }

            let nonceBytes = Data(encrypted[offset..<(offset + nonceByteCount)])
            let ctStart = offset + nonceByteCount
            let tagStart = ctStart + Int(ctLen)
            let ciphertext = Data(encrypted[ctStart..<tagStart])
            let tag = Data(encrypted[tagStart..<frameEnd])
            offset = frameEnd

            let isFinal = offset == encrypted.endIndex
            let aad = blobChunkAAD(userID: userID, blobID: blobID, chunkIndex: chunkIndex, isFinal: isFinal)
            let plainChunk = try openAESGCM(
                ciphertext: ciphertext, tag: tag, key: blobKey, nonceBytes: nonceBytes, aad: aad)
            output.append(plainChunk)

            if isFinal {
                return output
            }
            chunkIndex &+= 1
        }
    }

    public static func encryptBlobFile(
        from inputURL: URL,
        to outputURL: URL,
        masterKey: Data,
        userID: String,
        blobID: String,
        chunkSize: UInt32 = defaultBlobChunkSize
    ) throws(VaultError) {
        guard chunkSize >= minBlobChunkSize && chunkSize <= maxBlobChunkSize else {
            throw .invalidChunkSize
        }

        let salt = try randomBytes(count: saltByteCount)
        let blobKey = try deriveBlobKey(masterKey: masterKey, blobID: blobID, blobSalt: salt)

        let reader: FileHandle
        do {
            reader = try FileHandle(forReadingFrom: inputURL)
        } catch {
            throw .ioFailure("open input file: \(error.localizedDescription)")
        }
        defer { try? reader.close() }

        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil) else {
            throw .ioFailure("create output file")
        }
        let writer: FileHandle
        do {
            writer = try FileHandle(forWritingTo: outputURL)
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw .ioFailure("open output file: \(error.localizedDescription)")
        }

        var succeeded = false
        defer {
            try? writer.close()
            if !succeeded {
                try? FileManager.default.removeItem(at: outputURL)
            }
        }

        var header = Data()
        header.reserveCapacity(blobHeaderByteCount)
        header.append(blobMagic)
        header.append(envelopeVersionV1)
        header.append(salt)
        appendBigEndian(chunkSize, to: &header)
        try writeAll(header, to: writer)

        let chunkLimit = Int(chunkSize)
        var currentChunk = try readUpTo(chunkLimit, from: reader)
        var chunkIndex: UInt32 = 0

        while true {
            let nextChunk = currentChunk.isEmpty ? Data() : try readUpTo(chunkLimit, from: reader)
            let isFinal = nextChunk.isEmpty
            let nonceBytes = try randomBytes(count: nonceByteCount)
            let aad = blobChunkAAD(userID: userID, blobID: blobID, chunkIndex: chunkIndex, isFinal: isFinal)
            let sealed = try sealAESGCM(plaintext: currentChunk, key: blobKey, nonceBytes: nonceBytes, aad: aad)

            var frame = Data()
            frame.reserveCapacity(4 + nonceByteCount + currentChunk.count + tagByteCount)
            appendBigEndian(UInt32(currentChunk.count), to: &frame)
            frame.append(nonceBytes)
            frame.append(sealed.ciphertext)
            frame.append(sealed.tag)
            try writeAll(frame, to: writer)

            if isFinal {
                break
            }
            currentChunk = nextChunk
            chunkIndex &+= 1
        }

        succeeded = true
    }

    public static func decryptBlobFile(
        from inputURL: URL,
        to outputURL: URL,
        masterKey: Data,
        userID: String,
        blobID: String
    ) throws(VaultError) {
        let reader: FileHandle
        do {
            reader = try FileHandle(forReadingFrom: inputURL)
        } catch {
            throw .ioFailure("open encrypted input file: \(error.localizedDescription)")
        }
        defer { try? reader.close() }

        let fileSize: UInt64
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: inputURL.path)
            guard let size = attrs[.size] as? NSNumber else {
                throw VaultError.ioFailure("read encrypted file size")
            }
            fileSize = size.uint64Value
        } catch let err as VaultError {
            throw err
        } catch {
            throw .ioFailure("stat encrypted input file: \(error.localizedDescription)")
        }

        let headerBytes = try readExact(blobHeaderByteCount, from: reader)
        let header = try parseBlobHeader(headerBytes)
        let blobKey = try deriveBlobKey(masterKey: masterKey, blobID: blobID, blobSalt: header.blobSalt)

        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil) else {
            throw .ioFailure("create decrypted output file")
        }
        let writer: FileHandle
        do {
            writer = try FileHandle(forWritingTo: outputURL)
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw .ioFailure("open decrypted output file: \(error.localizedDescription)")
        }

        var succeeded = false
        defer {
            try? writer.close()
            if !succeeded {
                try? FileManager.default.removeItem(at: outputURL)
            }
        }

        var bytesConsumed = UInt64(blobHeaderByteCount)
        var chunkIndex: UInt32 = 0

        while true {
            let lenBytes = try readExact(4, from: reader)
            let ctLen = readBigEndianUInt32(lenBytes, at: lenBytes.startIndex)
            guard ctLen <= header.chunkSize else {
                throw .invalidEnvelope
            }

            let frameLength = nonceByteCount + Int(ctLen) + tagByteCount
            let frameBytes = try readExact(frameLength, from: reader)
            bytesConsumed += UInt64(4 + frameLength)

            if bytesConsumed > fileSize {
                throw .truncatedStream
            }

            let isFinal = bytesConsumed == fileSize
            let nonceBytes = Data(frameBytes.prefix(nonceByteCount))
            let ctStart = frameBytes.startIndex + nonceByteCount
            let tagStart = ctStart + Int(ctLen)
            let ciphertext = Data(frameBytes[ctStart..<tagStart])
            let tag = Data(frameBytes[tagStart..<frameBytes.endIndex])

            let aad = blobChunkAAD(userID: userID, blobID: blobID, chunkIndex: chunkIndex, isFinal: isFinal)
            let plainChunk = try openAESGCM(
                ciphertext: ciphertext, tag: tag, key: blobKey, nonceBytes: nonceBytes, aad: aad)
            if !plainChunk.isEmpty {
                try writeAll(plainChunk, to: writer)
            }

            if isFinal {
                let trailing = try readUpTo(1, from: reader)
                guard trailing.isEmpty else {
                    throw .trailingStreamData
                }
                break
            }
            chunkIndex &+= 1
        }

        succeeded = true
    }

    // MARK: - Internal Helpers

    private struct BlobHeader {
        let blobSalt: Data
        let chunkSize: UInt32
    }

    private static func parseBlobHeader(_ data: Data) throws(VaultError) -> BlobHeader {
        guard data.count >= blobHeaderByteCount else {
            throw .invalidEnvelope
        }
        let start = data.startIndex
        guard Data(data[start..<(start + 4)]) == blobMagic,
            data[start + 4] == envelopeVersionV1
        else {
            throw .invalidEnvelope
        }
        let salt = Data(data[(start + 5)..<(start + 5 + saltByteCount)])
        let chunkSize = readBigEndianUInt32(data, at: start + 5 + saltByteCount)
        guard chunkSize >= minBlobChunkSize && chunkSize <= maxBlobChunkSize else {
            throw .invalidChunkSize
        }
        return BlobHeader(blobSalt: salt, chunkSize: chunkSize)
    }

    private static func normalizedID(_ id: String) -> String {
        id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func vaultWrapAAD(userID: String, vaultVersion: UInt32) -> Data {
        Data("rr-v1|vault|\(normalizedID(userID))|\(vaultVersion)".utf8)
    }

    private static func recordAAD(userID: String, recordID: String, version: UInt64) -> Data {
        var aad = Data("rr-v1|rec|\(normalizedID(userID))|\(normalizedID(recordID))|".utf8)
        var be = version.bigEndian
        withUnsafeBytes(of: &be) { aad.append(contentsOf: $0) }
        return aad
    }

    private static func blobChunkAAD(userID: String, blobID: String, chunkIndex: UInt32, isFinal: Bool) -> Data {
        var aad = Data("rr-v1|blob|\(normalizedID(userID))|\(normalizedID(blobID))|".utf8)
        appendBigEndian(chunkIndex, to: &aad)
        aad.append(isFinal ? 1 : 0)
        return aad
    }

    private static func appendBigEndian(_ value: UInt32, to data: inout Data) {
        var be = value.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func readBigEndianUInt32(_ data: Data, at index: Data.Index) -> UInt32 {
        let b0 = UInt32(data[index]) << 24
        let b1 = UInt32(data[index + 1]) << 16
        let b2 = UInt32(data[index + 2]) << 8
        let b3 = UInt32(data[index + 3])
        return b0 | b1 | b2 | b3
    }

    private static func sealAESGCM(
        plaintext: Data,
        key: SymmetricKey,
        nonceBytes: Data,
        aad: Data
    ) throws(VaultError) -> AES.GCM.SealedBox {
        do {
            let nonce = try AES.GCM.Nonce(data: nonceBytes)
            return try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)
        } catch {
            throw .invalidEnvelope
        }
    }

    private static func openAESGCM(
        ciphertext: Data,
        tag: Data,
        key: SymmetricKey,
        nonceBytes: Data,
        aad: Data
    ) throws(VaultError) -> Data {
        let box: AES.GCM.SealedBox
        do {
            let nonce = try AES.GCM.Nonce(data: nonceBytes)
            box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
        } catch {
            throw .invalidEnvelope
        }
        do {
            return try AES.GCM.open(box, using: key, authenticating: aad)
        } catch {
            throw .authenticationFailed
        }
    }

    private static func readUpTo(_ count: Int, from handle: FileHandle) throws(VaultError) -> Data {
        do {
            return try handle.read(upToCount: count) ?? Data()
        } catch {
            throw .ioFailure("read file: \(error.localizedDescription)")
        }
    }

    private static func readExact(_ count: Int, from handle: FileHandle) throws(VaultError) -> Data {
        var collected = Data()
        collected.reserveCapacity(count)
        while collected.count < count {
            let chunk = try readUpTo(count - collected.count, from: handle)
            if chunk.isEmpty {
                throw .truncatedStream
            }
            collected.append(chunk)
        }
        return collected
    }

    private static func writeAll(_ data: Data, to handle: FileHandle) throws(VaultError) {
        do {
            try handle.write(contentsOf: data)
        } catch {
            throw .ioFailure("write file: \(error.localizedDescription)")
        }
    }
}
