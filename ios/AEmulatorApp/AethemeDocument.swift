import SwiftUI
import UniformTypeIdentifiers
import AEmulatorCore

/// Bridges `Aetheme` to SwiftUI's file exporter/importer so themes can be shared
/// as `.aetheme` files.
struct AethemeDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    var theme: Aetheme

    init(theme: Aetheme) {
        self.theme = theme
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        theme = try AethemeCodec.decode(data)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: try AethemeCodec.encode(theme))
    }
}
