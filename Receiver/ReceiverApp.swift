import AVFoundation
import SwiftUI

@MainActor
final class ReceiverPlayer: ObservableObject {
    let link = WiFiPeer()
    @Published var code = ""
    @Published private(set) var error = ""
    private var engine: AVAudioEngine?
    private var core: OpaquePointer?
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

@main
struct MultiSpeakerReceiverApp: App {
    @StateObject private var player = ReceiverPlayer()
    var body: some Scene {
        WindowGroup { ReceiverView(player: player, peer: player.link) }
    }
}

private struct ReceiverView: View {
    @ObservedObject var player: ReceiverPlayer
    @ObservedObject var peer: WiFiPeer

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("MultiSpeaker Receiver").font(.title.bold())
            Text("Enter the code shown on the host Mac.")
            TextField("Eight-digit code", text: $player.code)
                .textFieldStyle(.roundedBorder)
                #if os(iOS)
                .keyboardType(.numberPad)
                #endif
            HStack {
                Button("Join", action: player.join)
                    .disabled(player.code.utf8.count != 8 || !player.code.utf8.allSatisfy { (48...57).contains($0) })
                Button("Disconnect", action: player.stop)
            }
            Text(player.error.isEmpty ? peer.status : player.error)
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(minWidth: 280, minHeight: 220)
    }
}
