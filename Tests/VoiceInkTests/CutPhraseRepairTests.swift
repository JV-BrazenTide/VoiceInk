import XCTest
@testable import VoiceInk

final class CutPhraseRepairTests: XCTestCase {
    private struct ClipError: Error {}

    private func repair(
        _ texts: [String],
        clip: (Int64, Int) async throws -> String?
    ) async throws -> (text: String, joins: [CutPhraseRepair.Join]) {
        let pieces = texts.enumerated().map {
            CutPhraseRepair.Piece(text: $1, startMs: Int64($0) * 9, endMs: Int64($0 + 1) * 9)
        }
        return try await CutPhraseRepair.repair(
            transcript: texts.filter { !$0.isEmpty }.joined(separator: " "), pieces: pieces, clip: clip)
    }

    func testOneJoin() async throws {
        let cases: [(String, String, String?, String, CutPhraseRepair.Outcome?)] = [
            ("We sent it to the.", "Vendor on Monday, I think.", "yes we sent it to the vendor on Monday, I think.", "We sent it to the vendor on Monday, I think.", .repaired),
            ("We sent it to the...", "Vendor on Monday.", "we sent it to the vendor on Monday.", "We sent it to the vendor on Monday.", .repaired),
            ("He said that.", "I was late again.", "he said that I was late again.", "He said that I was late again.", .repaired),
            ("We met with.", "Jeff on Monday.", "we met with Jeff on Monday.", "We met with Jeff on Monday.", .repaired),
            ("We use the.", "LLM for this one.", "we use the llm for this one.", "We use the LLM for this one.", .repaired),
            ("It went up 14%.", "Of the limit.", "it went up 14% of the limit.", "It went up 14% of the limit.", .repaired),
            ("It is done now.", "And we are happy.", "it is done now, and we are happy.", "It is done now. And we are happy.", .comma),
            ("It is done now.", "And we are happy.", "it is done now. And we are happy.", "It is done now. And we are happy.", .mark),
            ("It is done now.", "And we are happy.", "it is done now - and we are happy.", "It is done now. And we are happy.", .mark),
            ("Is it done now?", "And we are happy.", "is it done now and we are happy.", "Is it done now? And we are happy.", .notEligible),
            (#"He said "go now.""#, "And we left then.", "he said go now and we left then.", #"He said "go now." And we left then."#, .notEligible),
            ("He said go now.", #""And we left then.""#, "he said go now and we left then.", #"He said go now. "And we left then.""#, .notEligible),
            ("We met at 5 p.m.", "And we left then.", "we met at 5 p.m and we left then.", "We met at 5 p.m. And we left then.", .notEligible),
            ("The scripts, skills, etc.", "And we left then.", "the scripts, skills, etc and we left then.", "The scripts, skills, etc. And we left then.", .notEligible),
            ("We went no, no, no.", "No, no, no more.", "we went no, no, no, no, no, no, no more.", "We went no, no, no. No, no, no more.", .ambiguous),
            ("We sent it to the.", "Vendor on Monday.", "we sent it to a vendor on Monday.", "We sent it to the. Vendor on Monday.", .noMatch),
            ("We sent it to the.", "Vendor on Monday.", nil, "We sent it to the. Vendor on Monday.", .failed),
            ("We sent it to the.", "Vendor on Monday.", "", "We sent it to the. Vendor on Monday.", .failed),
            // The clip alone lowercases a word that needs its capital.
            ("He said that.", "I was late again.", "he said that i was late again.", "He said that I was late again.", .repaired),
            ("He said that.", "I'm late again now.", "he said that i'm late again now.", "He said that I'm late again now.", .repaired),
            ("He said that.", "I’ll be late again.", "he said that i'll be late again.", "He said that I’ll be late again.", .repaired),
            // Known limit: a name the clip lowercases.
            ("We met with.", "Jeff on Monday.", "we met with jeff on Monday.", "We met with jeff on Monday.", .repaired),
            ("We use the.", "GitHub page for it.", "we use the github page for it.", "We use the GitHub page for it.", .repaired),
            // An inner apostrophe makes another word.
            ("I think that.", "We're late for it.", "I think that were late for it.", "I think that. We're late for it.", .noMatch),
            ("I think we're.", "Late for it now.", "I think were late for it now.", "I think we're. Late for it now.", .noMatch),
            ("I think that.", "Its time is up.", "I think that it's time is up.", "I think that. Its time is up.", .noMatch),
            ("", "Vendor on Monday.", "vendor on Monday.", "Vendor on Monday.", nil),
        ]
        for (left, right, clip, expected, outcome) in cases {
            let result = try await repair([left, right]) { _, _ in clip }
            XCTAssertEqual(result.text, expected)
            XCTAssertEqual(result.joins.map(\.outcome), outcome.map { [$0] } ?? [], expected)
        }
    }

    func testOneWordPieceRepairedOnBothSides() async throws {
        let result = try await repair(["We sent the.", "Big.", "Red box to them."]) { _, _ in
            "we sent the big red box to them."
        }
        XCTAssertEqual(result.text, "We sent the big red box to them.")
    }

    func testJoinAcrossPieceWithoutTextIsLeftAlone() async throws {
        let left = CutPhraseRepair.Piece(text: "We sent it to the.", startMs: 0, endMs: 9)
        let empty = CutPhraseRepair.Piece(text: "", startMs: 9, endMs: 12)
        let right = CutPhraseRepair.Piece(text: "Vendor on Monday.", startMs: 12, endMs: 20)
        for pieces in [[left, right], [left, empty, right]] {
            let result = try await CutPhraseRepair.repair(
                transcript: "We sent it to the. Vendor on Monday.", pieces: pieces
            ) { _, _ in "we sent it to the vendor on Monday." }
            XCTAssertEqual(result.text, "We sent it to the. Vendor on Monday.")
            XCTAssertEqual(result.joins.map(\.clipsRun), [0])
        }
    }

    func testBothClipsMustAgree() async throws {
        let repaired = "We sent it to the vendor on Monday."
        let kept = "We sent it to the. Vendor on Monday."
        let bare = "we sent it to the vendor on Monday."
        let marked = "we sent it to the. Vendor on Monday."
        let cases: [(String?, String?, String, [Int])] = [
            (bare, bare, repaired, [8, 15]),
            (bare, marked, kept, [8, 15]),
            (marked, bare, kept, [8]),
            (nil, bare, kept, [8]),
            (bare, nil, kept, [8, 15]),
            (bare, "", kept, [8, 15]),
        ]
        for (short, long, expected, expectedClips) in cases {
            var clips: [Int] = []
            let result = try await repair(["We sent it to the.", "Vendor on Monday."]) { _, seconds in
                clips.append(seconds)
                return seconds == 8 ? short : long
            }
            XCTAssertEqual(result.text, expected)
            XCTAssertEqual(clips, expectedClips)
        }
    }

    func testThrownClipErrorLeavesOnlyThatJoinAlone() async throws {
        let result = try await repair(["We sent it to the.", "Vendor on the.", "Next Monday."]) { cutMs, _ in
            if cutMs == 9 { throw ClipError() }
            return "vendor on the next Monday."
        }
        XCTAssertEqual(result.text, "We sent it to the. Vendor on the next Monday.")
        XCTAssertEqual(result.joins.map(\.outcome), [.failed, .repaired])
    }

    func testCancellationIsPassedOn() async {
        do {
            _ = try await repair(["We sent it to the.", "Vendor on Monday."]) { _, _ in throw CancellationError() }
            XCTFail("Expected a cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testCancelledTaskStopsAtTheCurrentClip() async {
        for engineThrows in [true, false] {
            var clips = 0
            let task = Task {
                try await repair(["We sent it to the.", "Vendor on Monday."]) { _, _ in
                    clips += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                    if engineThrows { throw ClipError() }
                    return "we sent it to the vendor on Monday."
                }
            }
            let result = await task.result
            XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertEqual(clips, 1)
        }
    }

    func testMismatchedPiecesReturnTheTranscript() async throws {
        let result = try await CutPhraseRepair.repair(
            transcript: " We sent it to the. Vendor on Tuesday. ",
            pieces: [
                .init(text: "We sent it to the.", startMs: 0, endMs: 9),
                .init(text: "Vendor on Monday.", startMs: 9, endMs: 20),
            ]
        ) { _, _ in "we sent it to the vendor on Monday." }
        XCTAssertEqual(result.text, "We sent it to the. Vendor on Tuesday.")
        XCTAssertTrue(result.joins.isEmpty)
    }
}
