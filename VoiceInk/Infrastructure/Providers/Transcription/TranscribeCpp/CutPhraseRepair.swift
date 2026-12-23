import Foundation
import os

/// Removes the false period and capital left where the model cut a long recording inside a phrase.
/// Where the cut left no period, only the false capital goes.
/// A frozen port of a rule tuned and tested offline: any doubt keeps the model's own text.
/// Compares Unicode scalars, as the original does, so it never decides on grapheme clusters.
enum CutPhraseRepair {
    struct Piece {
        let text: String
        let startMs: Int64
        let endMs: Int64
    }

    enum Outcome: String {
        case repaired
        case lowercased
        case pieceBetween = "empty piece between"
        case notEligible = "not eligible"
        case failed
        case noWords = "no words"
        case noMatch = "no match"
        case ambiguous
        case comma
        case mark
        case capital = "capital in clip"
        case spelling = "spelled differently"
    }

    struct Join {
        let cutMs: Int64
        let clipsRun: Int
        let outcome: Outcome
    }

    private typealias Scalars = [Unicode.Scalar]

    private static let contextWordCount = 3
    /// One word, because the model often hears the words before a bare cut differently in a clip.
    private static let wordCountBeforeBareCut = 1
    private static let clipSecondsEachSide = [8, 15]
    private static let finalMarks = ["...", "…", "."].map { Array($0.unicodeScalars) }
    private static let abbreviations: Set = ["etc", "inc", "mr", "mrs", "ms", "dr", "jr", "sr", "st", "vs"]
    private static let firstPerson = Set(["i", "i'm", "i'll", "i've", "i'd"].map { Array($0.unicodeScalars) })

    /// `clip` transcribes the given number of seconds on each side of a cut, given in milliseconds.
    static func repair(
        transcript: String,
        pieces: [Piece],
        clip: (_ cutMs: Int64, _ secondsEachSide: Int) async throws -> String?
    ) async throws -> (text: String, joins: [Join]) {
        let transcript = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let pieces = pieces
            .map {
                Piece(
                    text: $0.text.trimmingCharacters(in: .whitespacesAndNewlines),
                    startMs: $0.startMs,
                    endMs: $0.endMs
                )
            }
            .filter { !$0.text.isEmpty }
        guard pieces.map(\.text).joined(separator: " ").utf8.elementsEqual(transcript.utf8) else {
            return (transcript, [])
        }

        // Every join is judged on the model's own pieces, so one repair can't change a later decision.
        let original = pieces.map { Array($0.text.unicodeScalars) }
        var repaired = original
        var joins: [Join] = []

        for index in pieces.indices.dropLast() {
            let cutMs = pieces[index].endMs
            let right = original[index + 1]
            guard cutMs == pieces[index + 1].startMs else {
                joins.append(Join(cutMs: cutMs, clipsRun: 0, outcome: .pieceBetween))
                continue
            }
            let left: Scalars
            let goal: Outcome
            if right[0].isAlphanumeric, let unmarked = withoutFinalMark(original[index]) {
                (left, goal) = (unmarked, .repaired)
            } else if mayHaveFalseCapital(original[index], right) {
                (left, goal) = (original[index], .lowercased)
            } else {
                joins.append(Join(cutMs: cutMs, clipsRun: 0, outcome: .notEligible))
                continue
            }

            var clipsRun = 0
            var outcome = goal
            var clipRightWords: [Scalars] = []
            for seconds in clipSecondsEachSide where outcome == goal {
                try Task.checkCancellation()
                clipsRun += 1
                var clipText: String?
                do {
                    clipText = try await clip(cutMs, seconds)
                } catch {
                    // The engine reports a cancelled run with its own error.
                    if error is CancellationError || Task.isCancelled { throw CancellationError() }
                }
                let reading = read(clipText, left: left, right: right, goal: goal)
                outcome = reading.outcome
                clipRightWords.append(reading.rightWord)
            }

            if outcome == goal {
                // The previous join may have lowercased this piece's first letter.
                repaired[index] = Array(repaired[index].prefix(1) + left.dropFirst())
                repaired[index + 1] = lowercasedStart(of: right, clipRightWords: clipRightWords)
            }
            joins.append(Join(cutMs: cutMs, clipsRun: clipsRun, outcome: outcome))
        }
        return (repaired.map(string).joined(separator: " "), joins)
    }

    /// Repairs a 16 kHz recording with clips cut from its samples, and logs one line without transcript text.
    static func repair(
        transcript: String,
        pieces: [Piece],
        samples: [Float],
        logger: Logger,
        transcribeClip: ([Float]) async throws -> String
    ) async throws -> String {
        let startedAt = ContinuousClock.now
        let (text, joins) = try await repair(transcript: transcript, pieces: pieces) { cutMs, secondsEachSide in
            let cut = Int(cutMs) * 16
            let reach = secondsEachSide * 16_000
            let clip = Array(samples[max(0, cut - reach)..<min(samples.count, cut + reach)])
            return try await transcribeClip(clip).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let line = logLine(joins: joins, addedSeconds: startedAt.duration(to: .now) / .seconds(1))
        logger.notice("\(line, privacy: .public)")
        return text
    }

    static func logLine(joins: [Join], addedSeconds: Double) -> String {
        let times = { (outcome: Outcome) in
            joins.filter { $0.outcome == outcome }.map { String(format: "%.1f", Double($0.cutMs) / 1_000) }
        }
        let repairedTimes = times(.repaired)
        let lowercasedTimes = times(.lowercased)
        let clipCount = joins.reduce(0) { $0 + $1.clipsRun }
        return "Cut phrases: \(joins.count) joins, \(repairedTimes.count) repaired at [\(repairedTimes.joined(separator: ", "))] s, \(lowercasedTimes.count) capitals lowercased at [\(lowercasedTimes.joined(separator: ", "))] s, \(clipCount) clips added \(String(format: "%.2f", addedSeconds)) s"
    }

    /// The goal when the clip supports it, or why it doesn't: `.repaired` needs the join's words with only
    /// a space between them, `.lowercased` allows a comma too but needs the right word in lowercase.
    private static func read(
        _ clip: String?, left: Scalars, right: Scalars, goal: Outcome
    ) -> (outcome: Outcome, rightWord: Scalars) {
        guard let clip, !clip.isEmpty else { return (.failed, []) }
        let before = words(left).suffix(goal == .lowercased ? wordCountBeforeBareCut : contextWordCount).map(key)
        let after = words(right).prefix(contextWordCount).map(key)
        guard !before.isEmpty, !after.isEmpty else { return (.noWords, []) }

        let context = before + after
        let clipWords = words(Array(clip.unicodeScalars))
        let clipKeys = clipWords.map(key)
        let matches = clipKeys.indices.filter { clipKeys[$0...].starts(with: context) }
        guard let match = matches.first else { return (.noMatch, []) }
        guard matches.count == 1 else { return (.ambiguous, []) }

        let rightWord = clipWords[match + before.count]
        let clipTail = parts(clipWords[match + before.count - 1]).tail
        let clipHead = parts(rightWord).head
        if goal == .lowercased {
            guard clipTail.isEmpty || clipTail == [","], clipHead.isEmpty else { return (.mark, rightWord) }
            let clipCore = parts(rightWord).core
            if clipCore == lowercasingFirst(parts(words(right)[0]).core) { return (.lowercased, rightWord) }
            return (clipCore[0].properties.isUppercase ? .capital : .spelling, rightWord)
        }
        let tail = parts(tokens(left).last ?? []).tail
        guard clipHead == parts(words(right)[0]).head else { return (.mark, rightWord) }
        if clipTail == tail { return (.repaired, rightWord) }
        return (clipTail == tail + [","] ? .comma : .mark, rightWord)
    }

    /// A cut with no mark or a comma before it, and a capital after it that isn't "I" or its contractions.
    private static func mayHaveFalseCapital(_ left: Scalars, _ right: Scalars) -> Bool {
        guard let last = left.last, last.isAlphanumeric || last == "," else { return false }
        return right[0].properties.generalCategory == .uppercaseLetter && !firstPerson.contains(key(words(right)[0]))
    }

    /// The text without its final period or ellipsis, or nil when the join is not eligible.
    private static func withoutFinalMark(_ text: Scalars) -> Scalars? {
        guard let mark = finalMarks.first(where: { text.suffix($0.count).elementsEqual($0) }) else { return nil }
        let rest = Array(text.dropLast(mark.count))
        guard let last = rest.last, last.isAlphanumeric || last == "%" else { return nil }
        if mark == ["."], let word = tokens(rest).last, ownsPeriod(parts(word).core) { return nil }
        return rest
    }

    /// "p.m" and "etc" take the period after them into their spelling.
    private static func ownsPeriod(_ core: Scalars) -> Bool {
        if abbreviations.contains(string(core).lowercased()) { return true }
        return core.count >= 3 && core.count % 2 == 1
            && core.enumerated().allSatisfy { index, scalar in
                index % 2 == 1 ? scalar == "." : scalar.isAlphanumeric && scalar.properties.numericType != .decimal
            }
    }

    /// Lowercases the first letter when every clip does, except in "I" and its contractions.
    private static func lowercasedStart(of text: Scalars, clipRightWords: [Scalars]) -> Scalars {
        let word = words(text)[0]
        let core = parts(word).core
        guard text[0].properties.isUppercase, !firstPerson.contains(key(word)),
            clipRightWords.allSatisfy({
                let clipCore = parts($0).core
                return clipCore.first?.properties.isLowercase == true && clipCore.dropFirst() == core.dropFirst()
            })
        else { return text }
        return lowercasingFirst(text)
    }

    private static func lowercasingFirst(_ text: Scalars) -> Scalars {
        Array(text[0].properties.lowercaseMapping.unicodeScalars) + text.dropFirst()
    }

    private static func tokens(_ text: Scalars) -> [Scalars] {
        text.split { $0.properties.isWhitespace }.map(Array.init)
    }

    /// Tokens, with a free-standing mark joined to the word before it.
    private static func words(_ text: Scalars) -> [Scalars] {
        tokens(text).reduce(into: []) { words, token in
            if string(token).precomposedStringWithCompatibilityMapping.unicodeScalars.contains(where: \.isAlphanumeric) {
                words.append(token)
            } else if !words.isEmpty {
                words[words.count - 1] += token
            }
        }
    }

    private static func parts(_ word: Scalars) -> (head: Scalars, core: Scalars, tail: Scalars) {
        guard let first = word.firstIndex(where: \.isAlphanumeric),
            let last = word.lastIndex(where: \.isAlphanumeric)
        else { return (word, [], []) }
        return (Array(word[..<first]), Array(word[first...last]), Array(word[(last + 1)...]))
    }

    /// Inner marks count: "we're" is not "were".
    private static func key(_ word: Scalars) -> Scalars {
        string(parts(word).core).lowercased().unicodeScalars.map { $0 == "’" ? "'" : $0 }
    }

    private static func string(_ scalars: Scalars) -> String {
        String(String.UnicodeScalarView(scalars))
    }
}

private extension Unicode.Scalar {
    /// Python's `isalnum`, which the original rule uses.
    var isAlphanumeric: Bool {
        switch properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: true
        default: properties.numericType != nil
        }
    }
}
