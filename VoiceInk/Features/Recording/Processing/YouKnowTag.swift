import Foundation

/// Ends a closing ", you know." with a question mark.
enum YouKnowTag {
    private static let tag = try! NSRegularExpression(
        pattern: #"(?<!\byou know)(,\s+you know)\.(?=["”’')\]]*(?:\s|$))"#, options: .caseInsensitive)

    static func convert(_ text: String) -> String {
        tag.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1?")
    }
}
