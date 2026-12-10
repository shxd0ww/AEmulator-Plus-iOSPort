// "System images": the firmware part of imported machines, kept in Documents/System so it shows up
// in Files and can be reused, exported or deleted. Mirrors the Android app's system manager.
import SwiftUI

struct SystemImagesView: View {
    @ObservedObject var model: LibraryModel
    @Environment(\.m3) private var m3
    var onClose: () -> Void

    @State private var items: [LibraryModel.SystemImage] = []
    @State private var confirmDelete: LibraryModel.SystemImage? = nil
    @State private var shareItem: ShareItem? = nil

    var body: some View {
        M3Sheet(title: L("system_images"), subtitle: L("system_images_sub"), onClose: onClose) {
            if items.isEmpty {
                M3Card {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(L("system_images_empty")).font(AppFont.bodyMedium).foregroundStyle(m3.onSurfaceVariant)
                        Text(model.systemRoot.path)
                            .font(AppFont.bodySmall)
                            .foregroundStyle(m3.onSurfaceVariant)
                            .textSelection(.enabled)
                    }
                }
            }
            ForEach(items) { item in
                M3Card {
                    M3ListRow(title: item.id,
                              subtitle: "\(formatBytes(item.bytes)) · \(item.modified.formatted(date: .abbreviated, time: .shortened))",
                              icon: "externaldrive") {
                        HStack(spacing: 6) {
                            M3IconButton(icon: "square.and.arrow.up", label: L("export")) {
                                shareItem = ShareItem(url: item.url)
                            }
                            M3IconButton(icon: "trash", label: L("delete")) {
                                confirmDelete = item
                            }
                        }
                    }
                }
            }
        }
        .onAppear { items = model.systemImages() }
        .sheet(item: $shareItem) { item in
            ShareSheet(items: [item.url])
        }
        .alert(item: $confirmDelete) { item in
            Alert(title: Text(L("delete")), message: Text(item.id),
                  primaryButton: .destructive(Text(L("delete"))) {
                      model.deleteSystemImage(item)
                      items = model.systemImages()
                  },
                  secondaryButton: .cancel(Text(L("cancel"))))
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct ShareItem: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}
