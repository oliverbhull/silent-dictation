import AppKit
import AVFoundation

enum DictationMode: Equatable { case spoken, silent }

enum SilentChord: String, CaseIterable, Identifiable {
    case unassigned = "Unassigned"
    case controlOption = "Control + Option"
    case controlShift = "Control + Shift"
    case optionShift = "Option + Shift"
    case controlOptionShift = "Control + Option + Shift"
    var id: Self { self }
    var modifiers: Int {
        switch self {
        case .unassigned: return 0
        case .controlOption: return 3
        case .controlShift: return 5
        case .optionShift: return 6
        case .controlOptionShift: return 7
        }
    }
}

struct PhysicalKeys: Equatable {
    var fn = false
    var modifiers = 0

    static func read() -> Self {
        func down(_ code: CGKeyCode) -> Bool { CGEventSource.keyState(.hidSystemState, key: code) }
        var value = Self(fn: down(63))
        if down(59) || down(62) { value.modifiers |= 1 }
        if down(58) || down(61) { value.modifiers |= 2 }
        if down(56) || down(60) { value.modifiers |= 4 }
        if down(55) || down(54) { value.modifiers |= 8 }
        return value
    }
}

enum HoldEdge: Equatable {
    case down(DictationMode), up(DictationMode), cancel
}

struct HoldEdges {
    private var previous: PhysicalKeys
    private var active: DictationMode?
    private var armed: Bool
    let chord: SilentChord

    init(keys: PhysicalKeys, chord: SilentChord) {
        previous = keys
        armed = !keys.fn && keys.modifiers == 0
        self.chord = chord
    }

    mutating func sample(_ keys: PhysicalKeys) -> HoldEdge? {
        defer {
            previous = keys
            if !keys.fn && keys.modifiers == 0 { armed = true }
        }
        if let active {
            if active == .spoken ? !keys.fn : keys.modifiers & chord.modifiers != chord.modifiers {
                self.active = nil
                armed = false
                return .up(active)
            }
            return nil
        }
        guard armed else { return nil }
        if keys.fn && !previous.fn && keys.modifiers == 0 {
            active = .spoken
            return .down(.spoken)
        }
        if chord != .unassigned && !keys.fn && keys.modifiers == chord.modifiers &&
            previous.modifiers != chord.modifiers {
            active = .silent
            return .down(.silent)
        }
        return nil
    }

    mutating func escape(_ keys: PhysicalKeys) {
        self = Self(keys: keys, chord: chord)
    }
}

func hostSeconds() -> Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }

// All physical edges and listen-only Escape notifications are reduced on one serial queue.
final class ShortcutMonitor {
    enum Readiness: String {
        case paused = "Global shortcuts paused"
        case permission = "Input Monitoring required"
        case unavailable = "Keyboard monitor unavailable"
        case ready = "Global shortcuts active"
    }

    private let queue = DispatchQueue(label: "SilentDictation.shortcuts", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var tracker = HoldEdges(keys: .init(), chord: .unassigned)
    private var chord = SilentChord.unassigned
    private var ready: Readiness = .paused
    private var permissionCheck = 0
    private let edge: (HoldEdge, Double) -> Void
    private let status: (Readiness) -> Void
    private let ignoreEscape: () -> Bool

    init(edge: @escaping (HoldEdge, Double) -> Void, status: @escaping (Readiness) -> Void,
         ignoreEscape: @escaping () -> Bool) {
        self.edge = edge
        self.status = status
        self.ignoreEscape = ignoreEscape
    }

    func configure(enabled: Bool, chord: SilentChord) {
        queue.async {
            self.removeTap()
            self.timer?.cancel()
            self.timer = nil
            self.chord = chord
            self.tracker = HoldEdges(keys: PhysicalKeys.read(), chord: chord)
            guard enabled else { self.publish(.paused); return }
            self.connect()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(1), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            timer.resume()
        }
    }

    private func publish(_ value: Readiness) {
        ready = value
        DispatchQueue.main.async { self.status(value) }
    }

    private func emit(_ value: HoldEdge) {
        let time = hostSeconds()
        DispatchQueue.main.async { self.edge(value, time) }
    }

    private func tick() {
        permissionCheck += 1
        if permissionCheck >= (ready == .ready ? 250 : 500) {
            permissionCheck = 0
            if !CGPreflightListenEventAccess() {
                if ready == .ready { emit(.cancel) }
                removeTap()
                if ready != .permission { publish(.permission) }
            } else if ready != .ready {
                connect()
            }
        }
        guard ready == .ready, let edge = tracker.sample(PhysicalKeys.read()) else { return }
        emit(edge)
    }

    private func connect() {
        guard CGPreflightListenEventAccess() else { publish(.permission); return }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                          options: .listenOnly, eventsOfInterest: 1 << CGEventType.keyDown.rawValue,
                                          callback: { _, type, event, userInfo in
            if let userInfo {
                let monitor = Unmanaged<ShortcutMonitor>.fromOpaque(userInfo).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    monitor.cancelFromTap(reconnect: true)
                } else if type == .keyDown && event.getIntegerValueField(.keyboardEventKeycode) == 53 &&
                            event.getIntegerValueField(.keyboardEventAutorepeat) == 0 && !monitor.ignoreEscape() {
                    monitor.cancelFromTap(reconnect: false)
                }
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()),
              let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { publish(.unavailable); return }
        self.tap = tap
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        tracker = HoldEdges(keys: PhysicalKeys.read(), chord: chord)
        publish(.ready)
    }

    private func cancelFromTap(reconnect: Bool) {
        queue.async {
            guard self.ready == .ready else { return }
            self.tracker.escape(PhysicalKeys.read())
            self.emit(.cancel)
            if reconnect {
                self.removeTap()
                self.connect()
            }
        }
    }

    private func removeTap() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        source = nil
        tap = nil
    }
}

@MainActor
final class CaptureOwnership: ObservableObject {
    enum Owner { case workspace, global }
    @Published private(set) var active: UUID?
    private(set) var owner: Owner?

    func acquire(_ owner: Owner) -> UUID? {
        guard active == nil else { return nil }
        let id = UUID()
        self.owner = owner
        active = id
        return id
    }

    func release(_ id: UUID) {
        guard active == id else { return }
        owner = nil
        active = nil
    }
}
