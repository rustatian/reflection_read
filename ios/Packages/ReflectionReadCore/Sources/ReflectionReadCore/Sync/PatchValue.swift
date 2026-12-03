public enum PatchValue<Value: Codable & Sendable & Equatable>: Codable, Sendable, Equatable {
    case unchanged
    case set(Value)
    case clear
}
