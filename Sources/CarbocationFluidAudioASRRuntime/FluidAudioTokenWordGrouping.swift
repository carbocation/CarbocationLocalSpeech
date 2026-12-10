import CarbocationLocalSpeech
import Foundation

internal struct FluidAudioDecodedToken: Hashable, Sendable {
    var text: String
    var startTime: TimeInterval
    var endTime: TimeInterval
    var confidence: Double?

    init(
        text: String,
        startTime: TimeInterval,
        endTime: TimeInterval,
        confidence: Double? = nil
    ) {
        self.text = text
        self.startTime = startTime
        self.endTime = endTime
        self.confidence = confidence
    }
}

internal enum FluidAudioTokenWordGrouping {
    private static let sentencePieceWordPrefix: Character = "\u{2581}" // "▁"
    private static let sentenceEndCharacters: Set<Character> = [".", "?", "!", "。", "？", "！"]

    static func transcriptWords(
        from tokens: [FluidAudioDecodedToken],
        clampingTo maximumEndTime: TimeInterval? = nil
    ) -> [TranscriptWord] {
        var grouped: [TranscriptWord] = []
        var currentText = ""
        var currentStartTime: TimeInterval?
        var currentEndTime: TimeInterval?
        var currentConfidenceTotal = 0.0
        var currentConfidenceCount = 0

        func clampTime(_ value: TimeInterval) -> TimeInterval {
            let finite = value.isFinite ? max(0, value) : 0
            if let maximumEndTime, maximumEndTime.isFinite, maximumEndTime >= 0 {
                return min(finite, maximumEndTime)
            }
            return finite
        }

        func flushCurrent() {
            let text = collapsedWhitespace(currentText)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            defer {
                currentText = ""
                currentStartTime = nil
                currentEndTime = nil
                currentConfidenceTotal = 0
                currentConfidenceCount = 0
            }
            guard !text.isEmpty,
                  let startTime = currentStartTime,
                  let endTime = currentEndTime else {
                return
            }

            let confidence: Double? = currentConfidenceCount > 0
                ? currentConfidenceTotal / Double(currentConfidenceCount)
                : nil
            grouped.append(TranscriptWord(
                text: text,
                startTime: startTime,
                endTime: max(startTime, endTime),
                confidence: confidence
            ))
        }

        for token in tokens {
            let normalizedRaw = token.text.replacingOccurrences(of: String(sentencePieceWordPrefix), with: " ")
            let visibleText = normalizedRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !visibleText.isEmpty else {
                // Standalone SentencePiece word-boundary tokens ("▁" / " ") precede
                // currency and numeric pieces ("$", "800") in Parakeet/Nemotron; flush
                // the current word so the next piece starts a separate word instead of
                // gluing ("almost800", "almost$800").
                if !normalizedRaw.isEmpty, !currentText.isEmpty {
                    flushCurrent()
                }
                continue
            }

            let tokenStart = clampTime(token.startTime)
            let tokenEnd = max(tokenStart, clampTime(token.endTime))

            if startsWithWhitespace(normalizedRaw), !currentText.isEmpty {
                flushCurrent()
            }

            if currentText.isEmpty {
                currentStartTime = tokenStart
            }
            currentText += visibleText
            currentEndTime = max(currentEndTime ?? tokenEnd, tokenEnd)
            if let confidence = token.confidence, confidence.isFinite {
                currentConfidenceTotal += confidence
                currentConfidenceCount += 1
            }

            if endsWithWhitespace(normalizedRaw), !currentText.isEmpty {
                flushCurrent()
            }
        }

        flushCurrent()
        return grouped
    }

    static func segments(
        from words: [TranscriptWord],
        fallbackText: String,
        duration: TimeInterval,
        fallbackConfidence: Double?,
        includeWords: Bool,
        pauseThreshold: TimeInterval = 1.25,
        maximumWordsPerSegment: Int = 40
    ) -> [TranscriptSegment] {
        let safeDuration = duration.isFinite ? max(0, duration) : 0
        guard !words.isEmpty else {
            let trimmed = fallbackText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return [] }
            return [
                TranscriptSegment(
                    text: trimmed,
                    startTime: 0,
                    endTime: safeDuration,
                    words: [],
                    confidence: fallbackConfidence
                )
            ]
        }

        var result: [TranscriptSegment] = []
        var bucket: [TranscriptWord] = []
        bucket.reserveCapacity(min(words.count, maximumWordsPerSegment))

        func flushBucket() {
            guard let first = bucket.first, let last = bucket.last else { return }
            let text = bucket.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            defer { bucket.removeAll(keepingCapacity: true) }
            guard !text.isEmpty else { return }

            let confidences = bucket.compactMap(\.confidence).filter(\.isFinite)
            let averageConfidence: Double? = confidences.isEmpty
                ? fallbackConfidence
                : confidences.reduce(0, +) / Double(confidences.count)

            result.append(TranscriptSegment(
                text: text,
                startTime: first.startTime,
                endTime: max(first.startTime, last.endTime),
                words: includeWords ? bucket : [],
                confidence: averageConfidence
            ))
        }

        for word in words {
            if let previous = bucket.last {
                let gap = word.startTime - previous.endTime
                if gap >= pauseThreshold || bucket.count >= maximumWordsPerSegment {
                    flushBucket()
                }
            }

            bucket.append(word)

            if endsSentence(word.text) {
                flushBucket()
            }
        }

        flushBucket()
        return result
    }

    static func chunkAudioForWindowedModel(
        samples: [Float],
        sampleRate: Double,
        maximumWindowSeconds: TimeInterval = 25.0,
        searchBackSeconds: TimeInterval = 4.0
    ) -> [(samples: [Float], startTime: TimeInterval, endTime: TimeInterval)] {
        guard !samples.isEmpty, sampleRate > 0 else { return [] }
        let maxSamples = max(1, Int((maximumWindowSeconds * sampleRate).rounded()))
        if samples.count <= maxSamples {
            let endTime = Double(samples.count) / sampleRate
            return [(samples, 0, endTime)]
        }

        let searchBackSamples = min(maxSamples / 2, max(1, Int((searchBackSeconds * sampleRate).rounded())))
        let analysisFrameSamples = max(1, Int((0.10 * sampleRate).rounded()))

        var chunks: [(samples: [Float], startTime: TimeInterval, endTime: TimeInterval)] = []
        var startIndex = 0

        while startIndex < samples.count {
            let remaining = samples.count - startIndex
            if remaining <= maxSamples {
                let endIndex = samples.count
                chunks.append((
                    Array(samples[startIndex..<endIndex]),
                    Double(startIndex) / sampleRate,
                    Double(endIndex) / sampleRate
                ))
                break
            }

            let hardEnd = startIndex + maxSamples
            let searchStart = max(startIndex + analysisFrameSamples, hardEnd - searchBackSamples)
            var bestCut = hardEnd
            var lowestEnergy = Float.greatestFiniteMagnitude

            var cursor = searchStart
            while cursor + analysisFrameSamples <= hardEnd {
                var sumSquares: Float = 0
                for idx in cursor..<(cursor + analysisFrameSamples) {
                    let s = samples[idx]
                    sumSquares += s * s
                }
                let meanEnergy = sumSquares / Float(analysisFrameSamples)
                if meanEnergy < lowestEnergy {
                    lowestEnergy = meanEnergy
                    bestCut = cursor + (analysisFrameSamples / 2)
                }
                cursor += analysisFrameSamples
            }

            let endIndex = max(startIndex + 1, min(bestCut, samples.count))
            chunks.append((
                Array(samples[startIndex..<endIndex]),
                Double(startIndex) / sampleRate,
                Double(endIndex) / sampleRate
            ))
            startIndex = endIndex
        }

        return chunks
    }

    private static func endsSentence(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"')]}»”’"))
        guard let last = trimmed.last else { return false }
        return sentenceEndCharacters.contains(last)
    }

    private static func startsWithWhitespace(_ text: String) -> Bool {
        guard let first = text.unicodeScalars.first else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(first)
    }

    private static func endsWithWhitespace(_ text: String) -> Bool {
        guard let last = text.unicodeScalars.last else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(last)
    }

    private static func collapsedWhitespace(_ text: String) -> String {
        var result = ""
        var lastWasWhitespace = false

        for scalar in text.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !lastWasWhitespace {
                    result.append(" ")
                    lastWasWhitespace = true
                }
            } else {
                result.unicodeScalars.append(scalar)
                lastWasWhitespace = false
            }
        }

        return result
    }
}
