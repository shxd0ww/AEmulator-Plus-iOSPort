import Foundation

public struct BootObservation: Sendable {
    public var serial: String
    public var logcat: String
    public var bootCompleted: Bool
    public var frameVisible: Bool
    public var launcherPackage: String?
    public var fingerprint: String?
    public var error: String?

    public init(serial: String = "", logcat: String = "", bootCompleted: Bool = false,
                frameVisible: Bool = false, launcherPackage: String? = nil,
                fingerprint: String? = nil, error: String? = nil) {
        self.serial = serial
        self.logcat = logcat
        self.bootCompleted = bootCompleted
        self.frameVisible = frameVisible
        self.launcherPackage = launcherPackage
        self.fingerprint = fingerprint
        self.error = error
    }
}

public protocol BootLaunching: Sendable {
    func launch(manifest: BootManifest, attempt: Int) async throws -> BootObservation
}

public struct BootRunResult: Sendable {
    public var success: Bool
    public var attempts: [BootAttempt]
    public var finalAssessment: BootAssessment
    public var profile: CompatProfile?
    public var failureReason: String?

    public init(success: Bool, attempts: [BootAttempt], finalAssessment: BootAssessment,
                profile: CompatProfile?, failureReason: String? = nil) {
        self.success = success
        self.attempts = attempts
        self.finalAssessment = finalAssessment
        self.profile = profile
        self.failureReason = failureReason
    }
}

/// Executes the classifier/playbook loop. It never treats a frame alone as a
/// boot: completion, a launcher package and an identity match are required.
public final class BootSupervisorRunner: @unchecked Sendable {
    public let maxAttempts: Int
    public var store: CompatProfileStore?

    public init(maxAttempts: Int = 4, store: CompatProfileStore? = nil) {
        self.maxAttempts = maxAttempts
        self.store = store
    }

    public func run(manifest: BootManifest, launcher: any BootLaunching) async -> BootRunResult {
        var current = manifest
        var attempts: [BootAttempt] = []
        var lastAssessment = BootAssessment(failure: .unknown, bootCompleted: false, frameVisible: false,
                                            evidence: ["not started"], suggestedFixes: [], tier: .untested)
        for number in 1...maxAttempts {
            let attemptStart = Date()
            let observation: BootObservation
            do {
                observation = try await launcher.launch(manifest: current, attempt: number)
            } catch {
                let assessment = BootLogClassifier.classify(serial: "launcher error: \(error.localizedDescription)",
                                                            bootCompleted: false, frameVisible: false)
                var attempt = BootAttempt(number: number, profileID: current.profile.id,
                                          kernelFamily: current.kernel.family, fixes: current.appliedPatches,
                                          startedAt: attemptStart, finishedAt: Date(), assessment: assessment,
                                          logExcerpt: String(error.localizedDescription.prefix(2048)))
                attempts.append(attempt)
                lastAssessment = assessment
                break
            }
            var assessment = BootLogClassifier.classify(serial: observation.serial, logcat: observation.logcat,
                                                        bootCompleted: observation.bootCompleted,
                                                        frameVisible: observation.frameVisible)
            if observation.bootCompleted && observation.frameVisible && observation.launcherPackage == nil {
                assessment = BootAssessment(failure: .unknown, bootCompleted: true, frameVisible: true,
                                            evidence: ["boot completed but no launcher package was reported"],
                                            suggestedFixes: [], tier: .bootsWithIssues)
            }
            if let actual = observation.fingerprint, actual != manifest.fingerprint {
                assessment = BootAssessment(failure: .unknown, bootCompleted: observation.bootCompleted,
                                            frameVisible: observation.frameVisible,
                                            evidence: ["wrong system booted: expected \(manifest.fingerprint), got \(actual)"],
                                            suggestedFixes: [], tier: .doesNotBoot)
            }
            var attempt = BootAttempt(number: number, profileID: current.profile.id,
                                      kernelFamily: current.kernel.family, fixes: current.appliedPatches,
                                      startedAt: attemptStart, finishedAt: Date(), assessment: assessment,
                                      logExcerpt: String((observation.serial + "\n" + observation.logcat).suffix(2048)))
            attempts.append(attempt)
            lastAssessment = assessment
            if assessment.failure == .none, observation.bootCompleted, observation.frameVisible,
               observation.launcherPackage != nil, observation.fingerprint == manifest.fingerprint {
                let profile = CompatProfile(fingerprint: manifest.fingerprint, profileID: current.profile.id,
                                            kernelFamily: current.kernel.family, tier: .bootsToHome,
                                            winningFixes: current.appliedPatches, attempts: attempts)
                store?.record(profile)
                return BootRunResult(success: true, attempts: attempts, finalAssessment: assessment,
                                     profile: profile, failureReason: nil)
            }
            guard let fix = assessment.suggestedFixes.first else { break }
            let applied = apply(fix, to: &current, attempt: number)
            attempt.fixes = current.appliedPatches
            if !applied { break }
        }
        let profile = CompatProfile(fingerprint: manifest.fingerprint, profileID: current.profile.id,
                                    kernelFamily: current.kernel.family, tier: lastAssessment.tier,
                                    winningFixes: [], attempts: attempts)
        return BootRunResult(success: false, attempts: attempts, finalAssessment: lastAssessment,
                             profile: profile, failureReason: lastAssessment.evidence.last)
    }

    @discardableResult
    private func apply(_ fix: AdapterFix, to manifest: inout BootManifest, attempt: Int) -> Bool {
        switch fix.id {
        case "permissive":
            if !manifest.cmdline.contains("androidboot.selinux=permissive") {
                manifest.cmdline += " androidboot.selinux=permissive"
            }
            manifest.appliedPatches.append("attempt \(attempt): permissive SELinux")
        case "prune-services", "prune-oem-services":
            let name = "oem-service-\(attempt)"
            manifest.disabledServices.append(DisabledService(name: name, command: "stop \(name)",
                                                              reason: "Boot supervisor retry \(attempt)"))
            manifest.appliedPatches.append("attempt \(attempt): pruned \(name)")
        case "lower-memory":
            manifest.qemuArguments = lowerMemory(manifest.qemuArguments)
            manifest.appliedPatches.append("attempt \(attempt): lower memory")
        case "ramfb", "display-fallback":
            manifest.profile.displayDevice = "ramfb"
            manifest.qemuArguments = replaceDisplay(manifest.qemuArguments)
            manifest.appliedPatches.append("attempt \(attempt): ramfb display")
        case "software-render":
            manifest.appliedPatches.append("attempt \(attempt): software renderer requested")
        case "serial", "console":
            manifest.appliedPatches.append("attempt \(attempt): extended serial capture")
        case "kernel-fallback", "cpu-max", "disable-kaslr", "fstab", "low-ram", "label-shim", "swiftshader":
            manifest.appliedPatches.append("attempt \(attempt): \(fix.id)")
        default:
            return false
        }
        return true
    }

    private func lowerMemory(_ args: [String]) -> [String] {
        guard let index = args.firstIndex(of: "-m"), index + 1 < args.count,
              let current = Int(args[index + 1]) else { return args }
        var copy = args
        copy[index + 1] = String(max(512, current / 2))
        return copy
    }

    private func replaceDisplay(_ args: [String]) -> [String] {
        args.map { argument in
            if argument.contains("virtio-gpu") { return "ramfb" }
            return argument
        }
    }
}
