import XCTest
import os
@testable import VoiceInk

final class CohereMetalPiecesTests: XCTestCase {
    private struct EngineError: Error {}

    private let second = 16_000
    private let logger = Logger(subsystem: "com.prakashjoshipax.voiceink", category: "CohereMetalPiecesTests")

    private func audio(_ count: Int, quietAt starts: [Int] = []) -> [Float] {
        var samples = [Float](repeating: 0.1, count: count)
        for start in starts { samples.replaceSubrange(start..<(start + 1_600), with: repeatElement(0.01, count: 1_600)) }
        return samples
    }

    private func transcribe(
        _ samples: [Float], language: String = "en", run: ([Float]) async throws -> String
    ) async throws -> String {
        try await CohereMetalPieces.transcribe(samples, language: language, logger: logger, run: run)
    }

    // MARK: - Splitter

    func testUpToThirtyFiveSecondsIsOnePiece() {
        XCTAssertEqual(CohereMetalPieces.split(audio(35 * second)), [0..<560_000])
        XCTAssertEqual(CohereMetalPieces.split(audio(35 * second + 1)).count, 2)
    }

    func testPiecesCoverTheRecordingOnce() {
        let samples = (0..<(121 * second + 7)).map { Float(($0 * 7_919) % 1_009) / 1_009 }
        let pieces = CohereMetalPieces.split(samples)
        XCTAssertGreaterThan(pieces.count, 3)
        XCTAssertEqual(pieces.first?.lowerBound, 0)
        XCTAssertEqual(pieces.last?.upperBound, samples.count)
        for (piece, next) in zip(pieces, pieces.dropFirst()) {
            XCTAssertEqual(piece.upperBound, next.lowerBound)
            XCTAssertGreaterThanOrEqual(piece.count, 30 * second)
        }
        XCTAssertTrue(pieces.allSatisfy { !$0.isEmpty && $0.count <= 35 * second })
    }

    func testCutsAtTheQuietestWindow() {
        let first = 488_000
        let second = first + 480_000 + 32_000
        let samples = audio(80 * self.second, quietAt: [100_000, first, second])
        XCTAssertEqual(CohereMetalPieces.split(samples), [0..<first, first..<second, second..<samples.count])
    }

    func testFirstOfEquallyQuietWindowsWins() {
        XCTAssertEqual(CohereMetalPieces.split(audio(40 * second, quietAt: [500_800, 520_000])).first, 0..<500_800)
    }

    func testLastWindowIsNeverTried() {
        XCTAssertEqual(CohereMetalPieces.split(audio(40 * second, quietAt: [558_400])).first, 0..<480_000)
        XCTAssertEqual(CohereMetalPieces.split(audio(40 * second, quietAt: [556_800])).first, 0..<556_800)
    }

    // MARK: - Piece by piece

    func testTranscribesPiecesInOrderThenRepairsWithClips() async throws {
        var samples = audio(40 * second, quietAt: [488_000])
        samples[0] = 0.5
        samples[488_000] = 0.6
        let answers = ["We sent it to the.", "Vendor on Monday.", "we sent it to the vendor on Monday.", "we sent it to the vendor on Monday."]
        var runs: [[Float]] = []
        let text = try await transcribe(samples) { audio in
            runs.append(audio)
            return answers[runs.count - 1]
        }
        XCTAssertEqual(text, "We sent it to the vendor on Monday.")
        XCTAssertEqual(runs[0], Array(samples[..<488_000]))
        XCTAssertEqual(runs[1], Array(samples[488_000...]))
        XCTAssertEqual(runs[2], Array(samples[(488_000 - 8 * second)..<(488_000 + 8 * second)]))
        // The recording ends 9.5 s after the cut, so the longer clip stops there.
        XCTAssertEqual(runs[3], Array(samples[(488_000 - 15 * second)...]))
        XCTAssertEqual(runs.count, 4)
    }

    func testSilentPieceAddsNothingAndItsJoinIsLeftAlone() async throws {
        let cases: [([String], String)] = [
            (["We sent it to the.", "", "Vendor on Monday."], "We sent it to the. Vendor on Monday."),
            (["", "Vendor on Monday.", ""], "Vendor on Monday."),
            (["", "", ""], ""),
        ]
        for (answers, expected) in cases {
            var runs = 0
            let text = try await transcribe(audio(70 * second)) { _ in
                runs += 1
                return answers[runs - 1]
            }
            XCTAssertEqual(text, expected)
            XCTAssertEqual(runs, 3)
        }
    }

    func testChineseAndJapaneseJoinWithoutSpaces() async throws {
        for language in ["zh", "ja"] {
            var runs = 0
            let text = try await transcribe(audio(40 * second), language: language) { _ in
                runs += 1
                return ["你好.", "世界."][runs - 1]
            }
            XCTAssertEqual(text, "你好.世界.")
            XCTAssertEqual(runs, 2)
        }
    }

    func testFailedClipLeavesItsJoinAlone() async throws {
        var runs = 0
        let text = try await transcribe(audio(40 * second)) { _ in
            runs += 1
            if runs > 2 { throw EngineError() }
            return ["We sent it to the.", "Vendor on Monday."][runs - 1]
        }
        XCTAssertEqual(text, "We sent it to the. Vendor on Monday.")
        XCTAssertEqual(runs, 3)
    }

    func testFailedPieceFailsTheRecording() async {
        var runs = 0
        do {
            _ = try await transcribe(audio(70 * second)) { _ in
                runs += 1
                if runs == 2 { throw EngineError() }
                return "Vendor on Monday."
            }
            XCTFail("Expected the engine's error")
        } catch {
            XCTAssertTrue(error is EngineError)
        }
        XCTAssertEqual(runs, 2)
    }

    func testCancellationStopsAtTheCurrentPieceOrClip() async {
        let answers = ["We sent it to the.", "Vendor on Monday.", "we sent it to the vendor on Monday."]
        for cancelledRun in 1...3 {
            for engineThrows in [true, false] {
                var runs = 0
                let task = Task {
                    try await transcribe(audio(40 * second)) { _ in
                        runs += 1
                        if runs == cancelledRun {
                            withUnsafeCurrentTask { $0?.cancel() }
                            if engineThrows { throw EngineError() }
                        }
                        return answers[runs - 1]
                    }
                }
                let result = await task.result
                XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
                XCTAssertEqual(runs, cancelledRun)
            }
        }
    }

    // MARK: - Log line

    func testLogLine() {
        let joins: [CutPhraseRepair.Join] = [
            .init(cutMs: 33_000, clipsRun: 1, outcome: .mark),
            .init(cutMs: 66_200, clipsRun: 2, outcome: .repaired),
            .init(cutMs: 98_700, clipsRun: 0, outcome: .notEligible),
            .init(cutMs: 129_400, clipsRun: 2, outcome: .repaired),
            .init(cutMs: 161_700, clipsRun: 3, outcome: .lowercased),
        ]
        XCTAssertEqual(
            CutPhraseRepair.logLine(joins: joins, addedSeconds: 1.386),
            "Cut phrases: 5 joins, 2 repaired at [66.2, 129.4] s, 1 capitals lowercased at [161.7] s, 8 clips added 1.39 s"
        )
        XCTAssertEqual(
            CutPhraseRepair.logLine(joins: [], addedSeconds: 0),
            "Cut phrases: 0 joins, 0 repaired at [] s, 0 capitals lowercased at [] s, 0 clips added 0.00 s"
        )
    }
}
