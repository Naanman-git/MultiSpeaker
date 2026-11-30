import AppKit
import Foundation

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var devices = AudioDevices.outputDevices()
    @Published private(set) var selected: [String] = []
    @Published private(set) var delays: [String: Double] = [:]
    @Published private(set) var wantsPlayback = false
    @Published private(set) var status = "Ready"
    @Published private(set) var diagnostics = ""
    @Published private(set) var isCalibrating = false
    @Published var volume = 0.8 {
        didSet {
            router.setVolume(Float(volume))
            defaults.set(volume, forKey: "volume")
        }
    }

    private let router = DualRouter()
    private let watcher = DeviceWatcher()
    private let defaults = UserDefaults.standard
    private var monitor: Task<Void, Never>?
    private var calibration: Task<Void, Never>?

    private var profiles: [String: [String: Double]] = [:]
    private var groupKey: String {
        selected.sorted().map { Data($0.utf8).base64EncodedString() }.joined(separator: ".")
    }

    init() {
        volume = defaults.object(forKey: "volume") as? Double ?? 0.8
        let legacy = ["uidA", "uidB"].compactMap { defaults.string(forKey: $0) }
        selected = defaults.stringArray(forKey: "selectedOutputs") ?? legacy
        delays = defaults.dictionary(forKey: "outputDelays") as? [String: Double] ?? [:]
        if let a = legacy.first, let b = legacy.last, a != b,
           defaults.object(forKey: "outputDelays") == nil,
           let offsets = defaults.dictionary(forKey: "offsets") as? [String: Double],
           let offset = offsets["\(a)|\(b)"] {
            delays = [a: max(0, offset), b: max(0, -offset)]
        }
        profiles = defaults.dictionary(forKey: "speakerGroupDelays") as? [String: [String: Double]] ?? [:]
        if let saved = profiles[groupKey] {
            delays = saved
        } else if selected.count >= 2 {
            profiles[groupKey] = delays.filter { selected.contains($0.key) }
            defaults.set(profiles, forKey: "speakerGroupDelays")
        }
        watcher.start { [weak self] in Task { @MainActor in self?.refresh() } }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.wantsPlayback else { return }
                self.calibration?.cancel()
                self.start()
            }
        }
    }

    func select(_ uid: String, enabled: Bool) {
        guard !wantsPlayback else { return }
        if enabled {
            guard !selected.contains(uid), selected.count < 8 else { return }
            selected.append(uid)
        } else {
            selected.removeAll { $0 == uid }
        }
        delays = profiles[groupKey] ?? [:]
        defaults.set(selected, forKey: "selectedOutputs")
    }

    func setDelay(_ delay: Double, for uid: String) {
        delays[uid] = min(300, max(0, delay))
        profiles[groupKey] = delays
        defaults.set(profiles, forKey: "speakerGroupDelays")
        if let index = selected.firstIndex(of: uid) {
            router.setDelay(ms: delays[uid] ?? 0, index: index)
        }
    }

    func toggle() {
        if wantsPlayback {
            wantsPlayback = false
            calibration?.cancel()
            monitor?.cancel()
            router.stop()
            diagnostics = ""
            status = "Stopped"
        } else {
            start()
        }
    }

    private func refresh() {
        devices = AudioDevices.outputDevices()
        guard wantsPlayback else { return }
        let available = Set(devices.map(\.uid))
        if !selected.allSatisfy(available.contains) {
            calibration?.cancel()
            monitor?.cancel()
            router.stop()
            diagnostics = ""
            status = "Waiting for selected speakers to reconnect"
        } else if !router.isRunning {
            start()
            if router.isRunning { status = "Reconnected. Use Auto-calibrate if the timing has changed." }
        }
    }

    private func start() {
        monitor?.cancel()
        router.stop()
        diagnostics = ""
        let available = Set(devices.map(\.uid))
        wantsPlayback = true
        guard selected.allSatisfy(available.contains) else {
            status = "Waiting for selected speakers to reconnect"
            return
        }
        do {
            try router.start(uids: selected, delays: selected.map { delays[$0] ?? 0 }, volume: Float(volume))
            status = "Playing on \(selected.count) outputs"
            monitor = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self else { return }
                    self.diagnostics = self.router.diagnostics()
                }
            }
        } catch {
            wantsPlayback = false
            status = error.localizedDescription
        }
    }

    func calibrate() {
        guard selected.count >= 2, router.isRunning, !isCalibrating, volume > 0 else { return }
        isCalibrating = true
        calibration = Task {
            defer { isCalibrating = false }
            do {
                let values = try await Calibrator.measureDelays(router: router, count: selected.count) { message in
                    Task { @MainActor in if self.isCalibrating { self.status = message } }
                }
                try Task.checkCancellation()
                for (uid, value) in zip(selected, values) { setDelay(value, for: uid) }
                status = "Speaker delays updated"
            } catch {
                if !Task.isCancelled {
                    if router.pulseTestRunning { toggle() }
                    status = error.localizedDescription
                }
            }
        }
    }
}
