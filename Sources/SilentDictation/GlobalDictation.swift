import AppKit
import AVFoundation

@MainActor
struct DictationServices {
    var canStartAudio: () -> Bool = { true }
    var conomoAvailable: () -> Bool = { true }
    var microphoneStatus: () -> AVAuthorizationStatus
    var requestMicrophone: () async -> Bool
    var makeAudio: (URL, Double) -> any DictationAudio
    var transcribe: (URL, Bool) async throws -> DictationTranscript
    var captureTarget: () -> EditorTarget?
    var insertSpoken: (String) -> InsertionResult
    var insert: (String, EditorTarget?) async -> InsertionResult
    var copy: (String) -> Void
    var motionStream: () -> MotionStream?
    var motionWindow: (MotionStream, Double, Double) -> MotionWindow?

    static func live(_ feed: MotionFeed) -> Self {
        .init(canStartAudio: { PhysicalKeys.read().fn },
              conomoAvailable: { (try? ConomoRuntime.installed()) != nil },
              microphoneStatus: { AVCaptureDevice.authorizationStatus(for: .audio) },
              requestMicrophone: { await AVCaptureDevice.requestAccess(for: .audio) },
              makeAudio: { TimestampedMicrophone(url: $0, admitted: $1) },
              transcribe: { try await transcribeDictation($0, timed: $1) },
              captureTarget: { EditorTarget.capture() },
              insertSpoken: { EditorInsertion.insertIntoFocusedEditor($0) },
              insert: { await EditorInsertion.insert($0, at: $1) },
              copy: { EditorInsertion.copy($0) },
              motionStream: { feed.readyStream },
              motionWindow: { feed.window($0, start: $1, end: $2) })
    }
}

@MainActor
final class GlobalDictation: ObservableObject {
    enum Action { case insert, copy }
    private enum Phase { case permission, starting, recording, stopping, decoding, delivering, canceled }

    private final class Take {
        let id: UUID
        let mode: DictationMode
        let started: Double
        let date = Date()
        let target: EditorTarget?
        let activation: UUID
        let consent: UUID?
        let stream: MotionStream?
        var phase: Phase
        var firstPCM: Double?
        var audio: (any DictationAudio)?
        var task: Task<Void, Never>?
        var directory: URL?
        var deadline: Task<Void, Never>?

        init(id: UUID, mode: DictationMode, started: Double, target: EditorTarget?, activation: UUID,
             consent: UUID?, stream: MotionStream?) {
            self.id = id
            self.mode = mode
            self.started = started
            self.target = target
            self.activation = activation
            self.consent = consent
            self.stream = stream
            phase = mode == .silent ? .recording : .permission
        }

        var audioURL: URL? { directory?.appendingPathComponent("take.wav") }
    }

    @Published private(set) var chord: SilentChord
    @Published private(set) var paused: Bool
    @Published private(set) var readiness: ShortcutMonitor.Readiness = .paused
    @Published private(set) var motion: MotionState = .checking
    @Published private(set) var status = ""
    @Published private(set) var trainingActivity = ""
    @Published private(set) var latestSilentSuggestion: String?
    private var latestSpokenTake: UUID?
    @Published private(set) var timings = ""
    @Published private(set) var draft: DictationDraft?
    @Published private(set) var conomo = ""
    @Published private(set) var accessibility = false
    @Published private(set) var microphone = ""
    private let feed: MotionFeed
    private let ownership: CaptureOwnership
    let learning: PersonalLearning

    private let defaults: UserDefaults
    private let services: DictationServices
    private let panels: DictationPanels?
    private var take: Take?
    private var activation = UUID()
    private var observers = [NSObjectProtocol]()
    private var started = false
    private var sleeping = false
    private var inserting = false
    private var notificationID = UUID()
    private lazy var monitor = ShortcutMonitor(edge: { [weak self] edge, time in self?.handle(edge, at: time) },
                                              status: { [weak self] state in self?.readiness = state },
                                              ignoreEscape: { [weak self] in self?.panels?.previewHasKey == true })

    init(feed: MotionFeed, ownership: CaptureOwnership, learning: PersonalLearning,
         defaults: UserDefaults = .standard, services: DictationServices? = nil, presentPanels: Bool = true) {
        self.feed = feed
        self.ownership = ownership
        self.learning = learning
        self.defaults = defaults
        self.services = services ?? .live(feed)
        panels = presentPanels ? DictationPanels() : nil
        chord = defaults.string(forKey: "silentChord").flatMap(SilentChord.init(rawValue:)) ?? .unassigned
        paused = defaults.bool(forKey: "pauseShortcuts")
    }

    func start() {
        guard !started else { return }
        started = true
        DictationTemporaryAudio.removeOrphans()
        let center = NSWorkspace.shared.notificationCenter
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.terminate() }
        }
        observers = [
            center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.activation = UUID() }
            },
            center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.sleep() }
            },
            center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) {
                [weak self] _ in MainActor.assumeIsolated { self?.wake() }
            }
        ]
        feed.onGlobalState = { [weak self] state in self?.motion = state }
        configure()
        refreshPermissions()
    }

    private func terminate() {
        let directory = take?.directory
        cancel()
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    func refreshPermissions() {
        accessibility = AXIsProcessTrusted()
        conomo = services.conomoAvailable() ? "Local Conomo installed" : "Local Conomo unavailable"
        switch services.microphoneStatus() {
        case .authorized: microphone = "Microphone allowed"
        case .notDetermined: microphone = "Microphone asks on first Fn hold"
        default: microphone = "Microphone permission required"
        }
    }

    var readinessDescription: String {
        if readiness != .ready { return readiness.rawValue }
        if conomo == "Local Conomo unavailable" { return conomo }
        if !accessibility { return "Accessibility required for insertion" }
        return readiness.rawValue
    }

    func setPaused(_ value: Bool) {
        paused = value
        defaults.set(value, forKey: "pauseShortcuts")
        cancel()
        configure()
    }

    func setChord(_ value: SilentChord) {
        chord = value
        defaults.set(value.rawValue, forKey: "silentChord")
        cancel()
        configure()
    }

    func setLearning(_ value: Bool) {
        learning.setEnabled(value)
        updateMotionDemand()
    }

    func deleteLearning() {
        learning.delete()
    }

    var learnedPracticeWord: String? {
        guard let side = services.motionStream()?.side,
              let templates = learning.model?.vocabularies[side]?.templates else { return nil }
        return templates.first(where: { $0.word == "hello" })?.word ?? templates.first?.word
    }

    func reconnectAirPods() {
        feed.retry()
    }

    func requestInputMonitoring() {
        _ = CGRequestListenEventAccess()
        configure()
    }

    func requestAccessibility() {
        let prompt = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(prompt)
        refreshPermissions()
    }

    private func updateMotionDemand() {
        feed.setNeeded(.global, !sleeping && !paused && (learning.enabled || chord != .unassigned))
        motion = feed.state
    }

    private func configure() {
        if started { monitor.configure(enabled: !paused && !sleeping, chord: chord) }
        updateMotionDemand()
    }

    func sleep() {
        sleeping = true
        cancel()
        feed.setSuspended(true)
        configure()
    }

    func wake() {
        sleeping = false
        feed.setSuspended(false)
        configure()
        refreshPermissions()
    }

    func handle(_ edge: HoldEdge, at time: Double) {
        guard !paused, !sleeping else { return }
        switch edge {
        case .cancel:
            if draft?.hasComposition() == true { return }
            cancel()
        case let .down(mode):
            begin(mode, at: time)
        case let .up(mode):
            guard let take, take.mode == mode else { return }
            release(take, at: time)
        }
    }

    private func begin(_ mode: DictationMode, at time: Double) {
        guard take == nil, !inserting, ownership.active == nil else { return }
        if draft != nil {
            guard mode == .spoken else { return }
            cancelDraft()
        }
        if mode == .spoken && !services.conomoAvailable() {
            latestSpokenTake = nil
            trainingActivity = "Dictation could not start. Local Conomo is unavailable."
            notify("Local Conomo is unavailable. Check Dictation Settings.", icon: "exclamationmark.circle")
            return
        }
        if mode == .silent { latestSilentSuggestion = nil }
        let consent = learning.ticket
        let stream = mode == .silent || consent != nil ? services.motionStream() : nil
        if mode == .silent && stream == nil {
            notify("AirPods motion is unavailable. Reconnect and try again.", icon: "earbuds")
            return
        }
        guard let id = ownership.acquire(.global) else { return }
        let target = mode == .silent ? services.captureTarget() : nil
        let take = Take(id: id, mode: mode, started: time, target: target,
                        activation: activation, consent: consent, stream: stream)
        self.take = take
        if mode == .spoken {
            latestSpokenTake = id
            trainingActivity = "Starting microphone…"
        }
        let duration = mode == .spoken ? TimestampedMicrophone.maximumDuration : 12
        take.deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, duration - (hostSeconds() - time))))
            guard !Task.isCancelled, let self, self.take?.id == id else { return }
            if let take = self.take, mode == .spoken, take.phase == .recording {
                self.release(take, at: time + duration)
            } else {
                self.cancel()
                self.notify("Hold timed out. Release the shortcut and try again.", icon: "clock")
            }
        }
        if mode == .silent {
            recording("Silent recording", icon: "waveform.path")
        } else {
            microphonePermission(for: take)
        }
    }

    private func microphonePermission(for take: Take) {
        let id = take.id
        switch services.microphoneStatus() {
        case .authorized: startAudio(take)
        case .notDetermined:
            take.task = Task { [weak self] in
                guard let self, self.take?.id == id, !Task.isCancelled else { return }
                let allowed = await services.requestMicrophone()
                refreshPermissions()
                guard let take = self.take, take.id == id, take.phase == .permission else { return }
                if allowed { startAudio(take) }
                else { fail(take, "Microphone permission was denied.") }
            }
        default: fail(take, "Allow microphone access in System Settings.")
        }
    }

    private func startAudio(_ take: Take) {
        guard services.canStartAudio() else { cancel(); return }
        do {
            let directory = try DictationTemporaryAudio.makeDirectory(id: take.id)
            take.directory = directory
            let audio = services.makeAudio(directory.appendingPathComponent("take.wav"), take.started)
            take.audio = audio
            take.phase = .starting
            let id = take.id
            audio.start({ [weak self] timestamp in
                guard let self, let take = self.take, take.id == id, take.phase == .starting else { return }
                take.firstPCM = timestamp
                take.phase = .recording
                self.notificationID = UUID()
                self.status = "Recording"
                self.updateTraining(take, "Recording. Release Fn to finish.")
                self.panels?.showWaveform { [weak audio] in audio?.inputLevel ?? 0 }
            }, failed: { [weak self] error in
                guard let self, let take = self.take, take.id == id, take.phase == .starting else { return }
                self.fail(take, error.localizedDescription)
            })
        } catch { fail(take, "Could not prepare temporary audio.") }
    }

    private func release(_ take: Take, at time: Double) {
        guard take.phase == .recording else {
            if take.phase == .starting || take.phase == .permission { cancel() }
            return
        }
        take.deadline?.cancel()
        panels?.hideIndicator()
        if take.mode == .silent {
            take.phase = .decoding
            finishSilent(take, end: time)
            return
        }
        guard let audio = take.audio, let first = take.firstPCM, first < time else { cancel(); return }
        take.phase = .stopping
        let id = take.id
        audio.stop(at: time, keep: true) { [weak self] result in
            guard let self, let take = self.take, take.id == id else { return }
            if take.phase == .canceled { self.finish(take); return }
            guard take.phase == .stopping else { return }
            take.audio = nil
            switch result {
            case let .success(bounds): self.decode(take, bounds: bounds, released: time)
            case let .failure(error): self.fail(take, error.localizedDescription)
            }
        }
    }

    private func finishSilent(_ take: Take, end: Double) {
        let id = take.id
        take.task = Task { [weak self] in
            guard let self, let take = self.take, take.id == id else { return }
            let window = await Self.pair(take.stream, start: take.started, end: end, read: services.motionWindow)
            guard self.take?.id == id, take.phase == .decoding else { return }
            guard let window else {
                fail(take, "Motion was interrupted or too short. Try another silent hold.")
                return
            }
            let model = learning.model
            let suggestion = await Task.detached(priority: .userInitiated) {
                model?.recognize(window).joined(separator: " ") ?? ""
            }.value
            guard self.take?.id == id, take.phase == .decoding else { return }
            latestSilentSuggestion = suggestion
            let detail = suggestion.isEmpty ? "No words recognized. Edit the text before inserting it, or cancel and try again."
                : "Review the words before inserting them."
            let draft = DictationDraft(id: id, title: "Silent dictation", text: suggestion, detail: detail,
                                       target: eligibleTarget(take), activation: take.activation)
            timings = String(format: "Silent release to preview %.0f ms · no audio frames", (hostSeconds() - end) * 1_000)
            finish(take)
            show(draft)
        }
    }

    private func decode(_ take: Take, bounds: AudioBounds, released: Double) {
        guard let url = take.audioURL else { finish(take); return }
        take.phase = .decoding
        let id = take.id
        let transcribe = services.transcribe
        let readMotion = services.motionWindow
        let eligibleDuration = (0.12...12.1).contains(bounds.last - bounds.first)
        let stream = bounds.continuous && eligibleDuration && learning.permits(take.consent) ? take.stream : nil
        updateTraining(take, "Transcribing…")
        let task = Task { [weak self] in
            // Capture the matching window while audio decodes. Text delivery never waits for motion.
            async let paired = Self.pair(stream, start: bounds.first, end: bounds.last, read: readMotion)
            guard let self, self.take?.id == id, take.phase == .decoding else { return }
            do {
                let transcript = try await transcribe(url, stream != nil)
                guard self.take?.id == id, take.phase == .decoding else { return }
                let text = transcript.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { fail(take, "Conomo returned an empty transcript."); return }
                let elapsed = hostSeconds() - released
                timings = String(format: "Fn to PCM %.0f ms · release to text %.0f ms",
                                 (bounds.first - take.started) * 1_000, elapsed * 1_000)
                take.phase = .delivering
                let outcome = services.insertSpoken(text)
                guard self.take?.id == id, take.phase == .delivering else { return }
                finish(take)
                if outcome != .inserted {
                    show(DictationDraft(id: id, title: "Spoken dictation", text: text,
                                        detail: "Automatic paste was unavailable. Copy the transcript to paste it yourself."))
                }
                let window = await paired
                guard learning.permits(take.consent) else {
                    updateTraining(take, "Dictation finished. Learning was off or changed during this hold.")
                    return
                }
                guard eligibleDuration else {
                    updateTraining(take, "Dictation finished. Training accepts spoken holds up to 12 seconds.")
                    return
                }
                guard bounds.continuous else {
                    updateTraining(take, "Dictation finished. The microphone stream was interrupted.")
                    return
                }
                guard let window else {
                    updateTraining(take, take.stream == nil
                        ? "Dictation finished. AirPods motion was unavailable when recording began."
                        : "Dictation finished. No continuous AirPods motion matched this recording.")
                    return
                }
                guard !transcript.words.isEmpty else {
                    updateTraining(take, "Dictation finished. The app could not tell when each word was spoken, so it saved no examples.")
                    return
                }
                updateTraining(take, "Matching words to AirPods motion…")
                if self.take == nil {
                    timings += String(format: " · motion delivery %.0f ms", window.deliveryDelay * 1_000)
                }
                let date = take.date
                let capture = await Task.detached(priority: .utility) {
                    WordCapture.collect(id: id, date: date, window: window, words: transcript.words)
                }.value
                guard learning.permits(take.consent) else {
                    updateTraining(take, "Learning changed before the example was saved.")
                    return
                }
                if let capture {
                    learning.record(capture, ticket: take.consent)
                    guard learning.captures.contains(where: { $0.id == id }) else {
                        updateTraining(take, "Could not save this example.")
                        return
                    }
                    let words = capture.words.prefix(5).map { "“\($0.word)”" }.joined(separator: ", ")
                    let more = capture.words.count - min(capture.words.count, 5)
                    if words.isEmpty {
                        updateTraining(take, "Saved background motion. No words were saved. Try a short, clearly spoken take.")
                    } else {
                        let remaining = more > 0 ? " and \(more) more" : ""
                        updateTraining(take, "Saved word examples for \(words)\(remaining).")
                    }
                } else {
                    updateTraining(take, "Dictation finished. The app could not match words to clear motion. Try a short phrase while keeping your head still.")
                }
            } catch {
                guard self.take?.id == id, take.phase == .decoding else { return }
                fail(take, error.localizedDescription)
            }
        }
        take.task = task
    }

    private static func pair(_ stream: MotionStream?, start: Double, end: Double,
                             read: (MotionStream, Double, Double) -> MotionWindow?) async -> MotionWindow? {
        guard let stream else { return nil }
        for _ in 0..<7 {
            guard !Task.isCancelled else { return nil }
            if let window = read(stream, start, end) { return window }
            try? await Task.sleep(for: .milliseconds(35))
        }
        return nil
    }

    private func eligibleTarget(_ take: Take) -> EditorTarget? {
        activation == take.activation ? take.target : nil
    }

    private func show(_ draft: DictationDraft) {
        self.draft = draft
        panels?.showPreview(draft, coordinator: self)
    }

    func confirmDraft(_ action: Action) {
        guard let draft, !draft.inserting, !draft.hasComposition(),
              !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let text = draft.text
        switch action {
        case .copy:
            services.copy(text)
            cancelDraft()
        case .insert:
            guard draft.allowInsert else { return }
            draft.inserting = true
            inserting = true
            panels?.hidePreview()
            Task {
                // Ordering out our non-activating panel returns key focus to the original app.
                await Task.yield()
                guard self.draft?.id == draft.id else { inserting = false; return }
                let outcome = await services.insert(text, activation == draft.activation ? draft.target : nil)
                inserting = false
                guard self.draft?.id == draft.id else { return }
                draft.inserting = false
                if outcome == .inserted {
                    cancelDraft()
                } else {
                    draft.allowInsert = false
                    draft.detail = outcome == .unverified ? "Check the original field. Paste could not be verified."
                        : "The original field changed or is unavailable. Copy your reviewed text."
                    show(draft)
                }
            }
        }
    }

    func cancelDraft() {
        draft = nil
        panels?.hidePreview()
    }

    private func cancel() {
        cancelDraft()
        panels?.hideIndicator()
        guard let take, take.phase != .canceled else { return }
        let wasStopping = take.phase == .stopping
        updateTraining(take, "Dictation canceled.")
        take.phase = .canceled
        take.task?.cancel()
        take.deadline?.cancel()
        guard !wasStopping else { return }
        if let audio = take.audio {
            audio.stop(at: hostSeconds(), keep: false) { [weak self] _ in self?.finish(take) }
        } else {
            finish(take)
        }
    }

    private func finish(_ take: Take) {
        guard self.take?.id == take.id else { return }
        take.deadline?.cancel()
        if let directory = take.directory { try? FileManager.default.removeItem(at: directory) }
        self.take = nil
        ownership.release(take.id)
    }

    private func fail(_ take: Take, _ message: String) {
        cancel()
        updateTraining(take, message)
        notify(message, icon: "exclamationmark.circle")
    }

    private func updateTraining(_ take: Take, _ message: String) {
        guard latestSpokenTake == take.id else { return }
        trainingActivity = message
    }

    private func recording(_ title: String, icon: String) {
        notificationID = UUID()
        status = title
        panels?.showIndicator(title, icon: icon)
    }

    private func notify(_ title: String, icon: String) {
        recording(title, icon: icon)
        let id = notificationID
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard self?.notificationID == id else { return }
            self?.panels?.hideIndicator()
        }
    }
}
