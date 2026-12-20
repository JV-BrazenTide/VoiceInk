import XCTest
@testable import VoiceInk

final class YouKnowTagTests: XCTestCase {
    func testClosingTagEndsWithQuestionMark() {
        for (spoken, expected) in [
            ("It was good, you know.", "It was good, you know?"),
            ("It was good, you know. So yeah.", "It was good, you know? So yeah."),
            (#"He said, "it was fun, you know." Then we left."#, #"He said, "it was fun, you know?" Then we left."#),
            ("Right, You know.", "Right, You know?"),
            ("It was good, you know. It was fun, you know.", "It was good, you know? It was fun, you know?"),
            ("It was good, you know.\nSo yeah.", "It was good, you know?\nSo yeah."),
        ] {
            XCTAssertEqual(YouKnowTag.convert(spoken), expected)
        }
    }

    func testOtherTextStaysUnchanged() {
        for text in [
            "If you know, you know.",
            "When you know, you know.",
            "I'll let you know.",
            "as you know.",
            "more than you know.",
            "It was good, you know?",
            "wait, you know... okay",
            "It was, you know, good.",
            "fun, you knowing.",
            "",
        ] {
            XCTAssertEqual(YouKnowTag.convert(text), text)
        }
    }

    func testTranscriptionOutputFilterConvertsTag() {
        XCTAssertEqual(TranscriptionOutputFilter.filter("It was good, you know."), "It was good, you know?")
        XCTAssertEqual(TranscriptionOutputFilter.filter("I'll let you know."), "I'll let you know.")
    }
}
