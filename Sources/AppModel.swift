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

    let wifi = WiFiHost()
    private let router = DualRouter()

    func startWiFi() {
        guard !isCalibrating, router.isRunning else { return }
        wifi.start(router: router)
    }

    func stopWiFi() { wifi.stop(router: router) }
    private let watcher = DeviceWatcher()
    private let defaults = UserDefaults.standard
    @Published private(set) var latencyLog: [String] = []
    private var lastLatency: [String: String] = [:]
    private var playbackStarted = Date()
    private var recovery: Task<Void, Never>?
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
                self.scheduleRecovery()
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
            recovery?.cancel()
            recovery = nil
            calibration?.cancel()
            monitor?.cancel()
            stopWiFi()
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
            recovery?.cancel()
            recovery = nil
            calibration?.cancel()
            monitor?.cancel()
            stopWiFi()
            router.stop()
            diagnostics = ""
            status = "Waiting for selected speakers to reconnect"
        } else if !router.isRunning {
            scheduleRecovery()
        }
    }

    private func scheduleRecovery() {
        guard recovery == nil else { return }
        stopWiFi()
        monitor?.cancel()
        router.stop()
        diagnostics = ""
        status = "Waiting for speakers to settle"
        recovery = Task { [weak self] in
            for attempt in 1...3 {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard let self, self.wantsPlayback else { return }
                self.start(recovering: attempt < 3)
                if self.router.isRunning || !self.wantsPlayback { break }
            }
            self?.recovery = nil
        }
    }

    private func recordLatency(mark: String? = nil) {
        let outputs = AudioDevices.outputDevices()
        for uid in selected {
            guard let device = outputs.first(where: { $0.uid == uid }) else { continue }
            let reading = String(format: "%.0f Hz, %.1f ms reported", device.sampleRate, device.reportedLatencyMs)
            guard mark != nil || lastLatency[uid] != reading else { continue }
            lastLatency[uid] = reading
            let time = Date().timeIntervalSince(playbackStarted)
            latencyLog.append(String(format: "+%.1fs", time) + " · " + (mark.map { $0 + " · " } ?? "") + device.name + " · " + reading)
        }
        if latencyLog.count > 50 { latencyLog.removeFirst(latencyLog.count - 50) }
    }

    func markSlip() {
        guard router.isRunning else { return }
        recordLatency(mark: "Slip")
    }

    private func start(recovering: Bool = false) {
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
            playbackStarted = Date()
            latencyLog = []
            lastLatency = [:]
            recordLatency(mark: "Start")
            status = "Playing on \(selected.count) outputs"
            monitor = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self else { return }
                    self.diagnostics = self.router.diagnostics()
                    self.recordLatency()
                }
            }
        } catch {
            wantsPlayback = recovering
            status = recovering ? "Retrying speaker connection…" : error.localizedDescription
        }
    }

    func calibrate() {
        guard wifi.code == nil, selected.count >= 2, router.isRunning, !isCalibrating, volume > 0 else { return }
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
