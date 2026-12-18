import Foundation

/// Writes numbers read one digit at a time, and H or S codes, as digits.
enum SpokenDigits {
    private static let ones = [
        "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
    ]
    private static let teens = [
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16,
        "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]
    private static let tens = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]
    private static let digits = ones.merging(["zero": 0, "oh": 0]) { $1 }
    private static let values = digits.merging(teens) { $1 }.merging(tens) { $1 }

    private static let one = ones.keys.joined(separator: "|")
    private static let digit = digits.keys.joined(separator: "|")
    private static let teen = teens.keys.joined(separator: "|")
    private static let ten = tens.keys.joined(separator: "|")
    private static let big = "\(teen)|\(ten)|hundred|thousand|million|billion|point"
    private static let pair = "(?:(?:\(ten))(?:[ -](?:\(one)))?|\(teen)|oh[ -](?:\(one)))"
    private static let end = #"(?![\w-]|[ -](?i:\#(digit)|\#(big))\b)"#

    private static let code = try! NSRegularExpression(
        pattern: #"(?<![\w'’-])([HS])[ .-]+((?i:\#(pair)[ -]\#(pair)|(?:\#(digit))(?:[ -](?:\#(digit))){3}))\#(end)"#)
    private static let run = try! NSRegularExpression(
        pattern: #"(?<![\w-])(?<!point )(?:\#(one)|zero)(?:[ -](?:\#(digit))){2,}\#(end)"#, options: .caseInsensitive)
    private static let beforeRun = try! NSRegularExpression(
        pattern: #"\b(?:\#(big)|and)[ -]$"#, options: .caseInsensitive)

    static func convert(_ text: String) -> String {
        let coded = replace(code, in: text) { match, text in
            text.substring(with: match.range(at: 1)) + value(text.substring(with: match.range(at: 2)))
        }
        return replace(run, in: coded) { match, text in
            let before = NSRange(location: 0, length: match.range.location)
            guard beforeRun.firstMatch(in: text as String, range: before) == nil else { return nil }
            let number = value(text.substring(with: match.range))
            let steps = Set(zip(number.utf8, number.utf8.dropFirst()).map { Int($1) - Int($0) })
            // Counting up or down by one stays as words.
            return steps == [1] || steps == [-1] ? nil : number
        }
    }

    private static func replace(
        _ regex: NSRegularExpression, in text: String, with replacement: (NSTextCheckingResult, NSString) -> String?
    ) -> String {
        let source = text as NSString
        let result = NSMutableString(string: text)
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)).reversed() {
            if let new = replacement(match, source) { result.replaceCharacters(in: match.range, with: new) }
        }
        return result as String
    }

    private static func value(_ spoken: String) -> String {
        let words = spoken.lowercased().components(separatedBy: CharacterSet(charactersIn: " -"))
        var result = ""
        var index = 0
        while index < words.count {
            if let ten = tens[words[index]], index + 1 < words.count, let one = ones[words[index + 1]] {
                result += String(ten + one)
                index += 1
            } else {
                result += values[words[index]].map(String.init) ?? words[index]
            }
            index += 1
        }
        return result
    }
}
