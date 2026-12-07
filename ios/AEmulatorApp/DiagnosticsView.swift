import Foundation
import SwiftUI
import UIKit
import AEmulatorCore

/// Shows the real QEMU command, guest size and serial/stderr logs so a ROM
/// that never initializes its framebuffer can be diagnosed without Xcode.
struct DiagnosticsView: View {
    @ObservedObject var runner: QemuRunner
    @Environment(\.dismiss) private var dismiss
    @State private var framebufferImage: UIImage?
    @State private var framebufferError: String?

    private var report: String {
        var text = """
        Accelerator: \(runner.accelReport.kind.rawValue)
        Accelerator detail: \(runner.accelReport.detail)
        Accelerator args: \(runner.accelReport.qemuAccelArguments)
        JIT available: \(runner.accelReport.jitAvailable)
        Boot phase: \(runner.bootPhase.phase.rawValue) — \(runner.bootPhase.detail)
        Zygote preload: \(runner.bootPhase.preloadedClasses)/\(runner.bootPhase.expectedPreloadedClasses) classes
        Snapshot: \(runner.snapshotResumed ? "resumed" : (runner.snapshotAvailable ? "saved" : "none")) — \(runner.snapshotStatus)
        Boot stage: \(runner.bootStage.rawValue)
        first serial byte: \(runner.firstSerialAt.map { ISO8601DateFormatter().string(from: $0) } ?? "none (\(Int(runner.firstSerialTimeoutSeconds))s timeout)")
        last serial output: \(runner.lastSerialOutputAt.map { ISO8601DateFormatter().string(from: $0) } ?? "none")
        userspace reached: \(runner.userspaceReachedAt.map { ISO8601DateFormatter().string(from: $0) } ?? "no")
        heartbeat: \(runner.heartbeat.map { "uptime=\($0.uptimeSeconds)s procs=\($0.processCount) zygote=\($0.zygoteUp ? "up" : "down") servicemanager=\($0.servicemanagerUp ? "up" : "down") surfaceflinger=\($0.surfaceflingerUp ? "up" : "down")" } ?? "none")
        boot timeouts: firstSerial=\(Int(runner.bootTimeouts.firstSerialSeconds))s userspace=\(Int(runner.bootTimeouts.userspaceSeconds))s services=\(Int(runner.bootTimeouts.servicesSeconds))s graphics=\(Int(runner.bootTimeouts.graphicsSeconds))s hang=\(Int(runner.bootTimeouts.hangSeconds))s
        QEMU state
        running: \(runner.running)
        guest size: \(Int(runner.guestSize.width))×\(Int(runner.guestSize.height))
        display state: \(runner.displayState.rawValue)
        display detail: \(runner.displayDetail)
        QMP: \(runner.diagnostic.isEmpty ? "connected / waiting for frames" : runner.diagnostic)

        QEMU command
        \(runner.commandLine.isEmpty ? "(not started)" : runner.commandLine)

        Serial tail (last 50 lines)
        \(runner.serialTail.isEmpty ? "(none)" : runner.serialTail)

        QEMU stderr tail (last 50 lines)
        \(runner.stderrTail.isEmpty ? "(none)" : runner.stderrTail)

        Display diagnostics
        \(runner.displayDiagnostics.isEmpty ? "(none)" : runner.displayDiagnostics.joined(separator: "\n"))

        Guest framebuffer evidence
        \(runner.framebufferEvidenceURL?.path ?? "(disabled; enable Debug boot in Edit ROM)")
        \(runner.serialTail.split(separator: "\n").filter { $0.contains("AEMU_FB_") }.suffix(20).joined(separator: "\n"))

        Display session
        phase: \(runner.displaySessionSnapshot.phase.rawValue)
        rejections: \(runner.displaySessionSnapshot.rejectionCount)
        valid frames: \(runner.displaySessionSnapshot.validFrameCount)
        first rejection: \(runner.displaySessionSnapshot.firstRejectionAt.map { ISO8601DateFormatter().string(from: $0) } ?? "none")
        last rejection: \(runner.displaySessionSnapshot.lastRejectionAt.map { ISO8601DateFormatter().string(from: $0) } ?? "none")
        first valid: \(runner.displaySessionSnapshot.firstValidFrameAt.map { ISO8601DateFormatter().string(from: $0) } ?? "none")

        Guest log
        \(runner.log)
        """
        if let warning = runner.accelReport.warning {
            text += "\n\nAccelerator warning\n\(warning)"
        }
        if let hang = runner.hangDiagnosis {
            text += "\n\nBoot diagnosis\n\(hang.failure.title): \(hang.explanation)\nEvidence: \(hang.evidence.joined(separator: " | "))"
            if let hint = hang.hint { text += "\nHint: \(hint)" }
        }
        if let failure = runner.displayFailure {
            text += "\n\nGraphics failure\n\(failure.reason.rawValue): \(failure.explanation)\nFallback: \(failure.fallback)"
        }
        if let diagnosis = runner.graphicsDiagnosis {
            text += "\n\nClassified display failure\n\(diagnosis.cause.rawValue): \(diagnosis.title)\n\(diagnosis.detail)\nStage: \(diagnosis.stage) ladder: \(diagnosis.ladderStage ?? "baseline")"
            if let pc = diagnosis.faultPC { text += String(format: "\nFault PC: 0x%08x", pc) }
            if let mapping = diagnosis.faultMapping { text += "\nFault mapping: \(mapping)" }
            if let reason = diagnosis.unsupportedReason { text += "\nUnsupported: \(reason)" }
            if let zygote = diagnosis.zygoteEvidence {
                text += "\nZygote: \(zygote.summary)"
                if let raw = zygote.rawStatus { text += "\nWait status: 0x\(raw)" }
                if let address = zygote.faultAddress { text += String(format: "\nFault address: 0x%08x", address) }
                if let lr = zygote.faultLR { text += String(format: "\nFault LR: 0x%08x", lr) }
                if !zygote.lastLogcat.isEmpty {
                    text += "\nZygote log:\n" + zygote.lastLogcat.suffix(20).joined(separator: "\n")
                }
                if !zygote.environment.isEmpty {
                    text += "\nZygote environment:\n" + zygote.environment.keys.sorted().compactMap { key in
                        zygote.environment[key].map { "\(key): \($0)" }
                    }.joined(separator: "\n")
                }
            }
            if !diagnosis.evidence.isEmpty {
                text += "\nEvidence:\n" + diagnosis.evidence.joined(separator: "\n")
            }
        }
        text += "\n\nEngine status\n\(EngineStatusRegistry.report.diagnosticsText)"
        if !runner.vncStatus.isEmpty {
            text += "\n\nQEMU engine status\n\(runner.vncStatus)"
        }
        if let framebufferError {
            text += "\n\nFramebuffer test\n\(framebufferError)"
        }
        return text
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let diagnosis = runner.bootDiagnosis {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(diagnosis.title)
                                .font(.headline)
                            Text(diagnosis.detail)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            if let permission = diagnosis.permissionFailure {
                                Text("Affected binary: \(permission.path)")
                                    .font(.caption.monospaced())
                                Text(permission.fix)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if let power = diagnosis.power {
                                Text("Last init lines")
                                    .font(.caption.weight(.semibold))
                                ForEach(power.lastInitLines, id: \.self) { line in
                                    Text(line).font(.caption2.monospaced())
                                }
                            }
                            HStack {
                                Button("Reboot into Android") { runner.rebootIntoAndroid() }
                                Button("Retry with permissive profile") { runner.retryWithPermissiveProfile() }
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding()
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                    Text(report)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding()
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    if let framebufferImage {
                        Image(uiImage: framebufferImage)
                            .resizable()
                            .interpolation(.none)
                            .scaledToFit()
                            .frame(maxHeight: 160)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    HStack {
                        Button("Save state now") {
                            runner.saveSnapshotNow()
                        }
                        Button("Boot bundled Alpine probe") {
                            runner.startProbe()
                        }
                        #if !targetEnvironment(simulator)
                        Button("Run /dev/fb0 test") {
                            runFramebufferTest()
                        }
                        #endif
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding()
            }
            .navigationTitle("Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    ShareLink(item: report)
                }
            }
        }
    }

    private func runFramebufferTest() {
        #if !targetEnvironment(simulator)
        framebufferError = nil
        guard let url = Bundle.main.url(forResource: "fb_test", withExtension: "elf"),
              let data = try? Data(contentsOf: url) else {
            framebufferError = "fb_test.elf is missing from the app bundle."
            return
        }
        let result = NativeGuestEngine.runFramebufferTest(elf: data)
        framebufferImage = result.image
        if let error = result.error {
            framebufferError = error
        } else if result.exitCode != 0 || result.image == nil {
            framebufferError = "exit \(result.exitCode), no frame"
        }
        #endif
    }
}
