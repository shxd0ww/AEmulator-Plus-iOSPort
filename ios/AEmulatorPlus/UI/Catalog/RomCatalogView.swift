// ROM catalog (RomCatalog.kt, CatalogLoader.kt in the Android app): the index thread's list, with
// real downloads. A row shows the Android version and the architecture, then either a download with
// true byte progress (pause, resume, retry) or the manual-download notice for hosts that need a
// browser.
import SwiftUI
import UIKit

struct RomCatalogView: View {
    @Environment(\.m3) private var m3
    var onClose: () -> Void
    @EnvironmentObject private var model: LibraryModel

    @StateObject private var catalog = CatalogStore.shared
    @StateObject private var downloads = DownloadManager.shared

    @State private var sectionIndex: Int? = nil
    @State private var resolving: String? = nil
    @State private var error: String? = nil

    var body: some View {
        M3Sheet(title: L("catalog_title"), subtitle: subtitle, onClose: onClose) {
            if let error {
                Text(error).font(AppFont.bodyMedium).foregroundStyle(m3.error)
            }
            if let index = sectionIndex, index < catalog.sections.count {
                M3Button(title: L("catalog_back"), icon: "chevron.left", style: .text) { sectionIndex = nil }
                ForEach(catalog.sections[index].roms) { rom in
                    romCard(rom)
                }
            } else {
                if !catalog.source.isEmpty {
                    Text("\(L("catalog_source")): \(catalog.source)")
                        .font(AppFont.bodySmall)
                        .foregroundStyle(m3.onSurfaceVariant)
                        .textSelection(.enabled)
                }
                ForEach(Array(catalog.sections.enumerated()), id: \.offset) { offset, section in
                    M3ListRow(title: section.title,
                              subtitle: LP("catalog_rom_count", section.roms.count),
                              icon: "folder") {
                        Image(systemName: "chevron.right").foregroundStyle(m3.onSurfaceVariant)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { sectionIndex = offset }
                }
                if catalog.sections.isEmpty {
                    Text(L("catalog_empty")).font(AppFont.bodyMedium).foregroundStyle(m3.onSurfaceVariant)
                }
                if !activeDownloads.isEmpty {
                    M3SectionTitle(text: L("catalog_downloads"))
                    ForEach(activeDownloads) { item in
                        activeRow(item)
                    }
                }
            }
        }
        .onAppear {
            catalog.installEditableCopy()
            catalog.load()
        }
    }

    private var subtitle: String? {
        guard let index = sectionIndex, index < catalog.sections.count else { return nil }
        return catalog.sections[index].title
    }

    private var activeDownloads: [DownloadItem] {
        downloads.items.filter { $0.phase.isActive || $0.phase.isFailed || $0.phase == .paused }
    }

    // MARK: rows

    private func romCard(_ rom: CatalogRom) -> some View {
        M3Card(corner: AppShape.medium, padding: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(rom.name).font(AppFont.titleMedium).foregroundStyle(m3.onSurface)
                Text(rom.device).font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
                Text(rom.versionLabel).font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
                if let notes = rom.notes, !notes.isEmpty {
                    Text(notes).font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
                }
                if rom.isManual {
                    manualRow(rom)
                } else if let item = downloads.items.first(where: { $0.romId == rom.id }) {
                    stateRow(rom, item)
                } else if resolving == rom.id {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(L("catalog_resolving")).font(AppFont.bodySmall)
                    }
                } else {
                    M3Button(title: L("catalog_download"), icon: "arrow.down.circle", style: .tonal) {
                        begin(rom)
                    }
                }
            }
        }
    }

    private func manualRow(_ rom: CatalogRom) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("catalog_manual"))
                .font(AppFont.bodySmall)
                .foregroundStyle(m3.onSurfaceVariant)
            if let page = rom.pageURL {
                M3Button(title: L("catalog_open_page"), icon: "safari", style: .outlined) {
                    UIApplication.shared.open(page)
                }
            }
        }
    }

    @ViewBuilder private func stateRow(_ rom: CatalogRom, _ item: DownloadItem) -> some View {
        switch item.phase {
        case .queued, .downloading:
            VStack(alignment: .leading, spacing: 4) {
                M3Progress(value: item.fraction)
                HStack {
                    Text(byteText(item)).font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
                    Spacer()
                    M3Button(title: L("pause"), icon: "pause.fill", style: .text) {
                        downloads.pause(item)
                    }
                }
            }
        case .paused:
            VStack(alignment: .leading, spacing: 4) {
                M3Progress(value: item.fraction)
                Text(byteText(item)).font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
                HStack {
                    M3Button(title: L("resume"), icon: "play.fill", style: .tonal) { downloads.resume(item) }
                    M3Button(title: L("cancel"), style: .text) { downloads.cancel(item) }
                }
            }
        case .verifying:
            HStack(spacing: 8) {
                ProgressView()
                Text(L("catalog_verifying")).font(AppFont.bodySmall)
            }
        case .extracting:
            HStack(spacing: 8) {
                ProgressView()
                Text(L("catalog_extracting")).font(AppFont.bodySmall)
            }
        case .finished:
            Label(L("catalog_in_library"), systemImage: "checkmark.circle")
                .font(AppFont.bodySmall)
                .foregroundStyle(m3.primary)
        case .failed(let message):
            VStack(alignment: .leading, spacing: 4) {
                Text(message).font(AppFont.bodySmall).foregroundStyle(m3.error)
                M3Button(title: L("retry"), icon: "arrow.clockwise", style: .tonal) {
                    downloads.retry(item)
                }
            }
        }
    }

    private func activeRow(_ item: DownloadItem) -> some View {
        M3Card(corner: AppShape.medium, padding: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.romName).font(AppFont.titleSmall)
                if case .failed(let message) = item.phase {
                    Text(message).font(AppFont.bodySmall).foregroundStyle(m3.error)
                } else {
                    M3Progress(value: item.total > 0 ? item.fraction : nil)
                    Text(byteText(item)).font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
                }
            }
        }
    }

    private func byteText(_ item: DownloadItem) -> String {
        let received = ByteCountFormatter.string(fromByteCount: item.received, countStyle: .file)
        if item.total > 0 {
            let total = ByteCountFormatter.string(fromByteCount: item.total, countStyle: .file)
            return "\(received) / \(total)"
        }
        return received
    }

    // MARK: actions

    private func begin(_ rom: CatalogRom) {
        guard rom.directURL != nil else { return }
        error = nil
        resolving = rom.id
        Task {
            do {
                let url = try await LinkResolver.resolve(rom)
                await MainActor.run {
                    resolving = nil
                    downloads.start(url: url, fileName: rom.downloadName, sha256: rom.sha256,
                                    romName: rom.name, romId: rom.id)
                }
            } catch {
                await MainActor.run {
                    resolving = nil
                    self.error = error.localizedDescription
                }
            }
        }
    }
}
