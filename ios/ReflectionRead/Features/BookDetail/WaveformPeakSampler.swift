import Foundation

enum NoteValidationError: Error, Equatable, Sendable, LocalizedError {
    case emptyContent
    case contentTooLong

    var errorDescription: String? {
        switch self {
        case .emptyContent:
            "Enter a thought before saving."
        case .contentTooLong:
            "Notes must be 20,000 characters or fewer."
        }
    }
}

enum WaveformPeakSampler {
    static let targetBarCount = 40
    static let maxRecordingDurationSec = 300
    static let maxVoiceBytes = 2 * 1024 * 1024
    static let maxNoteContentLength = 20_000
    private static let minPeak: Float = 0.06
    private static let floorDecibels: Float = -60.0

    static func normalizedPower(decibels: Float) -> Float {
        guard decibels.isFinite else {
            return decibels.isNaN ? minPeak : (decibels > 0 ? 1.0 : minPeak)
        }
        if decibels <= floorDecibels {
            return minPeak
        }
        if decibels >= 0 {
            return 1.0
        }
        let normalized = (decibels - floorDecibels) / abs(floorDecibels)
        return min(1.0, max(minPeak, normalized))
    }

    static func resample(_ rawSamples: [Float], to targetCount: Int = targetBarCount) -> [Float] {
        guard targetCount > 0 else { return [] }
        guard !rawSamples.isEmpty else {
            return Array(repeating: minPeak, count: targetCount)
        }

        let sanitized = rawSamples.map { sample -> Float in
            guard sample.isFinite else { return minPeak }
            return min(1.0, max(minPeak, sample))
        }

        if sanitized.count == targetCount {
            return sanitized
        }
        if sanitized.count == 1 {
            return Array(repeating: sanitized[0], count: targetCount)
        }

        if sanitized.count > targetCount {
            // Downsample by taking the peak amplitude inside each time bucket so speech transients stay crisp.
            var result: [Float] = []
            result.reserveCapacity(targetCount)
            for bucket in 0..<targetCount {
                let start = bucket * sanitized.count / targetCount
                let end = max(start + 1, (bucket + 1) * sanitized.count / targetCount)
                let slice = sanitized[start..<min(end, sanitized.count)]
                result.append(slice.max() ?? minPeak)
            }
            return result
        }

        // Upsample shorter clips smoothly via linear interpolation.
        var result: [Float] = []
        result.reserveCapacity(targetCount)
        let lastIndex = Float(sanitized.count - 1)
        let denom = Float(max(1, targetCount - 1))
        for i in 0..<targetCount {
            let position = Float(i) * lastIndex / denom
            let lower = Int(position.rounded(.down))
            let upper = min(sanitized.count - 1, lower + 1)
            let fraction = position - Float(lower)
            let interpolated = sanitized[lower] + (sanitized[upper] - sanitized[lower]) * fraction
            result.append(min(1.0, max(minPeak, interpolated)))
        }
        return result
    }

    static func validateNoteContent(_ raw: String) -> Result<String, NoteValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .failure(.emptyContent)
        }
        if trimmed.count > maxNoteContentLength {
            return .failure(.contentTooLong)
        }
        return .success(trimmed)
    }

    static func formatDuration(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        let minutes = clamped / 60
        let remainder = clamped % 60
        return String(format: "%d:%02d", minutes, remainder)
    }
}
