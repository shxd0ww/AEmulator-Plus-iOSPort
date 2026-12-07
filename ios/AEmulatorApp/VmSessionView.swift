import AEmulatorCore
import SwiftUI
import UIKit

/// Full-screen guest session. It asks the engine to start the selected ROM,
/// then renders the real VNC framebuffer and forwards drags as touch.
struct VmSessionView: View {
    let rom: Rom

    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var message: String?
    @State private var didStart = false
    @State private var showingDiagnostics = false

    private var statusMessage: String? {
        model.engineAvailability.unavailableReason ?? message
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 16) {
                Spacer(minLength: 12)

                HStack {
                    Spacer()
                    Button {
                        showingDiagnostics = true
                    } label: {
                        Label("Diagnostics", systemImage: "stethoscope")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                }

                screen

                VStack(spacing: 3) {
                    Text(rom.name)
                        .font(.headline)
                        .foregroundStyle(.white)
                    Text(rom.format.displayName)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                    Text(model.qemu.accelReport.shortDescription)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.white.opacity(0.55))
                    if let warning = model.qemu.accelReport.warning {
                        Text(warning)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.orange.opacity(0.95))
                            .multilineTextAlignment(.center)
                    }
                }

                status

                Spacer(minLength: 12)

                Button("Close") { dismiss() }
                    .buttonStyle(.bordered)
                    .tint(.white)
            }
            .padding(20)
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = rom.settings.keepScreenOn
            startIfNeeded()
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            model.qemu.stop()
        }
        .sheet(isPresented: $showingDiagnostics) {
            DiagnosticsView(runner: model.qemu)
        }
    }

    private var screen: some View {
        QemuScreen(
            runner: model.qemu,
            preferredAspectRatio: rom.settings.aspectRatio.map { CGFloat($0) }
        )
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
            VStack(spacing: 8) {
                if model.qemu.displayState == .graphicsFailed {
                    Label("Graphics failed", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red.opacity(0.9))
                    Text(model.qemu.displayDetail)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                } else {
                    HStack(spacing: 8) {
                        ProgressView()
                            .tint(.white)
                        Text("Waiting for the guest to start graphics...")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.7))
                            .multilineTextAlignment(.center)
                    }
                    Text("Phase: \(model.qemu.bootPhase.phase.title) — \(model.qemu.bootPhase.detail)")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.7))
                        .multilineTextAlignment(.center)
                    if let progress = model.qemu.bootPhase.progress {
                        ProgressView(value: progress)
                            .tint(.white)
                            .frame(maxWidth: 220)
                    }
                    Text(model.qemu.displayDetail)
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.6))
                        .multilineTextAlignment(.center)
                    if !model.qemu.snapshotResumed, model.qemu.snapshotAvailable == false {
                        Text("First boot is slow; later boots resume instantly once a state is saved.")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.55))
                            .multilineTextAlignment(.center)
                    }
                }
                Text(model.qemu.displayState.rawValue)
                    .font(.caption2.monospaced())
                    .foregroundStyle(model.qemu.displayState == .graphicsFailed
                                     ? .red.opacity(0.9) : .orange.opacity(0.8))
                EngineLogView(runner: model.qemu)
            }
        } else if model.qemu.guestSize.width > 0, model.qemu.guestSize.height > 0 {
            Text("\(Int(model.qemu.guestSize.width))×\(Int(model.qemu.guestSize.height))")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.white.opacity(0.45))
        }
    }

    private func startIfNeeded() {
        guard !didStart else { return }
        didStart = true
        message = model.start(rom)
    }
}

private struct EngineLogView: View {
    @ObservedObject var runner: QemuRunner

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !runner.vncStatus.isEmpty {
                Text(runner.vncStatus)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.white.opacity(0.75))
            }
            if !runner.diagnostic.isEmpty {
                Text(runner.diagnostic)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.orange.opacity(0.9))
            }
            if !runner.displayDiagnostics.isEmpty {
                Text(runner.displayDiagnostics.suffix(4).joined(separator: "\n"))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.yellow.opacity(0.8))
                    .lineLimit(4)
            }
            ScrollView {
                Text(runner.log.isEmpty ? "No serial output yet." : runner.log)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.white.opacity(0.55))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 92)
        }
        .padding(8)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }
}

private struct QemuScreen: View {
    @ObservedObject var runner: QemuRunner
    let preferredAspectRatio: CGFloat?

    private var displayAspectRatio: CGFloat {
        if let preferredAspectRatio, preferredAspectRatio.isFinite, preferredAspectRatio > 0 {
            return preferredAspectRatio
        }
        let guest = runner.guestSize
        if guest.width > 0, guest.height > 0 {
            return guest.width / guest.height
        }
        return 4.0 / 3.0
    }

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
                    VStack(spacing: 8) {
                        ProgressView()
                            .tint(.white)
                        Text(runner.serialTail.isEmpty ? "Waiting for the first serial/logcat line..." : runner.serialTail.split(separator: "\n").suffix(15).joined(separator: "\n"))
                            .font(.caption2.monospaced())
                            .foregroundStyle(.white.opacity(0.7))
                            .multilineTextAlignment(.leading)
                            .lineLimit(15)
                    }
                }

                if runner.frame == nil,
                   runner.crashLoop != nil || runner.graphicsDiagnosis != nil || runner.displayState == .graphicsFailed {
                    VStack(spacing: 6) {
                        Label(runner.graphicsDiagnosis?.title
                              ?? runner.bootDiagnosis?.title
                              ?? runner.crashLoop?.summary
                              ?? "Guest display has not produced a frame",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.red.opacity(0.95))
                        if let diagnosis = runner.graphicsDiagnosis {
                            Text(diagnosis.detail)
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.85))
                                .multilineTextAlignment(.center)
                                .lineLimit(5)
                            Text("Stage: \(diagnosis.stage) · step: \(diagnosis.ladderStage ?? "baseline")")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.orange.opacity(0.9))
                        } else if let crash = runner.crashLoop {
                            Text(crash.summary)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.white.opacity(0.85))
                                .multilineTextAlignment(.center)
                                .lineLimit(4)
                        }
                        Text(runner.serialTail.split(separator: "\n").suffix(15).joined(separator: "\n"))
                            .font(.caption2.monospaced())
                            .foregroundStyle(.white.opacity(0.65))
                            .multilineTextAlignment(.leading)
                            .lineLimit(15)
                    }
                    .padding(12)
                    .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 10))
                    .padding(12)
                }
            }
        }
        .aspectRatio(displayAspectRatio, contentMode: .fit)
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
