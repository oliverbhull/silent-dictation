import AVFoundation
import Foundation

struct TimedWord: Decodable {
    let word: String
    let start: Double
    let end: Double
    let probability: Double?
}

struct DictationTranscript {
    let text: String
    var words: [TimedWord] = []
}

struct ConomoRuntime {
    let worker: URL
    let model: URL

    private struct ModelAssets: Decodable {
        struct Asset: Decodable { let version: String }
        let assets: [String: Asset]
    }

    static func installed() throws -> Self {
        let files = FileManager.default
        let env = ProcessInfo.processInfo.environment
        let resources = URL(fileURLWithPath: "/Applications/Memo.app/Contents/Resources", isDirectory: true)
        let runtime = resources.appendingPathComponent("conomo", isDirectory: true)
        let worker = env["SILENT_DICTATION_CONOMO_WORKER"].map { URL(fileURLWithPath: $0) }
            ?? runtime.appendingPathComponent("conomo")
        let model: URL
        if let override = env["SILENT_DICTATION_CONOMO_MODEL_DIR"] {
            model = URL(fileURLWithPath: override, isDirectory: true)
        } else if let data = try? Data(contentsOf: resources.appendingPathComponent("model-assets.json")),
                  let version = try? JSONDecoder().decode(ModelAssets.self, from: data).assets["conomo"]?.version {
            model = files.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Memo/model-assets/conomo")
                .appendingPathComponent(version, isDirectory: true)
        } else {
            model = runtime.appendingPathComponent("model", isDirectory: true)
        }
        guard files.isExecutableFile(atPath: worker.path),
              files.isReadableFile(atPath: model.appendingPathComponent("tokens.txt").path) else {
            throw PrototypeError.message("Open Memo’s local Conomo worker or model could not be found.")
        }
        return Self(worker: worker, model: model)
    }

    func check() throws {
        _ = try run(audio: nil, job: ConomoJob())
    }

    func transcribe(_ audio: URL) throws -> String {
        try dictation(audio, job: ConomoJob()).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func dictation(_ audio: URL, timed: Bool = false, job: ConomoJob) throws -> DictationTranscript {
        if timed {
            // Older or overridden workers can still deliver text if timing fails.
            if let reply = try? run(audio: audio, job: job, timed: true) {
                try job.checkCancellation()
                return DictationTranscript(text: reply.processedText, words: reply.words ?? [])
            }
            try job.checkCancellation()
        }
        guard let reply = try run(audio: audio, job: job) else {
            throw PrototypeError.message("Conomo returned no transcript.")
        }
        return DictationTranscript(text: reply.processedText, words: reply.words ?? [])
    }

    private struct Reply: Decodable {
        let processedText: String
        let words: [TimedWord]?
    }

    private func run(audio: URL?, job: ConomoJob, timed: Bool = false) throws -> Reply? {
        let process = Process()
        process.executableURL = worker
        process.arguments = ["--worker"]
        if timed, let audio {
            let runtime = worker.deletingLastPathComponent()
            let python = runtime.appendingPathComponent("device-runtime/bin/python3.12")
            let script = Bundle.main.url(forResource: "conomo_timing", withExtension: "py")
                ?? Bundle.module.url(forResource: "conomo_timing", withExtension: "py")
            guard FileManager.default.isExecutableFile(atPath: python.path), let script else {
                throw PrototypeError.message("Local Conomo timing runtime is unavailable.")
            }
            process.executableURL = python
            process.arguments = ["-E", "-s", "-B", script.path, runtime.path, model.path, audio.path]
        }
        var environment = ProcessInfo.processInfo.environment
        environment["CONOMO_MODEL_DIR"] = model.path
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output

        // A file lets the worker read its requests while the parent drains output.
        let requests = try DictationTemporaryAudio.makeDirectory(id: UUID())
        defer { try? FileManager.default.removeItem(at: requests) }
        let path = requests.appendingPathComponent("requests.jsonl")
        FileManager.default.createFile(atPath: path.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let duration: Double
        if timed {
            duration = 12.1
        } else {
            duration = try audio.map { try Self.writeRequests(for: $0, to: path, job: job) } ?? 0
        }
        let input = try FileHandle(forReadingFrom: path)
        defer { try? input.close() }
        process.standardInput = input

        try job.start(process)
        let timeout = DispatchWorkItem { job.cancel(timedOut: true) }
        DispatchQueue.global().asyncAfter(deadline: .now() + max(25, 15 + duration * 2), execute: timeout)
        defer { timeout.cancel(); job.finished() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timeout.cancel()
        if job.didTimeOut { throw PrototypeError.message("Local transcription timed out.") }
        try job.checkCancellation()

        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        if process.terminationStatus == 0 {
            if let failure = lines.last(where: { $0.hasPrefix("ERROR:") }) {
                throw PrototypeError.message("Conomo failed. " + failure.dropFirst("ERROR:".count))
            }
            if audio == nil, lines.contains("READY") { return nil }
            if let final = lines.last(where: { $0.hasPrefix("FINAL:") }) {
                let payload = Data(final.dropFirst("FINAL:".count).utf8)
                return try JSONDecoder().decode(Reply.self, from: payload)
            }
        }
        let detail = lines.last.map(String.init) ?? "Process exited with status \(process.terminationStatus)."
        throw PrototypeError.message("Conomo failed. \(detail)")
    }

    private static func writeRequests(for audio: URL, to path: URL, job: ConomoJob) throws -> Double {
        let file = try AVAudioFile(forReading: audio, commonFormat: .pcmFormatInt16, interleaved: false)
        guard file.processingFormat.sampleRate == 16_000, file.processingFormat.channelCount == 1,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16_000),
              let samples = buffer.int16ChannelData?[0] else {
            throw PrototypeError.message("Conomo requires a 16 kHz mono audio file.")
        }
        let output = try FileHandle(forWritingTo: path)
        defer { try? output.close() }
        try output.write(contentsOf: Data("{\"type\":\"start\"}\n".utf8))
        while file.framePosition < file.length {
            try job.checkCancellation()
            try file.read(into: buffer)
            guard buffer.frameLength > 0 else { break }
            let pcm = Data(bytes: samples, count: Int(buffer.frameLength) * MemoryLayout<Int16>.size)
            let request = "{\"type\":\"audio\",\"pcm16le\":\"\(pcm.base64EncodedString())\"}\n"
            try output.write(contentsOf: Data(request.utf8))
        }
        try output.write(contentsOf: Data("{\"type\":\"end\"}\n".utf8))
        return Double(file.length) / file.processingFormat.sampleRate
    }
}

func startMicrophone(at url: URL) throws -> AVAudioRecorder {
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 16_000,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsFloatKey: false
    ]
    let recorder = try AVAudioRecorder(url: url, settings: settings)
    guard recorder.prepareToRecord(), recorder.record() else {
        throw PrototypeError.message("The microphone could not start. Check the default input in Sound settings.")
    }
    return recorder
}

func ensureAudioRecorded(at url: URL) throws {
    let file = try AVAudioFile(forReading: url)
    guard file.length >= 1600, file.fileFormat.sampleRate == 16_000, file.fileFormat.channelCount == 1 else {
        throw PrototypeError.message("The microphone did not save usable 16 kHz audio. Try the spoken take again.")
    }
}

enum DictationTemporaryAudio {
    private static let prefix = "SilentDictation-"
    private static let files = FileManager.default

    static func makeDirectory(id: UUID) throws -> URL {
        let directory = files.temporaryDirectory.appendingPathComponent("\(prefix)\(getpid())_\(id)", isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false,
                                  attributes: [.posixPermissions: 0o700])
        return directory
    }

    static func removeOrphans() {
        guard let paths = try? files.contentsOfDirectory(at: files.temporaryDirectory,
                                                        includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        for path in paths where path.lastPathComponent.hasPrefix(prefix) {
            let parts = path.lastPathComponent.dropFirst(prefix.count).split(separator: "_")
            guard parts.count == 2, let pid = pid_t(parts[0]), pid > 0, pid != getpid(),
                  UUID(uuidString: String(parts[1])) != nil, kill(pid, 0) == -1, errno == ESRCH,
                  (try? path.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            try? files.removeItem(at: path)
        }
    }
}

struct AudioBounds {
    let first: Double
    let last: Double
    let continuous: Bool
}

protocol DictationAudio: AnyObject {
    var inputLevel: Double { get }
    func start(_ ready: @escaping (Double) -> Void, failed: @escaping (Error) -> Void)
    func stop(at cutoff: Double, keep: Bool, completion: @escaping (Result<AudioBounds, Error>) -> Void)
}

extension DictationAudio {
    var inputLevel: Double { 0 }
}

// Control runs on a dedicated queue. The tap copies only a bounded amount of PCM into RAM.
final class TimestampedMicrophone: DictationAudio {
    static let maximumDuration: Double = 300

    struct Chunk {
        let first: Double
        let frames: AVAudioPCMBuffer
    }

    private static let audioQueue = DispatchQueue(label: "SilentDictation.microphone", qos: .userInitiated)
    private let lock = NSLock()
    private var chunks = [Chunk]()
    private var stopped = false
    private var meterLevel = 0.0
    private var meterTime = 0.0

    var inputLevel: Double {
        let now = hostSeconds()
        return lock.withLock { !stopped && now - meterTime < 0.25 ? meterLevel : 0 }
    }
    private var routeChanged = false
    private var routeObserver: NSObjectProtocol?
    private var engine: AVAudioEngine?
    private let url: URL
    private let admitted: Double

    init(url: URL, admitted: Double) {
        self.url = url
        self.admitted = admitted
    }

    func start(_ ready: @escaping (Double) -> Void, failed: @escaping (Error) -> Void) {
        Self.audioQueue.async {
            guard !self.lock.withLock({ self.stopped }) else { return }
            let engine = AVAudioEngine()
            self.engine = engine
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0, format.floatChannelDataCompatible else {
                DispatchQueue.main.async { failed(PrototypeError.message("The system microphone has no usable input format.")) }
                return
            }
            input.installTap(onBus: 0, bufferSize: 512, format: format) { [weak self] buffer, time in
                guard let self, time.isHostTimeValid, buffer.frameLength > 0,
                      let samples = buffer.floatChannelData else { return }
                let first = AVAudioTime.seconds(forHostTime: time.hostTime)
                let rate = format.sampleRate
                guard first.isFinite, first < self.admitted + Self.maximumDuration else { return }
                let skip = Int(max(0, ceil((self.admitted - first) * rate)))
                let count = Int(buffer.frameLength) - skip
                guard count > 0, let mono = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
                      let copy = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(count)),
                      let channel = copy.floatChannelData?[0] else { return }
                copy.frameLength = AVAudioFrameCount(count)
                channel.update(from: samples[0].advanced(by: skip), count: count)
                var energy: Float = 0
                for index in stride(from: 0, to: count, by: 4) {
                    energy += channel[index] * channel[index]
                }
                let rms = sqrt(Double(energy) / Double((count + 3) / 4))
                let level = min(1, max(0, (20 * log10(max(rms, 0.00001)) + 48) / 30))
                let start = first + Double(skip) / rate
                let firstChunk = self.lock.withLock {
                    guard !self.stopped else { return false }
                    self.meterTime = start
                    self.meterLevel = max(level, self.meterLevel * 0.85)
                    let firstChunk = self.chunks.isEmpty
                    self.chunks.append(Chunk(first: start, frames: copy))
                    return firstChunk
                }
                if firstChunk { DispatchQueue.main.async { ready(start) } }
            }
            self.routeObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { self.routeChanged = true }
            }
            do { try engine.start() }
            catch { DispatchQueue.main.async { failed(error) } }
        }
    }

    func stop(at cutoff: Double, keep: Bool, completion: @escaping (Result<AudioBounds, Error>) -> Void) {
        lock.withLock { stopped = true }
        Self.audioQueue.async {
            if let routeObserver = self.routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
            self.routeObserver = nil
            self.engine?.stop()
            self.engine = nil
            let (chunks, routeChanged) = self.lock.withLock {
                let snapshot = (self.chunks, self.routeChanged)
                self.chunks.removeAll()
                return snapshot
            }
            let result = Result {
                guard keep else { throw CancellationError() }
                return try Self.encode(chunks, to: self.url, cutoff: cutoff, routeChanged: routeChanged)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    static func encode(_ chunks: [Chunk], to url: URL, cutoff: Double, routeChanged: Bool) throws -> AudioBounds {
        let capturedFrames = chunks.reduce(0) { $0 + Int($1.frames.frameLength) }
        guard capturedFrames > 0, let first = chunks.first, let output = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let converter = AVAudioConverter(from: first.frames.format, to: output),
              let input = AVAudioPCMBuffer(pcmFormat: first.frames.format,
                                           frameCapacity: AVAudioFrameCount(capturedFrames)),
              let destination = input.floatChannelData?[0] else {
            throw PrototypeError.message("No microphone frames arrived. Try holding Fn a little longer.")
        }
        let rate = input.format.sampleRate
        var total = 0
        var last = first.first
        var continuous = !routeChanged
        for chunk in chunks where chunk.first < cutoff {
            guard let samples = chunk.frames.floatChannelData?[0] else { continue }
            let count = min(Int(chunk.frames.frameLength), Int((cutoff - chunk.first) * rate),
                            Int(input.frameCapacity) - total)
            guard count > 0 else { continue }
            if total > 0 && abs(chunk.first - last) > 0.02 { continuous = false }
            destination.advanced(by: total).update(from: samples, count: count)
            total += count
            last = chunk.first + Double(count) / rate
        }
        guard total >= Int(rate / 10) else {
            throw PrototypeError.message("The microphone captured less than a tenth of a second. Try again.")
        }
        input.frameLength = AVAudioFrameCount(total)
        guard let converted = AVAudioPCMBuffer(pcmFormat: output,
                                               frameCapacity: AVAudioFrameCount(ceil(Double(total) * 16_000 / rate) + 256))
        else { throw PrototypeError.message("The audio conversion buffer could not be allocated.") }
        var pending = true
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, state in
            guard pending else { state.pointee = .endOfStream; return nil }
            pending = false
            state.pointee = .haveData
            return input
        }
        guard status != .error, converted.frameLength >= 1600 else {
            throw error ?? PrototypeError.message("Could not convert microphone audio to 16 kHz.")
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        try file.write(from: converted)
        return AudioBounds(first: first.first, last: last, continuous: continuous)
    }
}

private extension AVAudioFormat {
    var floatChannelDataCompatible: Bool { commonFormat == .pcmFormatFloat32 && !isInterleaved }
}

final class ConomoJob: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var canceled = false
    private var timedOut = false

    var didTimeOut: Bool { lock.withLock { timedOut } }

    func start(_ process: Process) throws {
        try lock.withLock {
            guard !canceled else { throw CancellationError() }
            try process.run()
            self.process = process
        }
    }

    func finished() { lock.withLock { process = nil } }

    func checkCancellation() throws {
        if lock.withLock({ canceled }) { throw CancellationError() }
    }

    func cancel(timedOut: Bool = false) {
        lock.withLock {
            guard !canceled else { return }
            canceled = true
            self.timedOut = timedOut
            if let process, process.isRunning {
                process.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [weak self] in
                    self?.lock.withLock {
                        guard let process = self?.process, process.isRunning else { return }
                        kill(process.processIdentifier, SIGKILL)
                    }
                }
            }
        }
    }
}

func transcribeDictation(_ url: URL, timed: Bool) async throws -> DictationTranscript {
    let job = ConomoJob()
    return try await withTaskCancellationHandler {
        try await Task.detached(priority: .userInitiated) {
            try ConomoRuntime.installed().dictation(url, timed: timed, job: job)
        }.value
    } onCancel: {
        job.cancel()
    }
}
