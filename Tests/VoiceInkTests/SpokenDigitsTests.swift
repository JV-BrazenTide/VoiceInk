import XCTest
@testable import VoiceInk

final class SpokenDigitsTests: XCTestCase {
    func testDigitsReadAloudBecomeDigits() {
        for (spoken, expected) in [
            ("I can say one zero zero three zero and", "I can say 10030 and"),
            ("ERF ending in nine nine nine zero.", "ERF ending in 9990."),
            ("number, six zero one one nine two six, is", "number, 6011926, is"),
            ("H twenty two oh eight and H thirty-one oh three needs", "H2208 and H3103 needs"),
            ("with H twenty two thirteen, not H forty oh five.", "with H2213, not H4005."),
            ("S ten oh one and S two zero zero five", "S1001 and S2005"),
            ("H thirty forty three is done", "H3043 is done"),
            ("a check case two oh five run three", "a check case 205 run three"),
        ] {
            XCTAssertEqual(SpokenDigits.convert(spoken), expected)
        }
    }

    func testOtherNumberWordsStayUnchanged() {
        for text in [
            "this one little issue",
            "one of those two",
            "five or ten bucks",
            "one, two, three",
            "One two three testing",
            "three two one go",
            "That's twenty two thirteen",
            "So five ninety words",
            "one five-hour window",
            "one point eighty-five terabytes",
            "the point sixty two string",
            "seventeen hundred calories",
            "thirty forty three",
            "print one two",
            "H2208 and S1001",
            "Oh, one more thing",
            "two three four hundred",
        ] {
            XCTAssertEqual(SpokenDigits.convert(text), text)
        }
    }

    func testTranscriptionOutputFilterConvertsDigits() {
        XCTAssertEqual(TranscriptionOutputFilter.filter("ERF ending in nine nine nine zero."), "ERF ending in 9990.")
    }
}
