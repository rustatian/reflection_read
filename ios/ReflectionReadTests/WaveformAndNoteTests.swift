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
        PowerCase(
            name: "silence floor -160 dB clamps to low floor", decibels: -160, minExpected: 0.05, maxExpected: 0.1),
        PowerCase(name: "quiet speech -40 dB maps mid-low", decibels: -40, minExpected: 0.25, maxExpected: 0.45),
        PowerCase(name: "normal speech -20 dB maps mid-high", decibels: -20, minExpected: 0.6, maxExpected: 0.8),
        PowerCase(name: "peak 0 dB maps to 1.0", decibels: 0, minExpected: 0.99, maxExpected: 1.0),
        PowerCase(name: "NaN dB sanitizes safely to floor", decibels: .nan, minExpected: 0.05, maxExpected: 0.1),
        PowerCase(name: "positive infinity maps to peak 1.0", decibels: .infinity, minExpected: 0.99, maxExpected: 1.0),
        PowerCase(name: "negative infinity maps to floor", decibels: -.infinity, minExpected: 0.05, maxExpected: 0.1),
    ]

    private static let resampleCases: [ResampleCase] = [
        ResampleCase(name: "empty raw samples produce 40 floor bars", samples: [], targetCount: 40),
        ResampleCase(name: "single sample expands cleanly to 40 bars", samples: [0.75], targetCount: 40),
        ResampleCase(
            name: "short 8-sample recording upsamples to 40 bars", samples: [0.1, 0.4, 0.8, 0.6, 0.9, 0.3, 0.5, 0.2],
            targetCount: 40),
        ResampleCase(
            name: "exact 40-sample recording preserves 40 bars", samples: Array(repeating: 0.5, count: 40),
            targetCount: 40),
        ResampleCase(
            name: "long 3000-sample 5-minute recording downsamples to 40 bars",
            samples: (0..<3000).map { Float($0 % 10) / 10.0 }, targetCount: 40),
        ResampleCase(
            name: "out-of-range and NaN raw samples clamp into 0...1", samples: [-2.0, .nan, .infinity, 5.0, 0.5],
            targetCount: 40),
    ]

    private static let noteContentCases: [NoteContentCase] = [
        NoteContentCase(
            name: "valid note trims leading and trailing whitespace", input: "  Strategic giving matters. \n",
            expectedError: nil, expectedTrimmed: "Strategic giving matters."),
        NoteContentCase(name: "rejects empty string", input: "", expectedError: .emptyContent, expectedTrimmed: nil),
        NoteContentCase(
            name: "rejects whitespace-only string", input: " \n\t ", expectedError: .emptyContent, expectedTrimmed: nil),
        NoteContentCase(
            name: "accepts exact 20000 character note", input: String(repeating: "a", count: 20_000),
            expectedError: nil, expectedTrimmed: String(repeating: "a", count: 20_000)),
        NoteContentCase(
            name: "rejects 20001 character note", input: String(repeating: "a", count: 20_001),
            expectedError: .contentTooLong, expectedTrimmed: nil),
        NoteContentCase(
            name: "accepts multi-scalar emoji within 20000 unicode scalar limit",
            input: String(repeating: "👨‍👩‍👧‍👦", count: 2_857), expectedError: nil,
            expectedTrimmed: String(repeating: "👨‍👩‍👧‍👦", count: 2_857)),
        NoteContentCase(
            name: "rejects multi-scalar emoji exceeding 20000 unicode scalar limit",
            input: String(repeating: "👨‍👩‍👧‍👦", count: 2_858), expectedError: .contentTooLong, expectedTrimmed: nil),
    ]

    private static let filterCases: [FilterCase] = [
        FilterCase(
            name: "all time matches old voice note", filter: .allTime, kind: .voice, ageDays: 90, expectedMatch: true),
        FilterCase(
            name: "last 7 days includes exact 7-day boundary", filter: .last7Days, kind: .text, ageDays: 7.0,
            expectedMatch: true),
        FilterCase(
            name: "last 7 days excludes just past 7-day boundary", filter: .last7Days, kind: .text, ageDays: 7.001,
            expectedMatch: false),
        FilterCase(
            name: "last 30 days includes exact 30-day boundary", filter: .last30Days, kind: .voice, ageDays: 30.0,
            expectedMatch: true),
        FilterCase(
            name: "last 30 days excludes just past 30-day boundary", filter: .last30Days, kind: .voice, ageDays: 30.001,
            expectedMatch: false),
        FilterCase(
            name: "voice only matches voice note", filter: .voiceOnly, kind: .voice, ageDays: 1, expectedMatch: true),
        FilterCase(
            name: "voice only excludes text note", filter: .voiceOnly, kind: .text, ageDays: 1, expectedMatch: false),
        FilterCase(
            name: "text only matches text note", filter: .textOnly, kind: .text, ageDays: 1, expectedMatch: true),
        FilterCase(
            name: "text only excludes voice note", filter: .textOnly, kind: .voice, ageDays: 1, expectedMatch: false),
    ]

    private struct DurationCase: Sendable, CustomTestStringConvertible {
        let name: String
        let seconds: Int
        let expected: String

        var testDescription: String { name }
    }

    private static let durationCases: [DurationCase] = [
        DurationCase(name: "negative seconds clamp to 0:00", seconds: -5, expected: "0:00"),
        DurationCase(name: "zero seconds format as 0:00", seconds: 0, expected: "0:00"),
        DurationCase(name: "single-digit seconds zero-pad", seconds: 5, expected: "0:05"),
        DurationCase(name: "exact minute rolls over seconds", seconds: 60, expected: "1:00"),
        DurationCase(name: "multi-minute duration formats minutes and seconds", seconds: 125, expected: "2:05"),
        DurationCase(name: "five-minute recording cap formats as 5:00", seconds: 300, expected: "5:00"),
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

    @Test
    func resamplesExactBucketPeaksAndLinearInterpolation() {
        #expect(WaveformPeakSampler.resample([0.1, 0.9, 0.2, 0.4], to: 2) == [0.9, 0.4])
        #expect(WaveformPeakSampler.resample([0.25, 0.5, 1.0], to: 5) == [0.25, 0.375, 0.5, 0.75, 1.0])
        #expect(WaveformPeakSampler.resample([0.5, 0.8], to: 0).isEmpty)
    }

    @Test(arguments: durationCases)
    private func formatsDurationForDisplay(_ testCase: DurationCase) {
        #expect(WaveformPeakSampler.formatDuration(testCase.seconds) == testCase.expected)
    }

    @Test(arguments: noteContentCases)
    private func validatesNoteContentAgainstBackendLimits(_ testCase: NoteContentCase) {
        let result = NoteFormValidator.validate(testCase.input)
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
