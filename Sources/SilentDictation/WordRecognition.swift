import Foundation

struct WordCapture: Codable {
    struct Example: Codable {
        let word: String
        let feature: WordMotionFeature
        var motionStart: Double? = nil
    }

    let id: UUID
    let date: Date
    let side: Int
    let words: [Example]
    let background: [WordMotionFeature]
    var duration: Double? = nil

    static func collect(id: UUID, date: Date, window: MotionWindow, words: [TimedWord]) -> Self? {
        let motion = WordMotion(window)
        let duration = window.end - window.start
        guard (0.12...12.1).contains(duration) else { return nil }
        let timed = words.filter {
            $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end > $0.start
                && $0.end <= duration + 0.04
        }.sorted { $0.start < $1.start }
        guard !timed.isEmpty else { return nil }
        let examples = timed.compactMap { word -> Example? in
            let motionStart = max(0, word.start - 0.05)
            guard word.probability.map({ $0.isFinite && $0 >= 0.70 }) ?? true,
                  let label = normalized(word.word),
                  let feature = motion.feature(from: window.start + motionStart,
                                               to: min(window.end, window.start + word.end + 0.03))
            else { return nil }
            return Example(word: label, feature: feature, motionStart: motionStart)
        }
        let background = stride(from: 0.0, to: max(0, duration - 0.32), by: 0.28).compactMap { offset in
            guard !timed.contains(where: { $0.start - 0.08 < offset + 0.32 && $0.end + 0.08 > offset }) else { return nil as WordMotionFeature? }
            return motion.feature(from: window.start + offset, to: window.start + offset + 0.32)
        }
        guard !examples.isEmpty || !background.isEmpty else { return nil }
        return Self(id: id, date: date, side: motion.side, words: examples,
                    background: Array(background.prefix(8)), duration: duration)
    }

    static func normalized(_ token: String) -> String? {
        let word = token.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .precomposedStringWithCanonicalMapping.lowercased()
        guard !word.isEmpty, word.count <= 48, !word.contains(where: \.isWhitespace),
              word.contains(where: { $0.isLetter || $0.isNumber }) else { return nil }
        return word
    }
}

struct WordRecognizer: Codable {
    struct Template: Codable {
        let word: String
        let examples: [WordMotionFeature]
        let radius: Double
    }

    struct Vocabulary: Codable {
        let templates: [Template]
        let background: [WordMotionFeature]
        let durations: [Double]
    }

    static let version = 1
    var schema = Self.version
    let trainedOn: Set<UUID>
    let oldestCapture: Date
    let vocabularies: [Int: Vocabulary]

    var wordCount: Int { Set(vocabularies.values.flatMap { $0.templates.map(\.word) }).count }

    static func fit(_ captures: [WordCapture]) -> Self? {
        var vocabularies = [Int: Vocabulary]()
        var seenCaptures = Set<UUID>()
        let independent = captures.filter { seenCaptures.insert($0.id).inserted }
        for (side, items) in Dictionary(grouping: independent, by: \.side) {
            var examples = [String: [WordMotionFeature]]()
            for capture in items.reversed() {
                var seen = Set<String>()
                for example in capture.words where seen.insert(example.word).inserted {
                    if examples[example.word, default: []].count < 8 {
                        examples[example.word, default: []].append(example.feature)
                    }
                }
            }
            let rankedWords = examples.keys.sorted {
                let a = examples[$0]?.count ?? 0
                let b = examples[$1]?.count ?? 0
                return a == b ? $0 < $1 : a > b
            }
            var templates = [Template]()
            for word in rankedWords.prefix(256) {
                guard let features = examples[word], features.count >= 3 else { continue }
                // Each neighbor comes from an independent dictation hold.
                let distances = features.indices.map { index in
                    features.indices.lazy.filter { $0 != index }
                        .map { features[index].distance(to: features[$0]) }.min() ?? .infinity
                }.sorted()
                let typical = distances[distances.count / 2]
                guard typical <= 0.55 else { continue }
                templates.append(Template(word: word, examples: features, radius: min(0.60, max(0.35, typical * 1.35))))
            }
            guard !templates.isEmpty else { continue }
            let durations = Set(templates.flatMap { template in
                template.examples.flatMap { example in
                    [0.85, 1.0, 1.15].map { max(0.12, min(1.6, ($0 * example.duration / 0.04).rounded() * 0.04)) }
                }
            }).sorted()
            let background = Array(items.reversed().flatMap(\.background).prefix(24))
            vocabularies[side] = Vocabulary(templates: templates, background: background, durations: durations)
        }
        guard !vocabularies.isEmpty, let oldest = independent.map(\.date).min() else { return nil }
        return Self(trainedOn: seenCaptures, oldestCapture: oldest, vocabularies: vocabularies)
    }

    func recognize(_ window: MotionWindow) -> [String] {
        guard let vocabulary = vocabularies[window.stream.side] else { return [] }
        let motion = WordMotion(window)
        let step = 0.01
        let duration = motion.end - motion.start
        guard (0.12...12.1).contains(duration) else { return [] }
        let slots = Int(ceil(duration / step))
        var scores = [Double](repeating: 0, count: slots + 1)
        var origins = [Int](repeating: 0, count: slots + 1)
        var words = [String?](repeating: nil, count: slots + 1)
        for index in 0..<slots {
            if scores[index] >= scores[index + 1] {
                scores[index + 1] = scores[index]
                origins[index + 1] = index
                words[index + 1] = nil
            }
            let start = motion.start + Double(index) * step
            for duration in vocabulary.durations {
                let end = start + duration
                guard end <= motion.end + 0.001,
                      let feature = motion.feature(from: start, to: end),
                      let match = vocabulary.match(feature)
                else { continue }
                let destination = min(slots, index + max(1, Int((duration / step).rounded())))
                let score = scores[index] + duration * match.quality
                if score > scores[destination] {
                    scores[destination] = score
                    origins[destination] = index
                    words[destination] = match.word
                }
            }
        }
        var result = [String]()
        var index = slots
        while index > 0 {
            if let word = words[index] { result.append(word) }
            index = origins[index]
        }
        return Array(result.reversed())
    }
}

private extension WordRecognizer.Vocabulary {
    func match(_ feature: WordMotionFeature) -> (word: String, quality: Double)? {
        var winner: WordRecognizer.Template?
        var best = Double.infinity
        var runnerUp = Double.infinity
        for template in templates {
            let distance = template.examples.lazy
                .filter { (0.70...1.43).contains(feature.duration / $0.duration) }
                .map { feature.distance(to: $0, cutoff: 0.70) + 0.18 * abs(log(feature.duration / $0.duration)) }
                .min() ?? .infinity
            if distance < best {
                runnerUp = best
                best = distance
                winner = template
            } else {
                runnerUp = min(runnerUp, distance)
            }
        }
        guard let winner, best < winner.radius, best + 0.10 < runnerUp,
              !background.contains(where: { feature.distance(to: $0, cutoff: best + 0.06) <= best + 0.06 })
        else { return nil }
        return (winner.word, 1 - best / winner.radius)
    }
}
