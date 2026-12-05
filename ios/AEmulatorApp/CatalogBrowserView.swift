import SwiftUI
import AEmulatorCore

/// Category index: one row per variant (AOSP, Samsung, HTC, MIUI, …).
struct CatalogBrowserView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if model.catalog.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "tray")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("Catalog unavailable")
                    .font(.headline)
                Text("The bundled catalog could not be read.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(model.catalog) { variant in
                    NavigationLink {
                        CatalogVariantView(variant: variant)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(variant.name)
                                .font(.headline)
                            Text("\(variant.romCount) ROMs · \(variant.categories.count) categories")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .listStyle(.insetGrouped)
        }
    }
}

/// One variant, with a section per version category.
struct CatalogVariantView: View {
    let variant: CatalogVariant

    var body: some View {
        List {
            ForEach(variant.categories) { category in
                Section(category.displayName) {
                    ForEach(category.roms) { entry in
                        CatalogEntryRow(entry: entry)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(variant.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct CatalogEntryRow: View {
    let entry: CatalogEntry
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name)
                    .font(.body)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let size = entry.displaySize {
                    Text(size)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                if let notes = entry.notes, !notes.isEmpty {
                    Text(notes)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                downloadState
            }
            Spacer(minLength: 8)
            controls
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var downloadState: some View {
        if let state = model.downloads[entry.id] {
            switch state.phase {
            case .downloading:
                VStack(alignment: .leading, spacing: 4) {
                    if let fraction = state.fraction {
                        ProgressView(value: fraction)
                            .tint(.accentColor)
                    } else {
                        ProgressView()
                    }
                    HStack(spacing: 4) {
                        if let percent = state.percent {
                            Text("\(percent)%")
                        }
                        Text(bytesText(state))
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
                .padding(.top, 3)
            case .completed:
                Label("Downloaded", systemImage: "checkmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(.green)
            case .failed:
                Text(state.message ?? "Download failed")
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
        }
    }

    @ViewBuilder
    private var controls: some View {
        if model.downloads[entry.id]?.phase == .completed {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(.green)
                .accessibilityLabel("Downloaded")
        } else {
            if let url = entry.url {
                Link(destination: url) {
                    Image(systemName: "safari")
                        .font(.title3)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Open \(entry.name) in the browser")
            }
            if model.downloads[entry.id]?.phase == .downloading {
                Button {
                    model.cancelDownload(entry)
                } label: {
                    Image(systemName: "xmark.circle")
                        .font(.title3)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Cancel \(entry.name)")
            } else {
                Button {
                    model.download(entry)
                } label: {
                    Image(systemName: entry.url == nil ? "xmark.circle" : "arrow.down.circle")
                        .font(.title3)
                }
                .buttonStyle(.borderless)
                .disabled(entry.url == nil)
                .accessibilityLabel("Download \(entry.name)")
            }
        }
    }

    private var subtitle: String {
        [entry.device, entry.romVersion]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    private func bytesText(_ state: DownloadProgress) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        if let total = state.totalBytes {
            return "\(formatter.string(fromByteCount: state.receivedBytes)) / \(formatter.string(fromByteCount: total))"
        }
        return formatter.string(fromByteCount: state.receivedBytes)
    }
}
