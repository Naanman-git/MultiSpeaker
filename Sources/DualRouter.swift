//  DualRouter.swift
//  Builds: system-audio tap  ->  aggregate device (speaker A + speaker B + tap)  ->  C IOProc.
//  Requires macOS 14.2+ (Core Audio process taps).

import AudioToolbox
import CoreAudio
import Foundation

enum RouterError: LocalizedError {
    case deviceMissing(String)
    case unsupportedLayout
    case channelLayout(Int, Int, Bool)
    case noProcessObject
    case tap(OSStatus)
    case aggregate(OSStatus)
    case io(OSStatus)
    case engine

    var errorDescription: String? {
        switch self {
        case .deviceMissing(let which): return "\(which) isn't connected."
        case .unsupportedLayout: return "Choose 1–8 compatible stereo outputs. Independent stereo output channels and a dedicated stereo tap input are required."
        case .channelLayout(let input, let output, let ordered): return "Core Audio layout: \(input) input, \(output) output channels, speaker order \(ordered ? "verified" : "unverified")."
        case .noProcessObject:
            return "Couldn't register this app with Core Audio. Capture was not started because it would feed back into itself."
        case .tap(let s):
            return "Couldn't create the system-audio tap (error \(s)). Needs macOS 14.2+ and permission under System Settings → Privacy & Security → Screen & System Audio Recording."
        case .aggregate(let s): return "Couldn't combine the selected speakers into one output (error \(s))."
        case .io(let s): return "Couldn't start audio (error \(s))."
        case .engine: return "Couldn't allocate the audio engine."
        }
    }
}

final class DualRouter {
    private let unknown = AudioObjectID(kAudioObjectUnknown)
    private var engine: OpaquePointer?          // DSEngine*
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?

    private(set) var isRunning = false
    private(set) var sampleRate: Double = 48000

    // MARK: Start / stop

    func start(uids: [String], delays: [Double], volume: Float) throws {
        stop()
        let devices = try uids.map { uid in
            guard let id = AudioDevices.deviceID(forUID: uid) else { throw RouterError.deviceMissing(uid) }
            return id
        }
        guard let first = devices.first, (1...8).contains(devices.count),
              devices.allSatisfy({ ds_channels($0, kAudioObjectPropertyScopeOutput) == 2 }) else { throw RouterError.unsupportedLayout }
        do {
            let clockIndex = devices.firstIndex {
                AudioDevices.uint32Property($0, kAudioDevicePropertyTransportType) == kAudioDeviceTransportTypeBuiltIn
            } ?? devices.firstIndex {
                guard let transport = AudioDevices.uint32Property($0, kAudioDevicePropertyTransportType) else { return false }
                return [kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypePCI,
                        kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort].contains(transport)
            } ?? 0
            try build(uids: uids, deviceA: first, clockIndex: clockIndex)
            for (index, delay) in delays.enumerated() { setDelay(ms: delay, index: index) }
            setVolume(volume)
            let result = AudioDeviceStart(aggregateID, procID)
            guard result == noErr else { throw RouterError.io(result) }
            isRunning = true
        } catch {
            stop()
            throw error
        }
    }

    private func build(uids: [String], deviceA: AudioDeviceID, clockIndex: Int) throws {
        // 1. Exclude our own process from the tap, otherwise our output would be captured again (feedback).
        guard let me = processObject(forPID: getpid()) ?? bootstrapProcessObject(using: deviceA) else {
            throw RouterError.noProcessObject
        }

        // 2. System-wide stereo tap. `.muted` silences the original path, so you only hear our output.
        let tapDesc = CATapDescription(stereoGlobalTapButExcludeProcesses: [me])
        tapDesc.name = "DualSpeaker Tap"
        tapDesc.isPrivate = true
        tapDesc.muteBehavior = .mutedWhenTapped
        var tap = unknown
        let tapStatus = AudioHardwareCreateProcessTap(tapDesc, &tap)
        guard tapStatus == noErr else { throw RouterError.tap(tapStatus) }
        tapID = tap
        guard let tapUID = AudioDevices.stringProperty(tap, kAudioTapPropertyUID) else { throw RouterError.tap(-1) }

        // 3. Aggregate device with drift correction on non-reference speakers and the tap as input.
        var description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "DualSpeaker Output",
            kAudioAggregateDeviceUIDKey: "com.local.dualspeaker." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: uids[clockIndex],
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: uids.enumerated().map { index, uid -> [String: Any] in
                [kAudioSubDeviceUIDKey: uid, kAudioSubDeviceDriftCompensationKey: index != clockIndex]
            },
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: tapUID, kAudioSubTapDriftCompensationKey: true],
            ],
        ]
        var agg = unknown
        for stacked in [false, true] {
            description[kAudioAggregateDeviceIsStackedKey] = stacked
            let result = AudioHardwareCreateAggregateDevice(description as CFDictionary, &agg)
            guard result == noErr else { throw RouterError.aggregate(result) }
            aggregateID = agg
            let input = ds_channels(agg, kAudioObjectPropertyScopeInput)
            let output = ds_channels(agg, kAudioObjectPropertyScopeOutput)
            let ordered = ds_order_matches(agg, uids as CFArray)
            if input == 2 && Int(output) == 2 * uids.count && ordered { break }
            if stacked { throw RouterError.channelLayout(Int(input), Int(output), ordered) }
            AudioHardwareDestroyAggregateDevice(agg)
            aggregateID = unknown
            agg = unknown
        }
        guard let rate = AudioDevices.sampleRate(agg), rate > 0, rate.isFinite else { throw RouterError.unsupportedLayout }
        sampleRate = rate

        // 4. Real-time engine + IOProc.
        guard let e = ds_create(sampleRate, Int32(uids.count)) else { throw RouterError.engine }
        engine = e
        var proc: AudioDeviceIOProcID?
        let procStatus = ds_register_io(agg, e, &proc)
        guard procStatus == noErr, let p = proc else { throw RouterError.io(procStatus) }
        procID = p

    }

    func stop() {
        localDelays.removeAll()
        wifiLeadMs = 0
        if let p = procID, aggregateID != unknown {
            AudioDeviceStop(aggregateID, p)
            AudioDeviceDestroyIOProcID(aggregateID, p)
        }
        procID = nil
        if aggregateID != unknown { AudioHardwareDestroyAggregateDevice(aggregateID); aggregateID = unknown }
        if tapID != unknown { AudioHardwareDestroyProcessTap(tapID); tapID = unknown }
        if let e = engine { ds_destroy(e); engine = nil }
        isRunning = false
    }

    deinit { stop() }

    // MARK: Live controls

    private var wifiLeadMs = 0.0
    private var localDelays: [Int: Double] = [:]

    func setDelay(ms: Double, index: Int) {
        guard let engine else { return }
        localDelays[index] = ms
        ds_set_delay_frames(engine, Int32(index), Int32(((ms + wifiLeadMs) * sampleRate / 1000).rounded()))
    }

    private(set) var wifiGain: Float = 1

    func enableWiFiCapture(_ enabled: Bool) -> Bool {
        guard let engine else { return false }
        guard !enabled || sampleRate <= 96_000 else { return false }
        wifiLeadMs = enabled ? Double(WiFiWire.leadNs) / 1_000_000 : 0
        for (index, delay) in Array(localDelays) { setDelay(ms: delay, index: index) }
        ds_ring_enable(engine, enabled)
        return true
    }

    func popWiFiAudio(into samples: inout [Float], time: inout UInt64) -> Int {
        guard let engine else { return 0 }
        let maxFrames = Int32(samples.count / 2)
        return Int(ds_ring_pop(engine, &samples, maxFrames, &time))
    }

    func setVolume(_ v: Float) {
        guard let e = engine else { return }
        wifiGain = v * v
        ds_set_gain(e, wifiGain) // squared for a more natural-feeling slider
    }

    // MARK: Calibration hooks

    func startPulseTest(pairs: Int, gapSeconds: Double) {
        guard let e = engine else { return }
        ds_start_pulse_test(e, Int32(pairs), gapSeconds)
    }

    var pulseTestRunning: Bool {
        guard let e = engine else { return false }
        return ds_pulse_test_running(e)
    }

    func diagnostics() -> String {
        guard let e = engine else { return "Not running" }
        var inCh: Int32 = 0, outCh: Int32 = 0, bufs: Int32 = 0
        var calls: UInt64 = 0
        ds_get_diagnostics(e, &inCh, &outCh, &bufs, &calls)
        return "\(Int(sampleRate)) Hz · tap in: \(inCh) ch · out: \(outCh) ch in \(bufs) buffers · callbacks: \(calls) · captured peak: \(String(format: "%.5f", ds_input_peak(e)))"
    }

    // MARK: Process-object helpers

    private func processObject(forPID pid: pid_t) -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var pidValue = pid
        var object = unknown
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr,
                                                UInt32(MemoryLayout<pid_t>.size), &pidValue, &size, &object)
        return (status == noErr && object != unknown) ? object : nil
    }

    /// A process only appears to Core Audio once it does audio I/O. Briefly run silent I/O on a speaker so it does.
    private func bootstrapProcessObject(using device: AudioDeviceID) -> AudioObjectID? {
        var proc: AudioDeviceIOProcID?
        guard ds_register_io(device, nil, &proc) == noErr, let p = proc else { return nil }
        defer { AudioDeviceStop(device, p); AudioDeviceDestroyIOProcID(device, p) }
        guard AudioDeviceStart(device, p) == noErr else { return nil }
        for _ in 0..<20 {
            if let object = processObject(forPID: getpid()) { return object }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return nil
    }
}
