import AEmulatorCore
import SwiftUI

/// Full-screen guest session. It asks the engine to start the selected ROM,
/// then renders the real VNC framebuffer and forwards drags as touch.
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
        .onDisappear { model.qemu.stop() }
    }

    private var screen: some View {
        QemuScreen(runner: model.qemu)
            .aspectRatio(4.0 / 3.0, contentMode: .fit)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay {
                RoundedRectangle(cornerRadius: 18)
                    .stroke(.white.opacity(0.15), lineWidth: 1)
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
        } else if model.qemu.frame == nil {
            Text(model.qemu.log)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.6))
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .padding(.horizontal, 12)
        } else if !model.qemu.vncStatus.isEmpty {
            Text(model.qemu.vncStatus)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.5))
        }
    }

    private func startIfNeeded() {
        guard !didStart else { return }
        didStart = true
        message = model.start(rom)
    }
}

private struct QemuScreen: View {
    @ObservedObject var runner: QemuRunner

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black

                if let frame = runner.frame {
                    Image(uiImage: frame)
                        .resizable()
                        .interpolation(.none)
                        .aspectRatio(contentMode: .fit)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    if let point = guestPoint(value.location, in: geometry.size) {
                                        runner.sendPointer(x: point.0, y: point.1, buttons: 1)
                                    }
                                }
                                .onEnded { value in
                                    if let point = guestPoint(value.location, in: geometry.size) {
                                        runner.sendPointer(x: point.0, y: point.1, buttons: 0)
                                    }
                                }
                        )
                } else {
                    ProgressView()
                        .tint(.white)
                }
            }
        }
    }

    private func guestPoint(_ location: CGPoint, in size: CGSize) -> (Int, Int)? {
        let guest = runner.guestSize
        guard guest.width > 0, guest.height > 0 else { return nil }
        let scale = min(size.width / guest.width, size.height / guest.height)
        guard scale > 0 else { return nil }
        let drawn = CGSize(width: guest.width * scale, height: guest.height * scale)
        let origin = CGPoint(
            x: (size.width - drawn.width) / 2,
            y: (size.height - drawn.height) / 2
        )
        let x = (location.x - origin.x) / scale
        let y = (location.y - origin.y) / scale
        guard x >= 0, y >= 0, x < guest.width, y < guest.height else { return nil }
        return (Int(x), Int(y))
    }
}
