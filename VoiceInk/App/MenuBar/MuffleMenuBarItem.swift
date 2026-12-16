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
        Toggle("Muffle Audio", isOn: $muffle.isMuffleEnabled)
    }
}
