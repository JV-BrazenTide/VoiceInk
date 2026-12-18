import SwiftUI

/// Muffle's rows in Recording Behavior: the toggle with its Test button, and the tuning sliders.
struct MuffleAudioSettingsRows: View {
    @ObservedObject var muffle: MuffleAudioController
    @State private var isAdjusting = false

    init(muffle: MuffleAudioController = .shared) {
        self.muffle = muffle
    }

    var isMuffleEnabledBinding: Binding<Bool> {
        $muffle.isMuffleEnabled
    }

    var body: some View {
        LabeledContent {
            HStack(spacing: 6) {
                Button {
                    muffle.preview()
                } label: {
                    Image(systemName: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AppTheme.Text.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.borderless)
                .disabled(!muffle.isMuffleEnabled || muffle.isPreviewing || muffle.isPausedForCapture)
                .help("Test")

                SettingsSwitch(isOn: $muffle.isMuffleEnabled)
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text("Muffle Audio While Recording")
                if muffle.isPausedForCapture {
                    Text("Paused while another app records")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }

        if muffle.isMuffleEnabled {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { isAdjusting.toggle() }
            } label: {
                HStack {
                    Text("Adjust Muffle")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .rotationEffect(.degrees(isAdjusting ? 90 : 0))
                        .foregroundStyle(AppTheme.Text.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isAdjusting {
                slider("Cutoff", \.cutoffHz, in: MuffleTuning.cutoffRange, step: 10, unit: "Hz")
                slider("Volume dip", \.dipDB, in: MuffleTuning.dipRange, step: 1, unit: "dB")
                slider("Fade in", \.fadeInMs, in: MuffleTuning.fadeRange, step: 10, unit: "ms")
                slider("Fade out", \.fadeOutMs, in: MuffleTuning.fadeRange, step: 10, unit: "ms")
                HStack {
                    Spacer()
                    Button("Reset") { muffle.resetTuning() }
                        .disabled(muffle.tuning == .defaults)
                }
            }
        }
    }

    private func slider(
        _ title: LocalizedStringKey, _ keyPath: WritableKeyPath<MuffleTuning, Double>,
        in range: ClosedRange<Double>, step: Double, unit: String
    ) -> some View {
        LabeledContent(title) {
            HStack(spacing: 8) {
                Slider(value: $muffle.tuning[dynamicMember: keyPath], in: range, step: step)
                    .frame(width: 180)
                Text("\(Int(muffle.tuning[keyPath: keyPath].rounded()).formatted()) \(unit)")
                    .monospacedDigit()
                    .foregroundStyle(AppTheme.Text.secondary)
                    .frame(width: 72, alignment: .trailing)
            }
        }
    }
}
