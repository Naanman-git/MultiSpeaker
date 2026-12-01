import AVFoundation
import SwiftUI
#if os(iOS)
import UniformTypeIdentifiers
import ScreenCaptureKit
#endif

@MainActor
final class ReceiverPlayer: ObservableObject {
    let link = WiFiPeer()
    @Published var code = ""
    @Published private(set) var error = ""
    private var engine: AVAudioEngine?
    private var core: OpaquePointer?
    @Published private(set) var isReceiving = false

    var stats: RCStats? {
        guard let core else { return nil }
        var stats = RCStats()
        rc_get_stats(core, &stats)
        return stats
    }
    private var clockTask: Task<Void, Never>?
    private var bestRTT = UInt64.max

    init() {
        link.onData = { [weak self] data, _ in self?.receive(data) }
        link.onConnected = { [weak self] in self?.syncClock() }
        link.onDisconnected = { [weak self] in self?.stop() }
    }

    func join() {
        stop()
        error = ""
        do {
            #if os(iOS)
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            #endif
            let engine = AVAudioEngine()
            let rate = engine.outputNode.inputFormat(forBus: 0).sampleRate
            guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2),
                  let core = rc_create(rate) else { throw NSError(domain: "Receiver audio format", code: 1) }
            self.core = core
            self.engine = engine
            let outputLatency = UInt64(max(0, engine.outputNode.presentationLatency) * 1e9)
            let source = AVAudioSourceNode(format: format) { _, timestamp, count, buffers in
                let channels = UnsafeMutableAudioBufferListPointer(buffers)
                guard channels.count == 2,
                      let left = channels[0].mData?.assumingMemoryBound(to: Float.self),
                      let right = channels[1].mData?.assumingMemoryBound(to: Float.self) else { return -50 }
                let host = timestamp.pointee.mHostTime
                let nanoseconds = host == 0 ? WiFiWire.now : UInt64(AVAudioTime.seconds(forHostTime: host) * 1e9)
                rc_render(core, left, right, Int32(count), nanoseconds + outputLatency)
                return noErr
            }
            engine.attach(source)
            engine.connect(source, to: engine.mainMixerNode, format: format)
            try engine.start()
            link.join(code)
            isReceiving = true
        } catch {
            stop()
            self.error = error.localizedDescription
        }
    }

    func stop() {
        clockTask?.cancel()
        clockTask = nil
        link.stop()
        engine?.stop()
        engine = nil
        if let core { rc_destroy(core) }
        core = nil
        bestRTT = .max
        isReceiving = false
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false)
        #endif
    }

    private func syncClock() {
        clockTask?.cancel()
        clockTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                var ping = Data([1])
                WiFiWire.append(WiFiWire.now, to: &ping)
                self.link.send(ping, reliable: true)
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            }
        }
    }

    private func receive(_ data: Data) {
        guard let core else { return }
        if data.first == 2, data.count == 17 {
            let sent = WiFiWire.read(data, 1, as: UInt64.self)
            let host = WiFiWire.read(data, 9, as: UInt64.self)
            let now = WiFiWire.now
            guard sent <= now, now - sent <= bestRTT else { return }
            bestRTT = now - sent
            let midpoint = Double(sent) + Double(bestRTT) / 2
            rc_set_clock(core, midpoint, Double(host) - midpoint, 0)
        } else if data.first == 3, (21...977).contains(data.count), (data.count - 17).isMultiple(of: 4) {
            let sequence = WiFiWire.read(data, 1, as: UInt32.self)
            let time = WiFiWire.read(data, 5, as: UInt64.self)
            let rate = WiFiWire.read(data, 13, as: UInt32.self)
            guard (8_000...192_000).contains(rate) else { return }
            let pcm = stride(from: 17, to: data.count, by: 2).map { WiFiWire.read(data, $0, as: Int16.self) }
            pcm.withUnsafeBufferPointer { rc_push(core, sequence, time, rate, $0.baseAddress, Int32($0.count / 2)) }
        }
    }
}

#if !MULTISPEAKER_UNIFIED
@main
struct MultiSpeakerReceiverApp: App {
    @StateObject private var player = ReceiverPlayer()
    var body: some Scene {
        WindowGroup {
            #if os(iOS)
            PhoneSpeakerView(receiver: player)
            #else
            ReceiverView(player: player, peer: player.link)
            #endif
        }
    }
}

#endif

struct MultiSpeakerHeader: View {
    let title: String
    let detail: String

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(.title2.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 52, height: 52)
                .background(.blue.gradient, in: RoundedRectangle(cornerRadius: 14))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.title2.bold())
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ReceiverView: View {
    @ObservedObject var player: ReceiverPlayer
    @ObservedObject var peer: WiFiPeer

    private var canJoin: Bool {
        !player.isReceiving && WiFiPeer.normalizedCode(player.code) != nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                MultiSpeakerHeader(title: "Receive audio", detail: "Enter the pairing key from the host device.")
                GroupBox {
                    VStack(alignment: .leading, spacing: 12) {
                        TextField("Pairing key", text: $player.code)
                            .font(.title3.monospacedDigit())
                            .onSubmit { if canJoin { player.join() } }
                            .textFieldStyle(.roundedBorder)
                            .disabled(player.isReceiving)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                        if player.isReceiving {
                            Button("Disconnect", action: player.stop)
                                .buttonStyle(.bordered)
                        } else {
                            Button("Join", action: player.join)
                                .buttonStyle(.borderedProminent)
                                .controlSize(.large)
                                .disabled(!canJoin)
                        }
                        Text(player.error.isEmpty ? peer.status : player.error)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("Wi-Fi receiver", systemImage: "wifi")
                }
                if player.isReceiving {
                    DisclosureGroup("Diagnostics") {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            if let stats = player.stats {
                                LabeledContent("Buffer", value: stats.playing == 0 ? "Priming" : "\(stats.bufferMs) ms")
                                LabeledContent("Underruns", value: "\(stats.underruns)")
                                LabeledContent("Resyncs", value: "\(stats.resyncs)")
                            }
                        }
                        .monospacedDigit()
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 580)
            .frame(maxWidth: .infinity)
        }
    }
}

#if os(iOS)
@MainActor
private final class PhoneHost: ObservableObject {
    let link = WiFiPeer()
    @Published private(set) var code: String?
    @Published private(set) var trackName: String?
    @Published private(set) var playing = false
    @Published var error: String?

    private var fileURL: URL?
    private var engine: AVAudioEngine?
    private var task: Task<Void, Never>?

    private var stopAppAudio: (() -> Void)?
    @Published private(set) var captureStatus: String?

    @available(iOS 27, *)
    func chooseAppAudio() {
        guard stopAppAudio == nil, !playing else { return }
        share()
        error = nil
        let capture = PhoneAudioCapture(link: link)
        stopAppAudio = { capture.stop() }
        captureStatus = "Waiting for sharing permission"
        capture.onStarted = { [weak self] in self?.captureStatus = "Sharing app audio" }
        capture.onEnded = { [weak self] message in
            self?.stop()
            self?.error = message
        }
        capture.present()
    }

    func select(_ result: Result<URL, Error>) {
        do {
            let source = try result.get()
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension(source.pathExtension)
            try FileManager.default.copyItem(at: source, to: destination)
            do {
                let file = try AVAudioFile(forReading: destination)
                guard (1...2).contains(file.processingFormat.channelCount),
                      (8_000...192_000).contains(file.processingFormat.sampleRate),
                      file.length > 0 else { throw CocoaError(.fileReadCorruptFile) }
            } catch {
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
            if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
            fileURL = destination
            trackName = source.lastPathComponent
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func share() {
        guard code == nil else { return }
        link.onData = { [weak self] data, peer in
            guard data.count == 9, data.first == 1 else { return }
            var reply = Data([2])
            reply.append(data.dropFirst())
            WiFiWire.append(WiFiWire.now, to: &reply)
            self?.link.send(reply, to: peer, reliable: true)
        }
        code = link.host()
    }

    func play() {
        guard !playing, let fileURL else { return }
        error = nil
        do {
            let file = try AVAudioFile(forReading: fileURL, commonFormat: .pcmFormatFloat32, interleaved: false)
            let format = file.processingFormat
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 240) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let localFile = try AVAudioFile(forReading: fileURL, commonFormat: .pcmFormatFloat32, interleaved: false)
            let engine = AVAudioEngine()
            let node = AVAudioPlayerNode()
            self.engine = engine
            try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            engine.attach(node)
            engine.connect(node, to: engine.mainMixerNode, format: format)
            try engine.start()

            if code == nil { share() }
            let renderStart = WiFiWire.now + WiFiWire.leadNs
            let latency = UInt64(max(0, engine.outputNode.presentationLatency) * 1e9)
            let audibleStart = renderStart + latency
            let rate = format.sampleRate
            node.scheduleFile(localFile, at: nil)
            node.play(at: AVAudioTime(hostTime: AVAudioTime.hostTime(forSeconds: Double(renderStart) / 1e9)))
            playing = true
            task = Task { [weak self] in
                defer { withExtendedLifetime(localFile) {} }
                do {
                    var sequence: UInt32 = 0
                    while !Task.isCancelled && file.framePosition < file.length {
                        let frame = file.framePosition
                        let playTime = audibleStart + UInt64(Double(frame) * 1e9 / rate)
                        let sendTime = playTime - WiFiWire.leadNs
                        let now = WiFiWire.now
                        if sendTime > now {
                            try await Task.sleep(nanoseconds: sendTime - now)
                        }
                        try Task.checkCancellation()
                        try file.read(into: buffer)
                        guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { break }
                        if playTime > WiFiWire.now {
                            var packet = Data([3])
                            WiFiWire.append(sequence, to: &packet)
                            WiFiWire.append(playTime, to: &packet)
                            WiFiWire.append(UInt32(rate.rounded()), to: &packet)
                            for index in 0..<Int(buffer.frameLength) {
                                for channel in 0..<2 {
                                    let sample = channels[min(channel, Int(format.channelCount) - 1)][index]
                                    WiFiWire.append(Int16(max(-1, min(1, sample.isFinite ? sample : 0)) * 32767), to: &packet)
                                }
                            }
                            self?.link.send(packet)
                        }
                        sequence &+= 1
                    }
                    let end = audibleStart + UInt64(Double(file.length) * 1e9 / rate)
                    let now = WiFiWire.now
                    if end > now { try await Task.sleep(nanoseconds: end - now) }
                    try Task.checkCancellation()
                    self?.stop()
                } catch is CancellationError {
                } catch {
                    self?.stop()
                    self?.error = error.localizedDescription
                }
            }
        } catch {
            stop()
            self.error = error.localizedDescription
        }
    }

    private func stopPlayback() {
        task?.cancel()
        task = nil
        if let engine {
            engine.stop()
            self.engine = nil
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        playing = false
    }

    func stop() {
        stopAppAudio?()
        stopAppAudio = nil
        captureStatus = nil
        stopPlayback()
        link.stop()
        code = nil
    }
}

private struct PhoneHostControls: View {
    @ObservedObject var host: PhoneHost
    @ObservedObject var peer: WiFiPeer
    @State private var importing = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                MultiSpeakerHeader(title: "Host audio", detail: "Share audio with nearby receivers over Wi-Fi.")
                if #available(iOS 27, *) {
                    Button("Share audio from other apps", action: host.chooseAppAudio)
                        .buttonStyle(.borderedProminent)
                        .disabled(host.playing || host.captureStatus != nil)
                    Text(host.captureStatus ?? "Approve system sharing, then play music in another app. Protected audio may be silent.")
                        .foregroundStyle(.secondary)
                }
                Button(host.trackName ?? "Choose audio file") { importing = true }
                    .disabled(host.playing || host.captureStatus != nil)
                if let code = host.code {
                    Text(code).font(.callout.monospaced()).textSelection(.enabled)
                    Text(peer.status).foregroundStyle(.secondary)
                    Button("End session", action: host.stop)
                } else {
                    Button("Share over Wi-Fi", action: host.share)
                }
                Button(host.playing ? "Stop playback" : "Play and share") {
                    if host.playing { host.stop() } else { host.play() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(host.trackName == nil || host.captureStatus != nil)
                if let error = host.error { Text(error).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio], onCompletion: host.select)
    }
}

private struct PhoneSpeakerView: View {
    @ObservedObject var receiver: ReceiverPlayer
    @StateObject private var host = PhoneHost()
    @State private var hosting = false

    var body: some View {
        VStack {
            Picker("Mode", selection: $hosting) {
                Label("Receive", systemImage: "headphones").tag(false)
                Label("Host", systemImage: "speaker.wave.2").tag(true)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 24)

            if hosting {
                PhoneHostControls(host: host, peer: host.link)
            } else {
                ReceiverView(player: receiver, peer: receiver.link)
            }
        }
        .onChange(of: hosting) { hosting in
            if hosting { receiver.stop() } else { host.stop() }
        }
    }
}
#endif

#if os(iOS)
@available(iOS 27, *)
@MainActor
private final class PhoneAudioCapture: NSObject, SCContentSharingPickerObserver, SCStreamDelegate, SCStreamOutput {
    private let link: WiFiPeer
    private var stream: SCStream?
    private var active = false
    private var sequence: UInt32 = 0
    var onStarted: (() -> Void)?
    var onEnded: ((String?) -> Void)?

    init(link: WiFiPeer) { self.link = link }

    func present() {
        let picker = SCContentSharingPicker.shared
        guard picker.isAvailable else {
            onEnded?("System sharing is unavailable.")
            return
        }
        active = true
        picker.add(self)
        picker.isActive = true
        picker.present()
    }

    func stop() {
        guard active else { return }
        active = false
        let picker = SCContentSharingPicker.shared
        picker.remove(self)
        picker.isActive = false
        let current = stream
        stream = nil
        current?.stopCapture { _ in }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in if active { onEnded?(nil) } }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in if active { onEnded?(error.localizedDescription) } }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        Task { @MainActor in
            guard active else { return }
            do {
                guard self.stream == nil else { return }
                let config = SCStreamConfiguration()
                config.capturesAudio = true
                config.excludesCurrentProcessAudio = true
                config.sampleRate = 48000
                config.channelCount = 2
                let current = SCStream(filter: filter, configuration: config, delegate: self)
                self.stream = current
                try current.addStreamOutput(self, type: .audio, sampleHandlerQueue: .main)
                try await current.startCapture()
                if active { onStarted?() }
            } catch {
                if active { onEnded?(error.localizedDescription) }
            }
        }
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in if self.stream === stream { onEnded?(error.localizedDescription) } }
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        // The sample handler above explicitly uses the main queue.
        MainActor.assumeIsolated {
            guard self.stream === stream, type == .audio, sample.numSamples > 0,
                  let description = sample.formatDescription else { return }
            let format = AVAudioFormat(cmAudioFormatDescription: description)
            guard format.commonFormat == .pcmFormatFloat32, (1...2).contains(format.channelCount),
                  let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(sample.numSamples)) else { return }
            pcm.frameLength = pcm.frameCapacity
            guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(pcm.frameLength), into: pcm.mutableAudioBufferList) == noErr,
                  let channels = pcm.floatChannelData else { return }
            let timestamp = sample.presentationTimeStamp.seconds
            guard timestamp.isFinite, timestamp > 0 else { return }
            let start = UInt64(timestamp * 1e9) + WiFiWire.leadNs
            for offset in stride(from: 0, to: sample.numSamples, by: 240) {
                var packet = Data([3])
                WiFiWire.append(sequence, to: &packet)
                WiFiWire.append(start + UInt64(Double(offset) * 1e9 / format.sampleRate), to: &packet)
                WiFiWire.append(UInt32(format.sampleRate.rounded()), to: &packet)
                for i in offset..<min(offset + 240, sample.numSamples) {
                    for channel in 0..<2 {
                        let value = channels[min(channel, Int(format.channelCount) - 1)][i * pcm.stride]
                        WiFiWire.append(Int16(max(-1, min(1, value.isFinite ? value : 0)) * 32767), to: &packet)
                    }
                }
                link.send(packet)
                sequence &+= 1
            }
        }
    }
}
#endif
