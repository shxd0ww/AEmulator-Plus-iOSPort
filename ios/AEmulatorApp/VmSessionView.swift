import SwiftUI
import AEmulatorCore

/// Full-screen guest session. It asks the engine to start the selected ROM and
/// reports the engine's answer. Until the QEMU core is linked, the answer is a
/// precise diagnostic rather than a silent failure.
struct VmSessionView: View {
    let rom: Rom

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var message: String?
    @State private var didStart = false

    private var statusMessage: String? {
        model.engineAvailability.unavailableReason ?? message
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 16) {
                Spacer(minLength: 12)

                screen

                VStack(spacing: 3) {
                    Text(rom.name)
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text(rom.format.displayName)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                }

                status

                Spacer(minLength: 12)

                Button("Close") { dismiss() }
                    .buttonStyle(.bordered)
                    .tint(.white)
            }
            .padding(20)
        }
        .onAppear(perform: startIfNeeded)
    }

    private var screen: some View {
        RoundedRectangle(cornerRadius: 18)
            .fill(Color.black)
            .overlay {
                RoundedRectangle(cornerRadius: 18)
                    .stroke(.white.opacity(0.15), lineWidth: 1)
            }
            .aspectRatio(9.0 / 16.0, contentMode: .fit)
            .overlay {
                if statusMessage == nil {
                    ProgressView().tint(.white)
                } else {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(.orange)
                }
            }
            .frame(maxHeight: 420)
    }

    @ViewBuilder
    private var status: some View {
        if let statusMessage {
            VStack(spacing: 6) {
                Text("Cannot start this ROM")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Text(statusMessage)
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.7))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
        } else {
            Text("Starting…")
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.7))
        }
    }

    private func startIfNeeded() {
        guard !didStart else { return }
        didStart = true
        guard model.engineAvailability.isAvailable else { return }
        message = model.start(rom)
    }
}
