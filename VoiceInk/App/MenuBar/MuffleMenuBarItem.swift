import SwiftUI

/// Menu bar item toggling Muffle Audio, sharing state and exclusivity with Settings.
struct MuffleMenuBarItem: View {
    @ObservedObject var muffle: MuffleAudioController

    init(muffle: MuffleAudioController = .shared) {
        self.muffle = muffle
    }

    var isMuffleEnabledBinding: Binding<Bool> {
        $muffle.isMuffleEnabled
    }

    var body: some View {
        Toggle(isOn: $muffle.isMuffleEnabled) {
            muffle.isPausedForCapture ? Text("Muffle Audio (paused while another app records)") : Text("Muffle Audio")
        }
    }
}
