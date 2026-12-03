import CoreMotion
import Foundation

struct MotionAttitude: Codable {
    let x: Double
    let y: Double
    let z: Double
    let w: Double
}

struct MotionSample: Codable {
    let timestamp: Double
    let rotationX: Double
    let rotationY: Double
    let rotationZ: Double
    let accelerationX: Double
    let accelerationY: Double
    let accelerationZ: Double
    var attitude: MotionAttitude? = nil
    var values: [Double] {
        [rotationX, rotationY, rotationZ, accelerationX, accelerationY, accelerationZ]
    }

    static func rate(_ samples: [Self]) -> Double? {
        guard samples.count >= 2, let first = samples.first, let last = samples.last,
              last.timestamp > first.timestamp else { return nil }
        return Double(samples.count - 1) / (last.timestamp - first.timestamp)
    }
}

struct MotionStream: Codable, Equatable {
    let generation: UUID
    let side: Int
}

struct MotionWindow: Codable {
    let stream: MotionStream
    let samples: [MotionSample]
    let observedHz: Double
    let deliveryDelay: Double
    let start: Double
    let end: Double

    static func validated(stream: MotionStream, samples: [MotionSample], start: Double, end: Double,
                          deliveryDelay: Double) -> Self? {
        guard start.isFinite, end.isFinite, (0.12...12.1).contains(end - start),
              abs(deliveryDelay) <= 0.25,
              let before = samples.last(where: { $0.timestamp <= start }),
              let after = samples.first(where: { $0.timestamp >= end }),
              start - before.timestamp <= 0.1, after.timestamp - end <= 0.1 else { return nil }
        let window = samples.filter { $0.timestamp >= start && $0.timestamp <= end }
        guard window.count >= 5, let rate = MotionSample.rate(window), rate >= 15,
              zip(window, window.dropFirst()).allSatisfy({ $0.timestamp < $1.timestamp }),
              zip(window, window.dropFirst()).allSatisfy({ $1.timestamp - $0.timestamp <= 0.15 }) else { return nil }
        return Self(stream: stream, samples: window, observedHz: rate, deliveryDelay: deliveryDelay,
                    start: start, end: end)
    }
}

enum MotionState: Equatable {
    case checking
    case unavailable
    case permissionDenied
    case waiting
    case interrupted(String)
    case streaming(Double)

    var rate: Double? {
        if case let .streaming(rate) = self { return rate }
        return nil
    }

    var title: String {
        switch self {
        case .checking: return "Checking AirPods motion…"
        case .unavailable: return "AirPods motion unavailable"
        case .permissionDenied: return "Motion permission is off"
        case .waiting: return "Waiting for motion samples"
        case .interrupted: return "Motion stream interrupted"
        case let .streaming(rate): return String(format: "AirPods streaming · %.1f Hz observed", rate)
        }
    }

    var detail: String {
        switch self {
        case .checking: return "Checking the headphone motion sensor."
        case .unavailable: return "Wear your AirPods and connect them to this Mac in Control Center."
        case .permissionDenied: return "Allow Silent Dictation in System Settings → Privacy & Security → Motion & Fitness."
        case .waiting: return "Keep your AirPods in your ears and select them as sound output if samples do not arrive."
        case let .interrupted(reason): return reason
        case .streaming: return "Rotation rate and user acceleration"
        }
    }
}

// The Core Motion callback, timer, and recording controls all run on the main queue.
final class MotionFeed: NSObject, CMHeadphoneMotionManagerDelegate {
    static let displaySeconds: Double = 3

    enum Consumer: Hashable { case workspace, global, probe }
    private var consumers = Set<Consumer>()
    private var suspended = false
    private var generation = UUID()
    private var side: Int?
    private(set) var deliveryDelay: Double?
    private var callbackGeneration = UUID()
    var onDiscontinuity: (() -> Void)?
    var onGlobalState: ((MotionState) -> Void)?

    var readyStream: MotionStream? {
        guard state.rate != nil, let side, let lastArrival, hostSeconds() - lastArrival < 0.25 else { return nil }
        return MotionStream(generation: generation, side: side)
    }

    func window(_ stream: MotionStream, start: Double, end: Double) -> MotionWindow? {
        guard let side, stream == MotionStream(generation: generation, side: side) else { return nil }
        return MotionWindow.validated(stream: stream, samples: recentSamples, start: start,
                                      end: end, deliveryDelay: deliveryDelay ?? .infinity)
    }

    private let manager: CMHeadphoneMotionManager?

    init(manager: CMHeadphoneMotionManager? = CMHeadphoneMotionManager()) {
        self.manager = manager
        super.init()
        manager?.delegate = self
    }

    func headphoneMotionManagerDidDisconnect(_ manager: CMHeadphoneMotionManager) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.suspended, !self.consumers.isEmpty else { return }
            self.manager?.stopDeviceMotionUpdates()
            self.callbackGeneration = UUID()
            self.resetStream()
            self.publish(.waiting)
        }
    }
    private var timer: Timer?
    private var recentSamples: [MotionSample] = []
    private var lastArrival: TimeInterval?
    private var startedAt: TimeInterval = 0
    private var lastError: String?
    private(set) var samplesReceived = 0
    private(set) var lastSample: MotionSample?
    private(set) var state: MotionState = .checking
    var onState: ((MotionState) -> Void)?
    var onSample: ((MotionSample) -> Void)?

    func displaySamples() -> [MotionSample] {
        guard state.rate != nil, let lastArrival,
              hostSeconds() - lastArrival < 0.75 else { return [] }
        guard let last = recentSamples.last else { return [] }
        return recentSamples.filter { last.timestamp - $0.timestamp <= Self.displaySeconds }
    }

    func setNeeded(_ consumer: Consumer, _ needed: Bool) {
        if needed { consumers.insert(consumer) } else { consumers.remove(consumer) }
        reconcile()
    }

    func setSuspended(_ value: Bool) {
        suspended = value
        reconcile()
    }

    private func reconcile() {
        if consumers.isEmpty || suspended {
            timer?.invalidate()
            timer = nil
            manager?.stopDeviceMotionUpdates()
            manager?.stopConnectionStatusUpdates()
            callbackGeneration = UUID()
            resetStream()
            publish(.checking)
        } else {
            start()
        }
    }

    private func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.check()
        }
        check()
    }

    func retry() {
        guard !consumers.isEmpty, !suspended else { return }
        manager?.stopDeviceMotionUpdates()
        resetStream()
        check()
    }

    private func resetStream() {
        if side != nil { onDiscontinuity?() }
        side = nil
        deliveryDelay = nil
        generation = UUID()
        recentSamples.removeAll(keepingCapacity: true)
        lastArrival = nil
        lastError = nil
    }

    private func publish(_ current: MotionState) {
        guard current != state else { return }
        state = current
        onState?(current)
        onGlobalState?(current)
    }

    private func check() {
        guard let manager else { return }
        guard Bundle.main.object(forInfoDictionaryKey: "NSMotionUsageDescription") != nil else {
            publish(.interrupted("Run the packaged app to grant Motion & Fitness access."))
            return
        }
        let authorization = CMHeadphoneMotionManager.authorizationStatus()
        guard authorization != .denied, authorization != .restricted else {
            if manager.isDeviceMotionActive { manager.stopDeviceMotionUpdates(); callbackGeneration = UUID() }
            resetStream()
            publish(.permissionDenied)
            return
        }
        if !manager.isConnectionStatusActive { manager.startConnectionStatusUpdates() }
        guard manager.isDeviceMotionAvailable else {
            if manager.isDeviceMotionActive { manager.stopDeviceMotionUpdates(); callbackGeneration = UUID() }
            resetStream()
            publish(.unavailable)
            return
        }
        let now = hostSeconds()
        if !manager.isDeviceMotionActive || now - (lastArrival ?? startedAt) > 6 {
            manager.stopDeviceMotionUpdates()
            resetStream()
            startedAt = now
            callbackGeneration = UUID()
            let callbackID = callbackGeneration
            manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, error in
                guard let self, self.callbackGeneration == callbackID else { return }
                self.receive(motion, error: error)
            }
        }

        updateStreamingState(now: now)
    }

    func updateStreamingState(now: Double) {
        if let lastArrival, now - lastArrival < 1.5, let last = recentSamples.last,
           let index = recentSamples.firstIndex(where: { last.timestamp - $0.timestamp <= 2 }),
           last.timestamp - recentSamples[index].timestamp >= 0.35 {
            let rate = Double(recentSamples.count - 1 - index) / (last.timestamp - recentSamples[index].timestamp)
            publish(.streaming((rate * 10).rounded() / 10))
        } else if let lastError {
            publish(.interrupted(lastError))
        } else {
            publish(.waiting)
        }
    }

    private func receive(_ motion: CMDeviceMotion?, error: Error?) {
        if let error {
            resetStream()
            lastError = error.localizedDescription
            publish(.interrupted(lastError ?? "Motion error"))
        }
        guard let motion else { return }
        let rotation = motion.rotationRate
        let acceleration = motion.userAcceleration
        let attitude = motion.attitude.quaternion
        let sample = MotionSample(timestamp: motion.timestamp, rotationX: rotation.x, rotationY: rotation.y,
                                  rotationZ: rotation.z, accelerationX: acceleration.x,
                                  accelerationY: acceleration.y, accelerationZ: acceleration.z,
                                  attitude: MotionAttitude(x: attitude.x, y: attitude.y, z: attitude.z, w: attitude.w))
        ingest(sample, location: motion.sensorLocation.rawValue, now: hostSeconds())
    }

    func ingest(_ sample: MotionSample, location: Int, now: Double) {
        guard sample.timestamp.isFinite, sample.values.allSatisfy(\.isFinite) else { return }
        let observedDelay = now - sample.timestamp
        if let last = recentSamples.last,
           side != location || sample.timestamp <= last.timestamp || sample.timestamp - last.timestamp > 0.25 ||
           abs((deliveryDelay ?? observedDelay) - observedDelay) > 0.25 {
            resetStream()
            publish(.waiting)
        }
        side = location
        deliveryDelay = 0.95 * (deliveryDelay ?? observedDelay) + 0.05 * observedDelay
        lastArrival = now
        lastError = nil
        recentSamples.append(sample)
        let cutoff = sample.timestamp - 14
        if let firstRecent = recentSamples.firstIndex(where: { $0.timestamp >= cutoff }), firstRecent > 0 {
            recentSamples.removeFirst(firstRecent)
        }
        if recentSamples.count > 3_000 { recentSamples.removeFirst(recentSamples.count - 3_000) }
        samplesReceived += 1
        lastSample = sample
        onSample?(sample)
    }

    deinit {
        timer?.invalidate()
        manager?.stopDeviceMotionUpdates()
        manager?.stopConnectionStatusUpdates()
    }
}

func runMotionProbe(seconds: Double = 8) {
    let feed = MotionFeed()
    feed.setNeeded(.probe, true)
    let end = Date().addingTimeInterval(seconds)
    while Date() < end, feed.state.rate == nil {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }
    print(feed.state.title)
    print(feed.state.detail)
    print("Core Motion callbacks with valid samples: \(feed.samplesReceived)")
    if let delay = feed.deliveryDelay {
        print(String(format: "Motion delivery delay on host clock: %.1f ms", delay * 1_000))
    }
    if let sample = feed.lastSample, let json = try? JSONEncoder().encode(sample) {
        print(String(decoding: json, as: UTF8.self))
    }
}
