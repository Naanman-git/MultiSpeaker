import SwiftUI

struct SpeakerView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                playbackCard
                outputCard
                WiFiHostControls(host: model.wifi, peer: model.wifi.link, model: model)
                if !model.diagnostics.isEmpty {
                    DisclosureGroup("Diagnostics") {
                        VStack(alignment: .leading, spacing: 10) {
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
                        .padding(.top, 10)
                    }
                    .padding(16)
                    .multiSpeakerPanel()
                }
            }
            .padding(24)
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
    }

    private var playbackCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Playback").font(.title2.bold())
                    Text(model.status)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button(action: model.toggle) {
                    Label(model.wantsPlayback ? "Stop playback" : "Start playback",
                          systemImage: model.wantsPlayback ? "stop.fill" : "play.fill")
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .disabled(!model.wantsPlayback && model.selected.isEmpty)
            }
            Divider()
            HStack(spacing: 12) {
                Label("Master volume", systemImage: "speaker.wave.2")
                Slider(value: $model.volume, in: 0...1)
                    .accessibilityLabel("Master volume")
                Text(model.volume, format: .percent.precision(.fractionLength(0)))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(width: 44, alignment: .trailing)
            }
        }
        .padding(18)
        .multiSpeakerPanel()
    }

    private var outputCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Local outputs").font(.headline)
                Text("\(model.selected.count) / 8 selected")
                    .foregroundStyle(.secondary)
                    .font(.caption.monospacedDigit())
                Spacer()
                Button("Auto-calibrate", action: model.calibrate)
                    .disabled(!model.wantsPlayback || model.diagnostics.isEmpty || model.isCalibrating || model.selected.count < 2 || model.volume == 0 || model.wifi.code != nil)
            }
            if model.devices.isEmpty && model.selected.isEmpty {
                Text("No compatible stereo outputs found.").foregroundStyle(.secondary)
            }
            ForEach(model.devices) { device in
                output(device.uid, name: device.name)
            }
            ForEach(model.selected.filter { uid in !model.devices.contains { $0.uid == uid } }, id: \.self) { uid in
                output(uid, name: "Disconnected output")
            }
        }
        .padding(18)
        .multiSpeakerPanel()
    }

    private func output(_ uid: String, name: String) -> some View {
        let selected = model.selected.contains(uid)
        let delay = model.delays[uid] ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            Divider()
            Toggle(isOn: Binding(get: { selected }, set: { model.select(uid, enabled: $0) })) {
                Label(name, systemImage: "hifispeaker")
            }
            .toggleStyle(.switch)
            .disabled(model.wantsPlayback || (!selected && model.selected.count >= 8))
            if selected {
                HStack(spacing: 10) {
                    Text("Delay").foregroundStyle(.secondary)
                    Slider(value: Binding(get: { model.delays[uid] ?? 0 }, set: { model.setDelay($0, for: uid) }), in: 0...300)
                        .accessibilityLabel("Delay for \(name)")
                        .disabled(model.isCalibrating)
                    Text("\(delay, format: .number.precision(.fractionLength(0))) ms")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(width: 54, alignment: .trailing)
                }
                .font(.callout)
                .padding(.leading, 22)
            }
        }
    }
}

extension View {
    func multiSpeakerPanel() -> some View {
        background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .overlay {
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(.quaternary, lineWidth: 1)
                    .allowsHitTesting(false)
            }
    }
}

private struct WiFiHostControls: View {
    @ObservedObject var host: WiFiHost
    @ObservedObject var peer: WiFiPeer
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Wi-Fi sharing", systemImage: "wifi").font(.headline)
                Spacer()
                if host.code != nil {
                    Button("End sharing", action: model.stopWiFi)
                } else {
                    Button("Share over Wi-Fi", action: model.startWiFi)
                        .disabled(model.diagnostics.isEmpty || model.isCalibrating)
                }
            }
            if let code = host.code {
                HStack {
                    Text(code).font(.callout.monospaced().weight(.semibold)).textSelection(.enabled)
                    Spacer()
                    Text(peer.status).foregroundStyle(.secondary)
                }
            } else if model.diagnostics.isEmpty {
                Text("Start playback to share with another device.").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .multiSpeakerPanel()
    }
}
