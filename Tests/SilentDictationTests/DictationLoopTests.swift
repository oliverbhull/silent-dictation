import ApplicationServices
import AVFoundation
import XCTest
@testable import SilentDictation

final class DictationLoopTests: XCTestCase {
    func testPhysicalHoldEdgesIgnoreRepeatOverlapAndAlreadyHeldKeysOnWake() {
        var edges = HoldEdges(keys: .init(fn: true), chord: .controlOption)
        XCTAssertNil(edges.sample(.init(fn: true)))
        XCTAssertNil(edges.sample(.init()))
        XCTAssertEqual(edges.sample(.init(fn: true)), .down(.spoken))
        XCTAssertNil(edges.sample(.init(fn: true)))
        XCTAssertNil(edges.sample(.init(fn: true, modifiers: 3)))
        XCTAssertEqual(edges.sample(.init(modifiers: 3)), .up(.spoken))
        XCTAssertNil(edges.sample(.init(modifiers: 3)))
        XCTAssertNil(edges.sample(.init()))
        XCTAssertEqual(edges.sample(.init(modifiers: 3)), .down(.silent))
        XCTAssertNil(edges.sample(.init(fn: true, modifiers: 3)))
        XCTAssertEqual(edges.sample(.init(fn: true)), .up(.silent))
        XCTAssertNil(edges.sample(.init(fn: true)))
        XCTAssertNil(edges.sample(.init()))
        XCTAssertNil(edges.sample(.init(modifiers: 11)))
        edges.escape(.init(fn: true))
        XCTAssertNil(edges.sample(.init(fn: true)))
        XCTAssertNil(edges.sample(.init()))
        XCTAssertEqual(edges.sample(.init(fn: true)), .down(.spoken))
    }

    func testMotionRequiresContinuousOverlapAndStableStream() throws {
        let feed = MotionFeed(manager: nil)
        let raw = samples()
        for sample in raw { feed.ingest(sample, location: 1, now: sample.timestamp + 0.02) }
        let end = try XCTUnwrap(raw.last?.timestamp)
        feed.updateStreamingState(now: end + 0.02)
        let old = try XCTUnwrap(feed.readyStream)
        let start = end - 0.67
        let stop = end - 0.08
        let window = try XCTUnwrap(feed.window(old, start: start, end: stop))
        XCTAssertEqual(window.stream.side, 1)
        XCTAssertTrue(window.samples.allSatisfy { $0.timestamp >= start && $0.timestamp <= stop })
        XCTAssertNil(feed.window(old, start: end - 0.5, end: end + 0.1))
        let switched = sampleAt(end + 0.02)
        feed.ingest(switched, location: 2, now: switched.timestamp + 0.02)
        XCTAssertNil(feed.window(old, start: start, end: stop))
        XCTAssertNil(feed.readyStream)
        var discontinuous = raw
        discontinuous.removeSubrange(20...31)
        XCTAssertNil(MotionWindow.validated(stream: old, samples: discontinuous,
                                           start: end - 0.75, end: end - 0.04, deliveryDelay: 0.02))
    }

    func testTimestampedPCMResamplesAndClipsAtRelease() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 9_600))
        buffer.frameLength = 9_600
        buffer.floatChannelData?[0].update(repeating: 0.2, count: 9_600)
        let url = folder.appendingPathComponent("output.wav")
        let bounds = try TimestampedMicrophone.encode([.init(first: 0, frames: buffer)], to: url,
                                                       cutoff: 0.15, routeChanged: true)
        XCTAssertEqual(bounds.first, 0)
        XCTAssertEqual(bounds.last, 0.15, accuracy: 0.0001)
        XCTAssertFalse(bounds.continuous)
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(file.fileFormat.channelCount, 1)
        XCTAssertEqual(file.fileFormat.settings[AVLinearPCMBitDepthKey] as? Int, 16)
        XCTAssertEqual(file.length, 2_400)
    }

    @MainActor
    func testWorkspaceSpacePathUsesSharedOwnershipAndKeepsDatasetFormat() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let feed = MotionFeed(manager: nil)
        let ownership = CaptureOwnership()
        let store = DatasetStore(folder: folder)
        let session = Session(store: store, feed: feed, ownership: ownership)
        session.start()
        defer { session.stop() }
        session.selectControl(0)
        let motion = samples()
        for sample in motion { feed.ingest(sample, location: 1, now: sample.timestamp + 0.02) }
        feed.updateStreamingState(now: hostSeconds())
        let global = try XCTUnwrap(ownership.acquire(.global))
        session.toggleRecording()
        XCTAssertNil(session.recordingAt)
        ownership.release(global)
        session.toggleRecording()
        XCTAssertNotNil(session.recordingAt)
        let id = try XCTUnwrap(ownership.active)
        let offset = hostSeconds() + 0.02
        for index in 0...42 {
            let sample = sampleAt(offset + Double(index) / 50)
            feed.ingest(sample, location: 1, now: sample.timestamp + 0.02)
        }
        session.toggleRecording()
        XCTAssertNil(ownership.active)
        let take = try XCTUnwrap(store.load().takes.first)
        XCTAssertEqual(take.id, id)
        XCTAssertEqual(take.kind, .trainingControl)
        XCTAssertEqual(try store.readMotion(id).count, 43)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.audioURL(id).path))
    }

    @MainActor
    func testQuickReleaseAndEscapeInvalidatePermissionAndStartup() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        rig.micStatus = .notDetermined
        rig.down(.spoken)
        await waitUntil { rig.permission != nil }
        rig.up(.spoken)
        rig.permission?.resume(returning: true)
        await Task.yield()
        XCTAssertEqual(rig.audioStarts, 0)

        rig.micStatus = .authorized
        rig.down(.spoken)
        let first = try XCTUnwrap(rig.audio)
        let firstID = rig.ownership.active
        rig.up(.spoken)
        XCTAssertEqual(first.stops, [false])
        first.ready?(hostSeconds())
        XCTAssertNil(rig.ownership.active)

        rig.down(.spoken)
        let second = try XCTUnwrap(rig.audio)
        XCTAssertNotEqual(rig.ownership.active, firstID)
        rig.controller.handle(.cancel, at: hostSeconds())
        second.ready?(hostSeconds())
        XCTAssertEqual(second.stops, [false])
        XCTAssertEqual(rig.decodeCalls, 0)
        XCTAssertNil(rig.ownership.active)

        let workspace = try XCTUnwrap(rig.ownership.acquire(.workspace))
        rig.down(.silent)
        rig.down(.spoken)
        XCTAssertEqual(rig.ownership.active, workspace)
        XCTAssertEqual(rig.audioStarts, 2)
    }

    @MainActor
    func testSleepCancelsPendingAudioAndRejectsEdgesUntilWake() throws {
        let rig = try Rig()
        defer { rig.clean() }
        rig.down(.spoken)
        let audio = try XCTUnwrap(rig.audio)
        rig.controller.sleep()
        XCTAssertEqual(audio.stops, [false])
        audio.ready?(hostSeconds())
        rig.down(.spoken)
        rig.down(.silent)
        XCTAssertNil(rig.ownership.active)
        rig.controller.wake()
        rig.down(.spoken)
        XCTAssertEqual(rig.audioStarts, 2)
    }

    @MainActor
    func testSpokenPairUsesRawASRAndSameUUIDAfterDuplicateAudioCompletion() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        rig.controller.setLearning(true)
        rig.raw = "  Ready to go.\n"
        rig.insertion = .unavailable
        let keyDown = hostSeconds() - 0.5
        rig.down(.spoken, at: keyDown)
        let id = try XCTUnwrap(rig.ownership.active)
        let audio = try XCTUnwrap(rig.audio)
        audio.bounds = AudioBounds(first: keyDown + 0.025, last: keyDown + 0.45, continuous: true)
        audio.duplicate = true
        audio.ready?(audio.bounds.first)
        rig.up(.spoken)
        await waitUntil { rig.learning.count == 1 }
        XCTAssertEqual(rig.windows.first?.0, audio.bounds.first)
        XCTAssertEqual(rig.windows.first?.1, audio.bounds.last)
        XCTAssertEqual(rig.decodeCalls, 1)
        XCTAssertEqual(rig.inserted, ["Ready to go."])
        XCTAssertEqual(rig.controller.draft?.id, id)
        let examples = try rig.store.loadExamples()
        XCTAssertEqual(examples.map(\.id), [id])
        XCTAssertEqual(examples.first?.rawText, rig.raw)
        XCTAssertEqual(examples.first?.confidence, .provisional)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.url.deletingLastPathComponent().path))
    }

    @MainActor
    func testMotionLossRouteChangeOptOutAndStorageFailureStillDeliver() async throws {
        for interruption in ["motion", "route", "consent", "storage"] {
            let rig = try Rig()
            defer { rig.clean() }
            rig.controller.setLearning(true)
            if interruption == "storage" { try Data().write(to: rig.store.folder) }
            if interruption == "motion" { rig.motionAvailable = false }
            rig.down(.spoken, at: hostSeconds() - 1)
            let audio = try XCTUnwrap(rig.audio)
            audio.bounds = AudioBounds(first: hostSeconds() - 0.9, last: hostSeconds() - 0.1,
                                       continuous: interruption != "route")
            audio.ready?(audio.bounds.first)
            rig.up(.spoken)
            if interruption == "consent" { rig.controller.setLearning(false); rig.controller.setLearning(true) }
            await waitUntil { rig.ownership.active == nil }
            XCTAssertEqual(rig.inserted, [rig.raw], interruption)
            XCTAssertEqual(rig.learning.count, 0, interruption)
            if interruption == "storage" {
                await waitUntil { rig.learning.status == "learning_write_failed" }
            }
        }
    }

    @MainActor
    func testCanceledLateDecoderCannotWriteOrInsertIntoNewTake() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        rig.controller.setLearning(true)
        rig.waitForDecoder = true
        rig.down(.spoken, at: hostSeconds() - 1)
        let audio = try XCTUnwrap(rig.audio)
        audio.ready?(hostSeconds() - 0.8)
        rig.up(.spoken)
        await waitUntil { rig.decoder != nil }
        rig.controller.handle(.cancel, at: hostSeconds())
        rig.down(.silent, at: hostSeconds() - 0.5)
        let silent = rig.ownership.active
        rig.decoder?.resume(returning: "Late text")
        await Task.yield()
        XCTAssertEqual(rig.ownership.active, silent)
        XCTAssertTrue(rig.inserted.isEmpty)
        XCTAssertEqual(rig.learning.count, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.url.deletingLastPathComponent().path))
        rig.up(.silent)
        await waitUntil { rig.controller.draft != nil }
        XCTAssertEqual(rig.controller.draft?.id, silent)
    }

    @MainActor
    func testSilentReviewIsMicIndependentAndCommitsOnlyFinalText() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        rig.controller.setLearning(true)
        rig.micStatus = .denied
        rig.whistleAvailable = false
        rig.down(.silent, at: hostSeconds() - 0.5)
        let id = rig.ownership.active
        rig.up(.silent)
        await waitUntil { rig.controller.draft != nil }
        let draft = try XCTUnwrap(rig.controller.draft)
        XCTAssertEqual(draft.id, id)
        XCTAssertEqual(draft.text, "")
        draft.text = "  Edited 🦉 e\u{0301}\n"
        draft.hasComposition = { true }
        rig.controller.confirmDraft(.insert)
        XCTAssertTrue(rig.inserted.isEmpty)
        draft.hasComposition = { false }
        rig.controller.confirmDraft(.insert)
        rig.controller.confirmDraft(.insert)
        await waitUntil { rig.controller.draft == nil }
        XCTAssertEqual(rig.inserted, [draft.text])
        XCTAssertEqual(try rig.store.loadExamples().first?.rawText, draft.text)
        XCTAssertEqual(try rig.store.loadExamples().first?.confidence, .confirmed)
        XCTAssertEqual(rig.audioStarts, 0)
        XCTAssertEqual(rig.permissionCalls, 0)
        XCTAssertEqual(rig.decodeCalls, 0)
    }

    @MainActor
    func testCopyFallbackAndCancelDoNotRetryInsertion() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        rig.controller.setLearning(true)
        rig.down(.silent, at: hostSeconds() - 0.5)
        rig.up(.silent)
        await waitUntil { rig.controller.draft != nil }
        let draft = try XCTUnwrap(rig.controller.draft)
        draft.text = "Reviewed text"
        rig.insertion = .unavailable
        rig.controller.confirmDraft(.insert)
        await waitUntil { !draft.allowInsert }
        XCTAssertEqual(rig.learning.count, 0)
        rig.controller.confirmDraft(.insert)
        rig.controller.confirmDraft(.copy)
        XCTAssertEqual(rig.copied, ["Reviewed text"])
        XCTAssertEqual(rig.inserted, ["Reviewed text"])
        XCTAssertEqual(rig.learning.count, 1)
        rig.down(.silent, at: hostSeconds() - 0.5)
        rig.up(.silent)
        await waitUntil { rig.controller.draft != nil }
        rig.controller.draft?.text = "Discard this"
        rig.controller.cancelDraft()
        XCTAssertEqual(rig.learning.count, 1)
    }

    @MainActor
    func testPracticeAndDeletionInvalidateFitAndKeepTrainingSeparate() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        rig.controller.setLearning(true)
        rig.controller.setChord(.controlOption)
        rig.down(.spoken, at: hostSeconds() - 0.5)
        rig.audio?.ready?(hostSeconds() - 0.45)
        rig.up(.spoken)
        await waitUntil { rig.learning.count == 1 }
        rig.controller.armPractice()
        rig.down(.silent, at: hostSeconds() - 0.5)
        rig.up(.silent)
        await waitUntil { rig.controller.draft != nil }
        XCTAssertEqual(rig.controller.draft?.text, rig.raw)
        rig.controller.draft?.text = "Correct reviewed label"
        rig.controller.confirmDraft(.save)
        XCTAssertEqual(rig.inserted, [rig.raw])
        XCTAssertEqual(rig.learning.count, 2)
        let ticket = rig.learning.ticket
        rig.controller.deleteLearning()
        rig.learning.record(id: UUID(), date: Date(), text: "Late practice", confidence: .confirmed,
                            motion: exampleWindow(), ticket: ticket)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(rig.learning.count, 0)
        XCTAssertNil(rig.learning.model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.store.folder.path))
    }

    @MainActor
    func testDeletionAndOptOutInvalidateInFlightModelPromotion() async throws {
        for delete in [true, false] {
            let rig = try Rig()
            defer { rig.clean() }
            rig.controller.setLearning(true)
            for (axis, text) in ["Ready now", "All clear"].enumerated() {
                for confidence in [LabelConfidence.provisional, .confirmed] {
                    rig.learning.record(id: UUID(), date: Date(), text: text, confidence: confidence,
                                        motion: exampleWindow(axis: axis), ticket: rig.learning.ticket)
                }
            }
            XCTAssertEqual(rig.learning.count, 4)
            if delete { rig.controller.deleteLearning() } else { rig.controller.setLearning(false) }
            try await Task.sleep(for: .milliseconds(70))
            XCTAssertNil(rig.learning.model)
            XCTAssertEqual(rig.learning.count, delete ? 0 : 4)
            XCTAssertFalse(FileManager.default.fileExists(atPath: rig.store.folder.appendingPathComponent("model.json").path))
        }
    }

    func testModelNeedsRepeatedConfirmedPhrasesAndEvaluationRejectsFalseAccepts() throws {
        let labels = [("Ready now", 0), ("All clear", 1)]
        var examples = [LearningExample]()
        for (text, axis) in labels {
            for confidence in [LabelConfidence.provisional, .confirmed] {
                examples.append(LearningExample(id: UUID(), session: UUID(), recordedAt: Date(),
                                                rawText: text, phraseKey: LearningExample.key(text)!,
                                                confidence: confidence, motion: exampleWindow(axis: axis)))
            }
        }
        XCTAssertNil(LearningModel.fit(Array(examples.dropLast()), generation: UUID(), controls: []))
        let model = try XCTUnwrap(LearningModel.fit(examples, generation: UUID(), controls: []))
        XCTAssertEqual(model.suggest(try XCTUnwrap(Trace(exampleWindow(axis: 0).samples))), "Ready now")
        let intended = exampleWindow(axis: 0).samples
        let rejected = exampleWindow(axis: 2).samples
        XCTAssertTrue(FrozenLearningEvaluation(schema: 1, takes: [
            .init(phrase: "Ready now", samples: intended), .init(phrase: nil, samples: rejected)
        ]).admits(model, over: nil))
        XCTAssertFalse(FrozenLearningEvaluation(schema: 1, takes: [
            .init(phrase: "Ready now", samples: intended), .init(phrase: nil, samples: intended)
        ]).admits(model, over: nil))
    }

    func testLearningStoreKeepsImmutableEntriesPrivateAndExpiresAcrossLaunch() throws {
        let folder = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = LearningStore(folder: folder.appendingPathComponent("Learning"))
        let old = LearningExample(id: UUID(), session: UUID(), recordedAt: .distantPast,
                                  rawText: "Old", phraseKey: "old", confidence: .confirmed, motion: exampleWindow())
        let new = LearningExample(id: UUID(), session: UUID(), recordedAt: Date(),
                                  rawText: "New", phraseKey: "new", confidence: .provisional, motion: exampleWindow())
        XCTAssertTrue(try store.save(old))
        XCTAssertTrue(try store.save(new))
        XCTAssertFalse(try store.save(new))
        let path = store.folder.appendingPathComponent("examples/\(new.id.uuidString).json")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? Int, 0o600)
        let reopened = LearningStore(folder: store.folder)
        XCTAssertEqual(try reopened.loadExamples().map(\.id), [new.id])
        try reopened.delete()
        XCTAssertTrue(try reopened.loadExamples().isEmpty)
    }

    @MainActor
    private func waitUntil(_ ready: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<180 {
            if ready() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Timed out waiting for transition", file: file, line: line)
    }
}

private func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    return url
}

private func sampleAt(_ time: Double, value: Double = 0, axis: Int = 0) -> MotionSample {
    MotionSample(timestamp: time, rotationX: axis == 0 ? value : 0, rotationY: axis == 1 ? value : 0,
                 rotationZ: axis == 2 ? value : 0, accelerationX: 0, accelerationY: 0, accelerationZ: 0)
}

private func samples(axis: Int = 0) -> [MotionSample] {
    let base = hostSeconds() - 1
    return (0...49).map { sampleAt(base + Double($0) / 50, value: sin(Double($0) / 4) * 0.07, axis: axis) }
}

private func exampleWindow(stream: MotionStream = .init(generation: UUID(), side: 1),
                           axis: Int = 0, start: Double = 1, end: Double = 2) -> MotionWindow {
    MotionWindow(stream: stream, samples: samples(axis: axis), observedHz: 50,
                 deliveryDelay: 0.02, start: start, end: end)
}

private final class FakeAudio: DictationAudio {
    let url: URL
    var ready: ((Double) -> Void)?
    var duplicate = false
    var bounds = AudioBounds(first: 1, last: 2, continuous: true)
    var stops = [Bool]()

    init(_ url: URL) { self.url = url }

    func start(_ ready: @escaping (Double) -> Void, failed: @escaping (Error) -> Void) {
        self.ready = ready
    }

    func stop(at cutoff: Double, keep: Bool, completion: @escaping (Result<AudioBounds, Error>) -> Void) {
        stops.append(keep)
        if keep { try? Data([1]).write(to: url) }
        completion(.success(bounds))
        if duplicate { completion(.success(bounds)) }
    }
}

@MainActor
private final class Rig {
    let folder: URL
    let defaults: UserDefaults
    let suite = UUID().uuidString
    let ownership = CaptureOwnership()
    let stream = MotionStream(generation: UUID(), side: 1)
    let learning: PersonalLearning
    let store: LearningStore
    var controller: GlobalDictation!
    var micStatus = AVAuthorizationStatus.authorized
    var permission: CheckedContinuation<Bool, Never>?
    var decoder: CheckedContinuation<String, Never>?
    var waitForDecoder = false
    var permissionCalls = 0
    var audioStarts = 0
    var decodeCalls = 0
    var motionAvailable = true
    var whistleAvailable = true
    var raw = "Ready now"
    var audio: FakeAudio?
    var inserted = [String]()
    var copied = [String]()
    var windows = [(Double, Double)]()
    var insertion = InsertionResult.inserted

    init() throws {
        folder = try temporaryFolder()
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        store = LearningStore(folder: folder.appendingPathComponent("Learning"))
        learning = PersonalLearning(workspace: DatasetStore(folder: folder), defaults: defaults)
        let services = DictationServices(
            whistleAvailable: { [unowned self] in whistleAvailable },
            microphoneStatus: { [unowned self] in micStatus },
            requestMicrophone: { [unowned self] in
                permissionCalls += 1
                return await withCheckedContinuation { permission = $0 }
            },
            makeAudio: { [unowned self] url, _ in
                audioStarts += 1
                let next = FakeAudio(url)
                audio = next
                return next
            },
            transcribe: { [unowned self] _ in
                decodeCalls += 1
                if waitForDecoder { return await withCheckedContinuation { decoder = $0 } }
                return raw
            },
            captureTarget: {
                let field = AXUIElementCreateApplication(getpid())
                return EditorTarget(pid: getpid(), window: field, field: field, range: CFRange())
            },
            insert: { [unowned self] text, _ in inserted.append(text); return insertion },
            copy: { [unowned self] in copied.append($0) },
            motionStream: { [unowned self] in motionAvailable ? stream : nil },
            motionWindow: { [unowned self] stream, start, end in
                windows.append((start, end))
                return motionAvailable ? exampleWindow(stream: stream, start: start, end: end) : nil
            })
        controller = GlobalDictation(feed: MotionFeed(manager: nil), ownership: ownership, learning: learning,
                                     defaults: defaults, services: services, presentPanels: false)
    }

    func down(_ mode: DictationMode, at time: Double = hostSeconds()) { controller.handle(.down(mode), at: time) }
    func up(_ mode: DictationMode) { controller.handle(.up(mode), at: hostSeconds()) }
    func clean() {
        controller.handle(.cancel, at: hostSeconds())
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }
}
