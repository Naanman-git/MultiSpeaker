import Foundation

@MainActor
final class WiFiHost: ObservableObject {
    let link = WiFiPeer()
    @Published private(set) var code: String?
    private var sender: Task<Void, Never>?

    func start(router: DualRouter) {
        guard code == nil, router.enableWiFiCapture(true) else { return }
        link.onData = { [weak self] data, peer in
            guard data.count == 9, data.first == 1 else { return }
            var reply = Data([2])
            reply.append(data.dropFirst())
            WiFiWire.append(WiFiWire.now, to: &reply)
            self?.link.send(reply, to: peer, reliable: true)
        }
        code = link.host()
        sender = Task { [weak self, weak router] in
            var samples = [Float](repeating: 0, count: 8192)
            var sequence: UInt32 = 0
            while !Task.isCancelled, let self, let router {
                var time: UInt64 = 0
                let count = router.popWiFiAudio(into: &samples, time: &time)
                if count == 0 {
                    do { try await Task.sleep(for: .milliseconds(3)) } catch { return }
                    continue
                }
                let volume = router.wifiGain
                // Keep unreliable messages small enough to avoid expensive fragmentation.
                for offset in stride(from: 0, to: count, by: 240) {
                    let frames = min(240, count - offset)
                    var packet = Data([3])
                    WiFiWire.append(sequence, to: &packet)
                    let frameOffset = UInt64(Double(offset) * 1e9 / router.sampleRate)
                    WiFiWire.append(time + WiFiWire.leadNs + frameOffset, to: &packet)
                    WiFiWire.append(UInt32(router.sampleRate.rounded()), to: &packet)
                    for i in (offset * 2)..<((offset + frames) * 2) {
                        let sample = samples[i].isFinite ? samples[i] * volume : 0
                        WiFiWire.append(Int16(max(-1, min(1, sample)) * 32767), to: &packet)
                    }
                    self.link.send(packet)
                    sequence &+= 1
                }
                await Task.yield()
            }
        }
    }

    func stop(router: DualRouter) {
        sender?.cancel()
        sender = nil
        _ = router.enableWiFiCapture(false)
        link.stop()
        code = nil
    }
}
