import AVFoundation
import Foundation

struct WhistleRuntime {
    let python: URL
    let weights: URL
    let script: URL

    static func installed() throws -> Self {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let state = home.appendingPathComponent("dev/memo-agent/state", isDirectory: true)
        let env = ProcessInfo.processInfo.environment
        let python = env["SILENT_DICTATION_WHISTLE_PYTHON"].map { URL(fileURLWithPath: $0) }
            ?? state.appendingPathComponent("cactus-runtime/bin/python")
        let weights = env["SILENT_DICTATION_WHISTLE_WEIGHTS"].map { URL(fileURLWithPath: $0) }
            ?? state.appendingPathComponent("models/whistle/whistle.cact")
        guard FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.isReadableFile(atPath: weights.path),
              let script = Bundle.main.url(forResource: "whistle", withExtension: "py") else {
            throw PrototypeError.message("Local Whistle runtime or weights could not be found.")
        }
        return Self(python: python, weights: weights, script: script)
    }

    func check() throws {
        let reply = try run(audio: nil)
        guard reply.ready == true else { throw PrototypeError.message("Whistle did not report ready.") }
    }

    func transcribe(_ audio: URL) throws -> String {
        try transcribeRaw(audio).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func transcribeRaw(_ audio: URL, job: WhistleJob? = nil) throws -> String {
        let reply = try run(audio: audio, job: job)
        guard let text = reply.text else { throw PrototypeError.message("Whistle returned no transcript field.") }
        return text
    }

    private struct Reply: Decodable {
        var ready: Bool?
        var text: String?
    }

    private func run(audio: URL?, job: WhistleJob? = nil) throws -> Reply {
        let process = Process()
        process.executableURL = python
        process.arguments = [script.path, weights.path] + (audio.map { [$0.path] } ?? [])
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        let running = job ?? WhistleJob()
        try running.start(process)
        let timeout = DispatchWorkItem { running.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 25, execute: timeout)
        defer { timeout.cancel(); running.finished() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try running.checkCancellation()
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        if process.terminationStatus == 0,
           let reply = lines.reversed().lazy.compactMap({ try? JSONDecoder().decode(Reply.self, from: Data($0.utf8)) }).first {
            return reply
        }
        let detail = lines.last.map(String.init) ?? "Process exited with status \(process.terminationStatus)."
        throw PrototypeError.message("Whistle failed. \(detail)")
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
    func start(_ ready: @escaping (Double) -> Void, failed: @escaping (Error) -> Void)
    func stop(at cutoff: Double, keep: Bool, completion: @escaping (Result<AudioBounds, Error>) -> Void)
}

// Control runs on a dedicated queue. The tap copies only a bounded amount of PCM into RAM.
final class TimestampedMicrophone: DictationAudio {
    struct Chunk {
        let first: Double
        let frames: AVAudioPCMBuffer
    }

    private static let audioQueue = DispatchQueue(label: "SilentDictation.microphone", qos: .userInitiated)
    private let lock = NSLock()
    private var chunks = [Chunk]()
    private var stopped = false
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
                guard first.isFinite, first < self.admitted + 12.1 else { return }
                let skip = Int(max(0, ceil((self.admitted - first) * rate)))
                let count = Int(buffer.frameLength) - skip
                guard count > 0, let mono = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
                      let copy = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(count)),
                      let channel = copy.floatChannelData?[0] else { return }
                copy.frameLength = AVAudioFrameCount(count)
                channel.update(from: samples[0].advanced(by: skip), count: count)
                let start = first + Double(skip) / rate
                let firstChunk = self.lock.withLock {
                    guard !self.stopped, self.chunks.count < 6_000 else { return false }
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
        guard let first = chunks.first, let output = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
              let converter = AVAudioConverter(from: first.frames.format, to: output),
              let input = AVAudioPCMBuffer(pcmFormat: first.frames.format,
                                           frameCapacity: AVAudioFrameCount(first.frames.format.sampleRate * 13)),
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

final class WhistleJob: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var canceled = false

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

    func cancel() {
        lock.withLock {
            guard !canceled else { return }
            canceled = true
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

func transcribeDictation(_ url: URL) async throws -> String {
    let job = WhistleJob()
    return try await withTaskCancellationHandler {
        try await Task.detached(priority: .userInitiated) {
            try WhistleRuntime.installed().transcribeRaw(url, job: job)
        }.value
    } onCancel: {
        job.cancel()
    }
}
