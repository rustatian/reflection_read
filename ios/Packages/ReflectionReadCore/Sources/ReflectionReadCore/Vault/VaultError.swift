import Foundation

public enum VaultError: Error, Sendable, Equatable {
    case invalidRecoveryKeyFormat
    case invalidRecoveryKeyChecksum
    case invalidKeyLength
    case invalidEnvelope
    case invalidChunkSize
    case authenticationFailed
    case truncatedStream
    case trailingStreamData
    case ioFailure(String)
    case keychainFailure(OSStatus)
    case vaultLocked
    case vaultAlreadyExists
    case versionConflict
}
