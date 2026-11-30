import SwiftUI

struct SpeakerView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("MultiSpeaker").font(.largeTitle.bold())
            Text("Select 1–8 stereo outputs, including your MacBook speakers.")
                .foregroundStyle(.secondary)
            GroupBox("Audio outputs") {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(model.devices) { device in
                            output(device.uid, name: device.name)
                        }
                        ForEach(model.selected.filter { uid in !model.devices.contains { $0.uid == uid } }, id: \.self) { uid in
                            output(uid, name: "Disconnected output")
                        }
                    }
                    .padding(8)
                }
                .frame(minHeight: 120)
            }
            HStack {
                Label("Volume", systemImage: "speaker.wave.2")
                Slider(value: $model.volume, in: 0...1)
                    .accessibilityLabel("Master volume")
            }
            HStack {
                Button(model.wantsPlayback ? "Stop" : "Start playback", action: model.toggle)
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.wantsPlayback && model.selected.isEmpty)
                Button("Auto-calibrate", action: model.calibrate)
                    .disabled(!model.wantsPlayback || model.diagnostics.isEmpty || model.isCalibrating || model.selected.count < 2 || model.volume == 0)
                Spacer()
            }
            WiFiHostControls(host: model.wifi, peer: model.wifi.link, model: model)
            Text(model.status).fixedSize(horizontal: false, vertical: true)
            if !model.diagnostics.isEmpty {
                DisclosureGroup("Diagnostics") {
                    VStack(alignment: .leading) {
                        Text(model.diagnostics).font(.caption.monospaced())
                        Button("It slipped", action: model.markSlip)
                        ScrollView {
                            Text(model.latencyLog.joined(separator: "\n"))
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 100)
                    }
                }
            }
        }
        .padding(24)
        .frame(minWidth: 480, minHeight: 400)
    }

    private func output(_ uid: String, name: String) -> some View {
        let selected = model.selected.contains(uid)
        let delay = model.delays[uid] ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            Toggle(name, isOn: Binding(get: { selected }, set: { model.select(uid, enabled: $0) }))
                .toggleStyle(.checkbox)
                .disabled(model.wantsPlayback || (!selected && model.selected.count >= 8))
            if selected {
                HStack {
                    Slider(value: Binding(get: { model.delays[uid] ?? 0 }, set: { model.setDelay($0, for: uid) }), in: 0...300, step: 1)
                        .accessibilityLabel("Delay for \(name)")
                        .disabled(model.isCalibrating)
                    Text("\(delay, format: .number.precision(.fractionLength(0))) ms")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 56, alignment: .trailing)
                }
                .padding(.leading, 22)
            }
        }
    }
}

private struct WiFiHostControls: View {
    @ObservedObject var host: WiFiHost
    @ObservedObject var peer: WiFiPeer
    @ObservedObject var model: AppModel

    var body: some View {
        HStack {
            if let code = host.code {
                Button("Stop Wi-Fi sharing", action: model.stopWiFi)
                Text("Code \(code) · \(peer.status)").textSelection(.enabled)
            } else {
                Button("Share over Wi-Fi", action: model.startWiFi)
                    .disabled(model.diagnostics.isEmpty || model.isCalibrating)
            }
        }
        .font(.callout)
    }
}
