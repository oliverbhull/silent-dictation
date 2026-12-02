import Foundation

enum LabelConfidence: String, Codable {
    case provisional, confirmed
}

struct LearningExample: Codable {
    static let version = 1
    var schema = Self.version
    let id: UUID
    let session: UUID
    let recordedAt: Date
    let rawText: String
    let phraseKey: String
    let confidence: LabelConfidence
    let motion: MotionWindow

    static func key(_ text: String) -> String? {
        let words = text.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty, words.count <= 8, text.count <= 100 else { return nil }
        let key = words.joined(separator: " ")
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
        return key.isEmpty ? nil : key
    }
}

struct LearningModel: Codable {
    static let version = 1
    var schema = Self.version
    let generation: UUID
    let datasetIDs: [UUID]
    let labels: [UUID: String]
    let classifier: MotionClassifier

    func suggest(_ trace: Trace) -> String? {
        guard let match = classifier.match(trace), !match.tentative else { return nil }
        return labels[match.label]
    }

    static func fit(_ examples: [LearningExample], generation: UUID, controls: [Example]) -> Self? {
        let groups = Dictionary(grouping: examples, by: \.phraseKey)
            .values.filter { $0.count >= 2 && $0.contains { $0.confidence == .confirmed } }
            .sorted { ($0.last?.recordedAt ?? .distantPast) > ($1.last?.recordedAt ?? .distantPast) }
        var labels = [UUID: String]()
        var templates = controls
        for group in groups.prefix(24) {
            guard let confirmed = group.last(where: { $0.confidence == .confirmed }) else { continue }
            let id = confirmed.id
            let ordered = group.reversed().sorted { lhs, rhs in
                if lhs.confidence != rhs.confidence { return lhs.confidence == .confirmed }
                return lhs.recordedAt > rhs.recordedAt
            }
            var accepted = [(Trace, LabelConfidence)]()
            for example in ordered {
                guard let trace = Trace(example.motion.samples),
                      !accepted.contains(where: { $0.1 == example.confidence && $0.0.distance(to: trace) < 0.025 })
                else { continue }
                accepted.append((trace, example.confidence))
                if accepted.count == 6 { break }
            }
            guard !accepted.isEmpty else { continue }
            labels[id] = confirmed.rawText
            templates += accepted.enumerated().map { index, template in
                Example(label: id, pairIndex: index, kind: template.1 == .confirmed ? .silent : .spoken,
                        trace: template.0)
            }
        }
        guard labels.count >= 2 else { return nil }
        return Self(generation: generation, datasetIDs: examples.map(\.id), labels: labels,
                    classifier: MotionClassifier(templates))
    }
}

// Copied into Learning/frozen-evaluation.json by the experimenter. It never supplies training rows.
struct FrozenLearningEvaluation: Codable {
    struct Take: Codable {
        let phrase: String?
        let samples: [MotionSample]
    }
    let schema: Int
    let takes: [Take]

    func admits(_ candidate: LearningModel, over current: LearningModel?) -> Bool {
        guard schema == 1, takes.contains(where: { $0.phrase == nil }),
              takes.contains(where: { $0.phrase != nil }) else { return false }
        func score(_ model: LearningModel?) -> (correct: Int, falseAccepts: Int) {
            var correct = 0
            var falseAccepts = 0
            for take in takes {
                guard let trace = Trace(take.samples), let result = model?.suggest(trace) else { continue }
                if LearningExample.key(result) == take.phrase.flatMap(LearningExample.key) { correct += 1 }
                else { falseAccepts += 1 }
            }
            return (correct, falseAccepts)
        }
        let baseline = score(current)
        let next = score(candidate)
        return next.correct > baseline.correct && next.falseAccepts <= baseline.falseAccepts
    }
}

struct LearningStore {
    let folder: URL
    static let limit = 240
    static let lifetime: TimeInterval = 90 * 24 * 60 * 60
    private let files = FileManager.default

    private var entries: URL { folder.appendingPathComponent("examples", isDirectory: true) }
    private var model: URL { folder.appendingPathComponent("model.json") }
    private var rollback: URL { folder.appendingPathComponent("previous-model.json") }

    func loadExamples(now: Date = Date()) throws -> [LearningExample] {
        guard files.fileExists(atPath: entries.path) else { return [] }
        let paths = try files.contentsOfDirectory(at: entries, includingPropertiesForKeys: nil)
        let decoded = try paths.filter { $0.pathExtension == "json" }.compactMap { path -> (LearningExample, URL)? in
            let entry = try JSONDecoder().decode(LearningExample.self, from: Data(contentsOf: path))
            guard entry.schema == LearningExample.version else {
                throw PrototypeError.message("Learning examples use an unsupported format.")
            }
            if now.timeIntervalSince(entry.recordedAt) > Self.lifetime {
                try files.removeItem(at: path)
                return nil
            }
            return (entry, path)
        }.sorted {
            if $0.0.recordedAt == $1.0.recordedAt { return $0.0.id.uuidString < $1.0.id.uuidString }
            return $0.0.recordedAt < $1.0.recordedAt
        }
        for (_, path) in decoded.dropLast(Self.limit) { try files.removeItem(at: path) }
        return decoded.suffix(Self.limit).map { $0.0 }
    }

    func save(_ example: LearningExample) throws -> Bool {
        let path = entries.appendingPathComponent(example.id.uuidString + ".json")
        guard !files.fileExists(atPath: path.path) else { return false }
        try prepare(entries)
        try write(example, to: path)
        return true
    }

    func loadModel(retained: Set<UUID>) -> LearningModel? {
        for path in [model, rollback] {
            if let data = try? Data(contentsOf: path),
               let fit = try? JSONDecoder().decode(LearningModel.self, from: data),
               fit.schema == LearningModel.version, Set(fit.datasetIDs).isSubset(of: retained) { return fit }
        }
        return nil
    }

    func saveModel(_ fit: LearningModel, replacing previous: LearningModel?) throws {
        try prepare(folder)
        if let previous { try write(previous, to: rollback) }
        try write(fit, to: model)
    }

    func removeExpiredModels(retained: Set<UUID>) throws {
        for path in [model, rollback] where files.fileExists(atPath: path.path) {
            let fit = try? JSONDecoder().decode(LearningModel.self, from: Data(contentsOf: path))
            if let fit, fit.schema == LearningModel.version, !Set(fit.datasetIDs).isSubset(of: retained) {
                try files.removeItem(at: path)
            }
        }
    }

    func evaluation() throws -> FrozenLearningEvaluation? {
        let path = folder.appendingPathComponent("frozen-evaluation.json")
        guard files.fileExists(atPath: path.path) else { return nil }
        return try JSONDecoder().decode(FrozenLearningEvaluation.self, from: Data(contentsOf: path))
    }

    func delete() throws {
        if files.fileExists(atPath: folder.path) { try files.removeItem(at: folder) }
    }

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
    @Published private(set) var model: LearningModel?
    @Published private(set) var count = 0
    @Published private(set) var status = ""
    private(set) var consent = UUID()
    private let session = UUID()
    private var generation = UUID()
    private var examples = [LearningExample]()
    private var fitting = false
    private var needsFit = false
    private let store: LearningStore
    private let defaults: UserDefaults
    private let workspace: DatasetStore

    init(workspace: DatasetStore, defaults: UserDefaults = .standard) {
        self.workspace = workspace
        self.defaults = defaults
        store = LearningStore(folder: workspace.folder.appendingPathComponent("Learning"))
        enabled = defaults.bool(forKey: "learnFromDictation")
        do {
            try reload()
            model = store.loadModel(retained: Set(examples.map(\.id)))
            if enabled, model?.datasetIDs != examples.map(\.id), !examples.isEmpty { scheduleFit() }
        } catch { status = "learning_load_failed" }
    }

    func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        consent = UUID()
        needsFit = false
        enabled = value
        defaults.set(value, forKey: "learnFromDictation")
        if value { scheduleFit() }
    }

    var ticket: UUID? { enabled ? consent : nil }
    func permits(_ ticket: UUID?) -> Bool { enabled && ticket == consent }

    func record(id: UUID, date: Date, text: String, confidence: LabelConfidence,
                motion: MotionWindow, ticket: UUID?) {
        guard permits(ticket), let key = LearningExample.key(text) else { return }
        do {
            let entry = LearningExample(id: id, session: session, recordedAt: date,
                                        rawText: text, phraseKey: key, confidence: confidence, motion: motion)
            guard try store.save(entry) else { return }
            try reload()
            generation = UUID()
            status = "example_saved"
            scheduleFit()
        } catch {
            generation = UUID()
            status = "learning_write_failed"
        }
    }

    func delete() {
        consent = UUID()
        generation = UUID()
        needsFit = false
        model = nil
        examples = []
        count = 0
        do { try store.delete(); status = "learning_deleted" }
        catch { status = "learning_delete_failed" }
    }

    private func reload() throws {
        examples = try store.loadExamples()
        let retained = Set(examples.map(\.id))
        if let model, !Set(model.datasetIDs).isSubset(of: retained) { self.model = nil }
        count = examples.count
        try store.removeExpiredModels(retained: retained)
    }

    private func scheduleFit() {
        needsFit = true
        guard enabled, !fitting else { return }
        needsFit = false
        fitting = true
        let examples = examples
        let revision = generation
        let ticket = consent
        let previous = model
        let workspace = workspace
        let store = store
        Task {
            let result = await Task.detached(priority: .utility) {
                Result {
                    let controls = ((try? workspace.load())?.trainingTakes ?? [])
                        .filter { $0.kind == .trainingControl }
                        .compactMap { take -> Example? in
                            guard let samples = try? workspace.readMotion(take.id), let trace = Trace(samples) else { return nil }
                            return Example(label: nil, pairIndex: nil, kind: .trainingControl, trace: trace, control: take.control)
                        }
                    guard let fit = LearningModel.fit(examples, generation: revision, controls: controls) else { return nil as LearningModel? }
                    if let evaluation = try store.evaluation(), !evaluation.admits(fit, over: previous) {
                        throw PrototypeError.message("candidate_held_for_evaluation")
                    }
                    return fit
                }
            }.value
            fitting = false
            if permits(ticket), revision == generation {
                do {
                    if let fit = try result.get() {
                        try store.saveModel(fit, replacing: model)
                        model = fit
                        status = "model_ready"
                    } else { status = "enrolling" }
                } catch { status = (error as? PrototypeError)?.localizedDescription ?? "model_fit_failed" }
            }
            if needsFit { scheduleFit() }
        }
    }
}
