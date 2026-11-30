import SwiftUI

@main
struct DualSpeakerApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("MultiSpeaker", id: "main") {
            SpeakerView().environmentObject(model)
        }
        .defaultSize(width: 560, height: 540)
    }
}
