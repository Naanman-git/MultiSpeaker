import SwiftUI

@main
struct DualSpeakerApp: App {
    @StateObject private var model = AppModel()
    @StateObject private var receiver = ReceiverPlayer()
    @State private var mode = Mode.host

    private enum Mode: String, CaseIterable, Identifiable {
        case host = "Host"
        case receive = "Receive"

        var id: Self { self }
    }

    var body: some Scene {
        Window("MultiSpeaker", id: "main") {
            VStack(spacing: 0) {
                Picker("Mode", selection: $mode) {
                    ForEach(Mode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 240)
                .padding(12)
                Divider()

                switch mode {
                case .host:
                    SpeakerView().environmentObject(model)
                case .receive:
                    ReceiverView(player: receiver, peer: receiver.link)
                }
            }
            .frame(minWidth: 480, minHeight: 440)
            .onChange(of: mode) { _, mode in
                switch mode {
                case .host:
                    receiver.stop()
                case .receive:
                    if model.wantsPlayback { model.toggle() }
                }
            }
        }
        .defaultSize(width: 620, height: 580)
    }
}
