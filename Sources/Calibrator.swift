//  Calibrator.swift
//  Measures how much later speaker B sounds than speaker A, using the Mac's own microphone.
//  The router plays chirps A,B,A,B,A,B (1 s apart); we find each chirp in the recording with a
//  matched filter and compare the spacing to the known 1 s. Any difference = latency difference.

import Accelerate
import AVFoundation
import CoreAudio
import Foundation

enum CalibrationError: LocalizedError {
    case micDenied
    case micUnavailable
    case notHeard(String)
    case inconsistent(Double)

    var errorDescription: String? {
        switch self {
        case .micDenied: return "Microphone access is needed for calibration (System Settings → Privacy & Security → Microphone)."
        case .micUnavailable: return "Couldn't open the Mac's built-in microphone."
        case .notHeard(let why): return "Didn't hear all the test clicks. \(why)"
        case .inconsistent(let spread):
            return String(format: "Measurements disagreed by %.0f ms. Reduce background noise and try again.", spread * 1000)
        }
    }
}

final class MicRecorder: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var samples: [Float] = []
    private(set) var sampleRate: Double = 48000

    func start() throws {
        let input = engine.inputNode
        guard let mic = AudioDevices.builtInInputID(), let unit = input.audioUnit else { throw CalibrationError.micUnavailable }
        do {
            var id = mic
            guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                 &id, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr else { throw CalibrationError.micUnavailable }
        }
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else { throw CalibrationError.micUnavailable }
        sampleRate = format.sampleRate
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            guard let self, let data = buffer.floatChannelData else { return }
            let chunk = Array(UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
            self.lock.lock(); self.samples.append(contentsOf: chunk); self.lock.unlock()
        }
        try engine.start()
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    func snapshot() -> [Float] {
        lock.lock(); defer { lock.unlock() }
        return samples
    }
}

enum Calibrator {
    static let pairs = 3
    static let gap = 1.0

    /// Returns offset in ms. Positive: speaker B is later, so delay A. Negative: delay B.
    @MainActor static func measureDelays(router: DualRouter, count: Int, progress: @escaping @Sendable (String) -> Void) async throws -> [Double] {
        guard await AVCaptureDevice.requestAccess(for: .audio) else { throw CalibrationError.micDenied }

        let recorder = MicRecorder()
        try recorder.start()
        defer { recorder.stop() }

        progress("Playing test chirps…")
        try await Task.sleep(nanoseconds: 300_000_000)
        router.startPulseTest(pairs: pairs, gapSeconds: gap)
        try await Task.sleep(nanoseconds: 200_000_000)
        let deadline = ContinuousClock.now.advanced(by: .seconds(pairs * count + 3))
        while router.pulseTestRunning {
            guard ContinuousClock.now < deadline else { throw CalibrationError.notHeard("Speaker playback timed out.") }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        try await Task.sleep(nanoseconds: 1_200_000_000) // let the Bluetooth tail arrive

        progress("Analyzing…")
        let samples = recorder.snapshot(), rate = recorder.sampleRate
        return try await Task.detached { try analyze(samples, rate: rate, count: count) }.value
    }

    static func analyze(_ x: [Float], rate: Double, count: Int) throws -> [Double] {
        var template = [Float](repeating: 0, count: Int(rate * 0.02))
        let m = Int(ds_pulse_template(&template, Int32(template.count), rate))
        guard m > 0, x.count > m + Int(rate * 2) else { throw CalibrationError.notHeard("Recording was too short.") }

        // Matched filter (cross-correlation with the known chirp).
        let outLen = x.count - m + 1
        var corr = [Float](repeating: 0, count: outLen)
        vDSP_conv(x, 1, template, 1, &corr, 1, vDSP_Length(outLen), vDSP_Length(m))
        var env = corr.map { abs($0) }
        let noise = max(env.sorted()[env.count / 2], 1e-9)

        // Pick the strongest peaks, with a ±0.4 s exclusion zone around each.
        var peaks: [(idx: Int, value: Float)] = []
        let exclusion = Int(rate * 0.4)
        for _ in 0..<(pairs * count) {
            var maxValue: Float = 0
            var maxIndex: vDSP_Length = 0
            vDSP_maxvi(env, 1, &maxValue, &maxIndex, vDSP_Length(env.count))
            if maxValue < noise * 12 { break }
            // A reflection can be louder than the direct arrival. Look back
            // up to 50 ms for the first distinct, high-confidence local peak.
            let strongestIndex = Int(maxIndex)
            let threshold = max(noise * 16, maxValue * 0.28)
            let start = max(1, strongestIndex - Int(rate * 0.050))
            var arrival = strongestIndex
            if start < strongestIndex {
                for i in start..<strongestIndex where env[i] >= threshold &&
                    env[i] >= env[i - 1] && env[i] > env[i + 1] {
                    arrival = i
                    break
                }
            }
            peaks.append((arrival, maxValue))
            let lo = max(0, Int(maxIndex) - exclusion), hi = min(env.count, Int(maxIndex) + exclusion)
            for i in lo..<hi { env[i] = 0 }
        }
        guard peaks.count == pairs * count else {
            throw CalibrationError.notHeard("Heard \(peaks.count) of \(pairs * count). Raise the speaker volume and keep the room quiet.")
        }
        let strongest = peaks.map(\.value).max() ?? 1
        if let weakest = peaks.map(\.value).min(), weakest < strongest * 0.15 {
            throw CalibrationError.notHeard("One speaker was much quieter than the other (or there was noise).")
        }

        let times = peaks.sorted { $0.idx < $1.idx }.map { Double($0.idx) / rate }
        let relative = (0..<count).map { speaker in
            (0..<pairs).map { cycle in
                let base = cycle * count
                return times[base + speaker] - times[base] - Double(speaker) * gap
            }.sorted()
        }
        for values in relative {
            let spread = values[pairs - 1] - values[0]
            if spread > 0.004 { throw CalibrationError.inconsistent(spread) }
        }
        let latencies = relative.map { $0[pairs / 2] }
        let latest = latencies.max() ?? 0
        guard latest - (latencies.min() ?? 0) <= 0.300 else {
            throw CalibrationError.notHeard("The delay is outside the 300 ms adjustment range.")
        }
        return latencies.map { (latest - $0) * 1000 }
    }
}
