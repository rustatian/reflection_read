import Foundation
import ReflectionReadCore
import Testing
@testable import ReflectionRead

struct WaveformAndNoteTests {
    private struct PowerCase: Sendable, CustomTestStringConvertible {
        let name: String
        let decibels: Float
        let minExpected: Float
        let maxExpected: Float

        var testDescription: String { name }
    }

    private struct ResampleCase: Sendable, CustomTestStringConvertible {
        let name: String
        let samples: [Float]
        let targetCount: Int

        var testDescription: String { name }
    }

    private struct NoteContentCase: Sendable, CustomTestStringConvertible {
        let name: String
        let input: String
        let expectedError: NoteValidationError?
        let expectedTrimmed: String?

        var testDescription: String { name }
    }

    private struct FilterCase: Sendable, CustomTestStringConvertible {
        let name: String
        let filter: BookNotesFilter
        let kind: NoteKindValue
        let ageDays: Double
        let expectedMatch: Bool

        var testDescription: String { name }
    }

    private static let powerCases: [PowerCase] = [
        PowerCase(name: "silence floor -160 dB clamps to low floor", decibels: -160, minExpected: 0.05, maxExpected: 0.1),
        PowerCase(name: "quiet speech -40 dB maps mid-low", decibels: -40, minExpected: 0.25, maxExpected: 0.45),
        PowerCase(name: "normal speech -20 dB maps mid-high", decibels: -20, minExpected: 0.6, maxExpected: 0.8),
        PowerCase(name: "peak 0 dB maps to 1.0", decibels: 0, minExpected: 0.99, maxExpected: 1.0),
        PowerCase(name: "NaN dB sanitizes safely to floor", decibels: .nan, minExpected: 0.05, maxExpected: 0.1),
        PowerCase(name: "positive infinity sanitizes safely", decibels: .infinity, minExpected: 0.05, maxExpected: 1.0),
    ]

    private static let resampleCases: [ResampleCase] = [
        ResampleCase(name: "empty raw samples produce 40 floor bars", samples: [], targetCount: 40),
        ResampleCase(name: "single sample expands cleanly to 40 bars", samples: [0.75], targetCount: 40),
        ResampleCase(name: "short 8-sample recording upsamples to 40 bars", samples: [0.1, 0.4, 0.8, 0.6, 0.9, 0.3, 0.5, 0.2], targetCount: 40),
        ResampleCase(name: "exact 40-sample recording preserves 40 bars", samples: Array(repeating: 0.5, count: 40), targetCount: 40),
        ResampleCase(name: "long 3000-sample 5-minute recording downsamples to 40 bars", samples: (0..<3000).map { Float($0 % 10) / 10.0 }, targetCount: 40),
        ResampleCase(name: "out-of-range and NaN raw samples clamp into 0...1", samples: [-2.0, .nan, .infinity, 5.0, 0.5], targetCount: 40),
    ]

    private static let noteContentCases: [NoteContentCase] = [
        NoteContentCase(name: "valid note trims leading and trailing whitespace", input: "  Strategic giving matters. \n", expectedError: nil, expectedTrimmed: "Strategic giving matters."),
        NoteContentCase(name: "rejects empty string", input: "", expectedError: .emptyContent, expectedTrimmed: nil),
        NoteContentCase(name: "rejects whitespace-only string", input: " \n\t ", expectedError: .emptyContent, expectedTrimmed: nil),
        NoteContentCase(name: "accepts exact 20000 character note", input: String(repeating: "a", count: 20_000), expectedError: nil, expectedTrimmed: String(repeating: "a", count: 20_000)),
        NoteContentCase(name: "rejects 20001 character note", input: String(repeating: "a", count: 20_001), expectedError: .contentTooLong, expectedTrimmed: nil),
    ]

    private static let filterCases: [FilterCase] = [
        FilterCase(name: "all time matches old voice note", filter: .allTime, kind: .voice, ageDays: 90, expectedMatch: true),
        FilterCase(name: "last 7 days includes 3-day old note", filter: .last7Days, kind: .text, ageDays: 3, expectedMatch: true),
        FilterCase(name: "last 7 days excludes 10-day old note", filter: .last7Days, kind: .text, ageDays: 10, expectedMatch: false),
        FilterCase(name: "last 30 days includes 20-day old note", filter: .last30Days, kind: .voice, ageDays: 20, expectedMatch: true),
        FilterCase(name: "last 30 days excludes 45-day old note", filter: .last30Days, kind: .voice, ageDays: 45, expectedMatch: false),
        FilterCase(name: "voice only matches voice note", filter: .voiceOnly, kind: .voice, ageDays: 1, expectedMatch: true),
        FilterCase(name: "voice only excludes text note", filter: .voiceOnly, kind: .text, ageDays: 1, expectedMatch: false),
        FilterCase(name: "text only matches text note", filter: .textOnly, kind: .text, ageDays: 1, expectedMatch: true),
        FilterCase(name: "text only excludes voice note", filter: .textOnly, kind: .voice, ageDays: 1, expectedMatch: false),
    ]

    @Test(arguments: powerCases)
    private func mapsDecibelsToSafeNormalizedAmplitude(_ testCase: PowerCase) {
        let value = WaveformPeakSampler.normalizedPower(decibels: testCase.decibels)
        #expect(value.isFinite)
        #expect(value >= testCase.minExpected)
        #expect(value <= testCase.maxExpected)
    }

    @Test(arguments: resampleCases)
    private func resamplesWaveformPeaksWithinBackendContract(_ testCase: ResampleCase) {
        let peaks = WaveformPeakSampler.resample(testCase.samples, to: testCase.targetCount)
        #expect(peaks.count == testCase.targetCount)
        #expect(peaks.allSatisfy { $0.isFinite && $0 >= 0.0 && $0 <= 1.0 })
    }

    @Test(arguments: noteContentCases)
    private func validatesNoteContentAgainstBackendLimits(_ testCase: NoteContentCase) {
        let result = WaveformPeakSampler.validateNoteContent(testCase.input)
        switch (result, testCase.expectedError) {
        case let (.success(trimmed), nil):
            #expect(trimmed == testCase.expectedTrimmed)
        case let (.failure(error), expected?):
            #expect(error == expected)
        default:
            Issue.record("Unexpected validation outcome for \(testCase.name): \(result)")
        }
    }

    @Test(arguments: filterCases)
    private func filtersNotesByTimeRangeAndKind(_ testCase: FilterCase) {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let note = LocalNote(
            id: "01950000-0000-7000-8000-000000000701",
            userBookID: "01950000-0000-7000-8000-000000000700",
            kind: testCase.kind,
            content: "Sample",
            createdAt: now.addingTimeInterval(-testCase.ageDays * 86_400)
        )
        #expect(testCase.filter.matches(note, now: now) == testCase.expectedMatch)
    }
}
