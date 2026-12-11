import Foundation
import AEmulatorCore

let arguments = CommandLine.arguments
let fixture = URL(fileURLWithPath: arguments.count > 1 ? arguments[1] : "ios/AEmulatorCore/Tests/AEmulatorCoreTests/Fixtures/oem-trap.zip")
let output = URL(fileURLWithPath: arguments.count > 2 ? arguments[2] : "build/compat-fixture-bundle", isDirectory: true)
try? FileManager.default.removeItem(at: output)
let report = try RomInspector.inspect(url: fixture)
let manifest = try BootGlueBuilder.build(romURL: fixture, report: report, outputDirectory: output)
let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
encoder.dateEncodingStrategy = .iso8601
print(String(decoding: try encoder.encode(report), as: UTF8.self))
print("bundle: \(output.path)")
print("fingerprint: \(manifest.fingerprint)")
print("tier: \(report.compatibility.rawValue)")
print("disabled services: \(manifest.disabledServices.map(\.name).joined(separator: ", "))")
