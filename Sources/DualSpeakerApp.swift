import AppKit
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
                HStack(spacing: 16) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable()
                        .interpolation(.high)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 54, height: 54)
                        .clipShape(RoundedRectangle(cornerRadius: 13))
                        .accessibilityHidden(true)
                    Text("MultiSpeaker")
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 12)
                    Picker("Mode", selection: $mode) {
                        ForEach(Mode.allCases) { mode in
                            Label(mode.rawValue, systemImage: mode == .host ? "speaker.wave.2" : "headphones")
                                .tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 200)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
                .background(.regularMaterial)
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
        .defaultSize(width: 680, height: 610)
    }
}
