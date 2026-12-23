import Foundation
import os

/// Sends Nano's long recordings to cohere-metal one piece at a time, because its transcript doesn't say where it cut.
enum CohereMetalPieces {
    /// Nano's `max_clip_s`, `overlap_s` and `min_energy_window` from its pinned index.json, in 16 kHz samples.
    static let maximumCount = 35 * 16_000
    private static let searchCount = 5 * 16_000
    private static let windowCount = 1_600

    /// The text cohere-metal gives for the whole recording, with the phrases broken at its cuts repaired.
    static func transcribe(
        _ samples: [Float],
        language: String,
        logger: Logger,
        run: ([Float]) async throws -> String
    ) async throws -> String {
        var pieces: [CutPhraseRepair.Piece] = []
        for range in split(samples) {
            try Task.checkCancellation()
            do {
                let text = try await run(Array(samples[range]))
                pieces.append(.init(text: text, startMs: Int64(range.lowerBound / 16), endMs: Int64(range.upperBound / 16)))
            } catch {
                // A cancelled recording must not count as an engine failure.
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        }
        // cohere-metal joins these two without a space; the repair then finds no match and leaves the text alone.
        let separator = language == "zh" || language == "ja" ? "" : " "
        return try await CutPhraseRepair.repair(
            transcript: pieces.map(\.text).filter { !$0.isEmpty }.joined(separator: separator),
            pieces: pieces,
            samples: samples,
            logger: logger,
            transcribeClip: run
        )
    }

    /// A copy of cohere-metal's internal `Engine.split`, which must cut at the same samples: check it when the package
    /// updates. Like the original, it never tries the last window before the 35-second limit.
    static func split(_ samples: [Float]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start = 0
        while samples.count - start > maximumCount {
            let searchEnd = start + maximumCount
            var cut = searchEnd - searchCount
            var lowestEnergy = Float.infinity
            for window in stride(from: cut, to: searchEnd - windowCount, by: windowCount) {
                var energy: Float = 0
                for sample in samples[window..<(window + windowCount)] { energy += sample * sample }
                energy = (energy / Float(windowCount)).squareRoot()
                if energy < lowestEnergy {
                    lowestEnergy = energy
                    cut = window
                }
            }
            ranges.append(start..<cut)
            start = cut
        }
        ranges.append(start..<samples.count)
        return ranges
    }
}
