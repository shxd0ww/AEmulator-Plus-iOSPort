import Foundation
import XCTest
@testable import AEmulatorCore

final class AndroidFilesystemPolicyTests: XCTestCase {
    func testEdifyReplayRestoresModesOwnersAndSymlinks() {
        let script = """
        set_perm(0, 2000, 0755, "/system/bin/servicemanager");
        set_metadata("/system/bin/installd", "uid", 0, "gid", 2000, "mode", 0755);
        symlink("/system/bin/toolbox", "/system/bin/ls");
        set_perm_recursive(0, 0, 0755, 0644, "/system/etc");
        """
        var entries = [
            SystemImageEntry(path: "bin/servicemanager", mode: 0o100644, size: 4,
                             isDirectory: false, isSymlink: false),
            SystemImageEntry(path: "bin/installd", mode: 0o100644, size: 4,
                             isDirectory: false, isSymlink: false),
            SystemImageEntry(path: "etc/init.rc", mode: 0o100644, size: 4,
                             isDirectory: false, isSymlink: false),
        ]
        let result = EdifyApplier.apply(script: script, entries: &entries, archiveNames: []) { _ in nil }
        XCTAssertTrue(result.scriptFound)
        XCTAssertEqual(result.appliedCommands, 4)

        let manager = entries.first { $0.path == "bin/servicemanager" }
        XCTAssertEqual(manager?.mode, 0o100755)
        XCTAssertEqual(manager?.uid, 0)
        XCTAssertEqual(manager?.gid, 2000)

        let installd = entries.first { $0.path == "bin/installd" }
        XCTAssertEqual(installd?.mode, 0o100755)
        XCTAssertEqual(installd?.gid, 2000)

        let link = entries.first { $0.path == "bin/ls" }
        XCTAssertEqual(link?.isSymlink, true)
        XCTAssertEqual(link?.mode, 0o120777)
        XCTAssertEqual(link?.symlinkTarget, "/system/bin/toolbox")

        XCTAssertEqual(entries.first { $0.path == "etc/init.rc" }?.mode, 0o100644)
    }

    func testDefaultsMakeBinariesExecutableWhenZipLostModes() {
        var entries = [
            SystemImageEntry(path: "bin/servicemanager", mode: 0o100644, size: 4,
                             isDirectory: false, isSymlink: false),
            SystemImageEntry(path: "bin/keystore", mode: 0o100644, size: 4,
                             isDirectory: false, isSymlink: false),
            SystemImageEntry(path: "bin/su", mode: 0o100644, size: 4,
                             isDirectory: false, isSymlink: false),
            SystemImageEntry(path: "etc/hosts", mode: 0o100644, size: 4,
                             isDirectory: false, isSymlink: false),
            SystemImageEntry(path: "bin", mode: 0o040755, size: 0,
                             isDirectory: true, isSymlink: false),
        ]
        AndroidFilesystemPolicy.applyDefaults(to: &entries) { entry in
            if entry.path == "etc/hosts" { return Data("127.0.0.1 localhost\n".utf8) }
            return Data([0x7F, 0x45, 0x4C, 0x46])
        }

        XCTAssertEqual(entries.first { $0.path == "bin/servicemanager" }?.mode, 0o100755)
        XCTAssertEqual(entries.first { $0.path == "bin/servicemanager" }?.gid, 2000)
        XCTAssertEqual(entries.first { $0.path == "bin/keystore" }?.mode, 0o100755)
        XCTAssertEqual(entries.first { $0.path == "bin/su" }?.mode, 0o106755)
        XCTAssertEqual(entries.first { $0.path == "etc/hosts" }?.mode, 0o100644)
        XCTAssertEqual(entries.first { $0.path == "bin" }?.mode, 0o040755)
    }

    func testScriptReplayFindsRecoveryZipBinariesWithoutExecBits() throws {
        let names = ["system/bin/servicemanager", "system/bin/installd", "system/bin/keystore",
                     "META-INF/com/google/android/updater-script"]
        let script = """
        set_perm(0, 2000, 0755, "/system/bin/servicemanager");
        set_perm(0, 2000, 0755, "/system/bin/installd");
        set_perm(0, 2000, 0755, "/system/bin/keystore");
        """
        let entries = try GenericBootPipeline.systemEntries(
            names: names,
            attributes: { _ in 0o100644 << 16 },
            size: { _ in 4 },
            isDirectory: { _ in false },
            script: script,
            readArchive: { name in
                if name.hasSuffix("updater-script") { return Data(script.utf8) }
                return Data([0x7F, 0x45, 0x4C, 0x46])
            }
        )
        for path in ["bin/servicemanager", "bin/installd", "bin/keystore"] {
            let entry = try XCTUnwrap(entries.first { $0.path == path }, path)
            XCTAssertEqual(entry.mode, 0o100755, path)
            XCTAssertEqual(entry.gid, 2000, path)
        }
    }

    func testInitSanitizerRemovesNoexecAndCritical() {
        let script = """
        on fs
            mount ext4 /dev/block/mmcblk0p1 /system ro noexec,nosuid
        service servicemanager /system/bin/servicemanager
            class core
            critical
        """
        let clean = BootGlueBuilder.sanitizeInitRC(script, nonFatalCriticalServices: true)
        XCTAssertFalse(clean.contains("noexec"))
        XCTAssertTrue(clean.contains("nosuid"))
        XCTAssertFalse(clean.split(separator: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == "critical" })
    }

    func testNovaraSerialOutputGetsPermissionAndRecoveryDiagnosis() {
        let serial = """
        init: cannot execve('/system/bin/installd'): Permission denied
        init: cannot execve('/system/bin/keystore'): Permission denied
        init: waitpid returned pid 108, status = 00007f00
        init: critical process 'servicemanager' exited 4 times in 4 minutes; rebooting into recovery mode
        reboot: Restarting system with command 'recovery'
        """
        let diagnosis = BootFailureClassifier.classify(serial: serial)
        XCTAssertEqual(diagnosis?.permissionFailure?.path, "/system/bin/keystore")
        XCTAssertEqual(diagnosis?.power?.request, .recovery)
        XCTAssertTrue(diagnosis?.detail.contains("permissions") == true)
    }

    func testConsoleMirroringIsDeduplicated() {
        let raw = "init: starting service 'servicemanager'\ninit: starting service 'servicemanager'\ninit: starting service 'zygote'\n"
        XCTAssertEqual(BootLogDeduplicator.deduplicate(raw),
                       "init: starting service 'servicemanager'\ninit: starting service 'zygote'\n")
    }
}
