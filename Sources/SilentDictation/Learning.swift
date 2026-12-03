import Foundation

/// Optional developer-owned silent validation. Its motion is used exclusively to score candidates.
struct FrozenWordEvaluation: Codable {
    struct Take: Codable {
        let words: [String]
        let motion: MotionWindow
    }

    let schema: Int
    let takes: [Take]

    func admits(_ candidate: WordRecognizer, over current: WordRecognizer?) -> Bool {
        func score(_ recognizer: WordRecognizer?) -> (errors: Int, falseWords: Int) {
            takes.reduce(into: (0, 0)) { total, take in
                let expected = take.words.compactMap(WordCapture.normalized)
                let actual = recognizer?.recognize(take.motion) ?? []
                if expected.isEmpty {
                    total.1 += actual.count
                } else {
                    total.0 += Self.editDistance(expected, actual)
                }
            }
        }
        let next = score(candidate)
        let prior = score(current)
        return next.falseWords <= prior.falseWords
            && (current == nil ? next.errors < prior.errors : next.errors <= prior.errors)
    }

    private static func editDistance(_ expected: [String], _ actual: [String]) -> Int {
        var previous = Array(0...actual.count)
        for (row, word) in expected.enumerated() {
            var current = [row + 1]
            for (column, prediction) in actual.enumerated() {
                current.append(min(previous[column + 1] + 1, current[column] + 1,
                                   previous[column] + (word == prediction ? 0 : 1)))
            }
            previous = current
        }
        return previous[actual.count]
    }
}

struct LearningStore {
    let folder: URL
    static let maxCaptures = 600
    static let lifetime: TimeInterval = 90 * 24 * 60 * 60
    private let files = FileManager.default

    private var captures: URL { folder.appendingPathComponent("word-captures", isDirectory: true) }
    private var model: URL { folder.appendingPathComponent("word-model.json") }

    func loadCaptures(now: Date = Date()) throws -> [WordCapture] {
        guard files.fileExists(atPath: captures.path) else { return [] }
        let paths = try files.contentsOfDirectory(at: captures, includingPropertiesForKeys: nil)
        let entries = try paths.compactMap { path -> WordCapture? in
            guard UUID(uuidString: path.deletingPathExtension().lastPathComponent) != nil else { return nil }
            let capture = try JSONDecoder().decode(WordCapture.self, from: Data(contentsOf: path))
            return capture.id.uuidString == path.deletingPathExtension().lastPathComponent ? capture : nil
        }.sorted { $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date < $1.date }
        return try prune(entries, now: now)
    }

    func prune(_ entries: [WordCapture], now: Date = Date()) throws -> [WordCapture] {
        let retained = Array(entries.filter { now.timeIntervalSince($0.date) <= Self.lifetime }.suffix(Self.maxCaptures))
        let ids = Set(retained.map(\.id))
        for entry in entries where !ids.contains(entry.id) {
            let file = path(for: entry.id)
            if files.fileExists(atPath: file.path) { try files.removeItem(at: file) }
        }
        return retained
    }

    func save(_ capture: WordCapture) throws -> Bool {
        let path = path(for: capture.id)
        guard !files.fileExists(atPath: path.path) else { return false }
        try prepare(captures)
        try write(capture, to: path)
        return true
    }

    func loadModel(retained: Set<UUID>) throws -> WordRecognizer? {
        guard files.fileExists(atPath: model.path) else { return nil }
        let saved = try JSONDecoder().decode(WordRecognizer.self, from: Data(contentsOf: model))
        guard saved.schema == WordRecognizer.version, !saved.trainedOn.isDisjoint(with: retained),
              Date().timeIntervalSince(saved.oldestCapture) <= Self.lifetime else {
            try files.removeItem(at: model)
            return nil
        }
        return saved
    }

    func removeModel() throws {
        if files.fileExists(atPath: model.path) { try files.removeItem(at: model) }
    }

    func saveModel(_ recognizer: WordRecognizer) throws {
        try prepare(folder)
        try write(recognizer, to: model)
    }

    func evaluation() throws -> FrozenWordEvaluation? {
        let path = folder.appendingPathComponent("frozen-word-evaluation.json")
        guard files.fileExists(atPath: path.path) else { return nil }
        let evaluation = try JSONDecoder().decode(FrozenWordEvaluation.self, from: Data(contentsOf: path))
        guard evaluation.schema == 1, evaluation.takes.contains(where: { !$0.words.isEmpty }),
              evaluation.takes.contains(where: { $0.words.isEmpty }) else {
            throw PrototypeError.message("Silent word evaluation needs labeled speech and background takes.")
        }
        return evaluation
    }

    func delete() throws {
        if files.fileExists(atPath: folder.path) { try files.removeItem(at: folder) }
    }

    private func path(for id: UUID) -> URL { captures.appendingPathComponent(id.uuidString + ".json") }

    private func prepare(_ directory: URL) throws {
        try files.createDirectory(at: folder, withIntermediateDirectories: true,
                                  attributes: [.posixPermissions: 0o700])
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        if directory != folder {
            try files.createDirectory(at: directory, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
    }

    private func write<T: Encodable>(_ value: T, to path: URL) throws {
        try JSONEncoder().encode(value).write(to: path, options: .atomic)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }
}

@MainActor
final class PersonalLearning: ObservableObject {
    @Published private(set) var enabled: Bool
    @Published private(set) var model: WordRecognizer?
    @Published private(set) var count = 0
    @Published private(set) var status = ""
    private var consent = UUID()
    private var revision = UUID()
    private var captures = [WordCapture]()
    private var pendingFit: Task<Void, Never>?
    private var fitting = false
    private let store: LearningStore
    private let defaults: UserDefaults

    init(workspace: DatasetStore, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        store = LearningStore(folder: workspace.folder.appendingPathComponent("Learning"))
        enabled = defaults.bool(forKey: "learnFromDictation")
        do {
            captures = try store.loadCaptures()
            count = captures.reduce(0) { $0 + $1.words.count }
            let retained = Set(captures.map(\.id))
            model = try store.loadModel(retained: retained)
            if enabled, model?.trainedOn != retained, !captures.isEmpty { scheduleFit() }
        } catch {
            status = "Could not load personal learning data."
        }
    }

    func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        consent = UUID()
        enabled = value
        defaults.set(value, forKey: "learnFromDictation")
        pendingFit?.cancel()
        if value, !captures.isEmpty { scheduleFit() }
    }

    var ticket: UUID? { enabled ? consent : nil }
    func permits(_ ticket: UUID?) -> Bool { enabled && ticket == consent }

    func record(_ capture: WordCapture, ticket: UUID?) {
        guard permits(ticket) else { return }
        do {
            guard try store.save(capture) else { return }
            captures.append(capture)
            captures.sort { $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date < $1.date }
            captures = try store.prune(captures)
            count = captures.reduce(0) { $0 + $1.words.count }
            if let model, Date().timeIntervalSince(model.oldestCapture) > LearningStore.lifetime {
                self.model = nil
                try store.removeModel()
            }
            revision = UUID()
            status = "Word examples saved."
            scheduleFit()
        } catch {
            status = "Could not save word examples."
        }
    }

    func delete() {
        consent = UUID()
        revision = UUID()
        pendingFit?.cancel()
        model = nil
        captures = []
        count = 0
        do { try store.delete(); status = "Personal learning data deleted." }
        catch { status = "Could not delete personal learning data." }
    }

    private func scheduleFit() {
        guard !fitting else { return }
        pendingFit?.cancel()
        let revision = revision
        let ticket = consent
        let captures = captures
        let previous = model
        let store = store
        pendingFit = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let self, self.permits(ticket), self.revision == revision else { return }
            self.fitting = true
            let fit = await Task.detached(priority: .utility) {
                Result {
                    guard let next = WordRecognizer.fit(captures) else { return nil as WordRecognizer? }
                    if let evaluation = try store.evaluation(), !evaluation.admits(next, over: previous) {
                        throw PrototypeError.message("Kept the previous model after silent evaluation.")
                    }
                    return next
                }
            }.value
            self.fitting = false
            guard self.permits(ticket), self.revision == revision else {
                if self.enabled, !self.captures.isEmpty { self.scheduleFit() }
                return
            }
            do {
                if let next = try fit.get() {
                    try store.saveModel(next)
                    self.model = next
                    self.status = "Word model updated."
                } else {
                    self.status = "Learning words from repeated dictation."
                }
            } catch {
                self.status = error.localizedDescription
            }
        }
    }
}
