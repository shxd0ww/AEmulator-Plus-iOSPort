// Download ROMs (RomCatalogActivity.kt): sections → version folders → ROM cards, the layout the
// Android app draws. Every card downloads inside the app: the link is resolved by LinkResolver, the
// bytes stream to disk with real progress, speed and time left, and the finished file goes through
// the importer into the library. Nothing here opens a browser, the repository or the share sheet.
import SwiftUI
import UIKit

struct RomCatalogView: View {
    @Environment(\.m3) private var m3
    var onClose: () -> Void
    @EnvironmentObject private var model: LibraryModel

    @StateObject private var catalog = CatalogStore.shared
    @StateObject private var downloads = DownloadManager.shared

    @State private var sectionIndex: Int? = nil
    @State private var subIndex: Int? = nil
    @State private var searching = false
    @State private var query = ""
    @State private var resolving: String? = nil
    @State private var error: String? = nil
    @State private var dialogHidden = false

    var body: some View {
        M3Sheet(title: L("catalog_title"), subtitle: subtitle, onClose: onClose) {
            header
            if let error {
                M3Card(corner: AppShape.medium, padding: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(error).font(AppFont.bodySmall).foregroundStyle(m3.error)
                        M3Button(title: L("catalog_retry"), icon: "arrow.clockwise", style: .text) {
                            self.error = nil
                        }
                    }
                }
            }
            if searching {
                searchList
            } else if let index = sectionIndex, index < catalog.sections.count {
                sectionList(catalog.sections[index])
            } else {
                sectionIndexList
            }
        }
        .onAppear {
            catalog.installEditableCopy()
            catalog.load()
        }
    }

    // MARK: header

    private var subtitle: String? {
        if searching { return L("catalog_search") }
        guard let index = sectionIndex, index < catalog.sections.count else { return nil }
        let section = catalog.sections[index]
        if let sub = subIndex, sub < section.subsections.count { return section.subsections[sub].name }
        return section.name
    }

    private var header: some View {
        HStack(spacing: 8) {
            if searching {
                M3Button(title: L("catalog_search_close"), icon: "xmark", style: .text) {
                    searching = false
                    query = ""
                }
            } else if sectionIndex != nil {
                M3Button(title: L("catalog_back"), icon: "chevron.left", style: .text) {
                    if subIndex != nil { subIndex = nil } else { sectionIndex = nil }
                }
            }
            Spacer()
            if !searching {
                M3Button(title: L("catalog_search"), icon: "magnifyingglass", style: .text) {
                    searching = true
                }
            }
        }
        .padding(.bottom, 2)
    }

    // MARK: sections

    private var sectionIndexList: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !catalog.source.isEmpty {
                Text("\(L("catalog_source")): \(catalog.source)")
                    .font(AppFont.bodySmall)
                    .foregroundStyle(m3.onSurfaceVariant)
                    .textSelection(.enabled)
            }
            ForEach(Array(catalog.sections.enumerated()), id: \.offset) { offset, section in
                M3Card(corner: AppShape.medium, padding: 12) {
                    Button {
                        sectionIndex = offset
                        subIndex = nil
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "folder").font(.system(size: 20))
                                .foregroundStyle(m3.onSurfaceVariant).frame(width: 26)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(section.name).font(AppFont.titleMedium).foregroundStyle(m3.onSurface)
                                Text(section.romCount == 0 ? L("catalog_empty")
                                     : LP("catalog_rom_count", section.romCount))
                                    .font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
                                if !section.comment.isEmpty {
                                    Text(section.comment).font(AppFont.bodySmall)
                                        .foregroundStyle(m3.onSurfaceVariant).lineLimit(2)
                                }
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right").foregroundStyle(m3.onSurfaceVariant)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
            if catalog.sections.isEmpty {
                Text(L("catalog_empty")).font(AppFont.bodyMedium).foregroundStyle(m3.onSurfaceVariant)
            }
            if !activeDownloads.isEmpty {
                M3SectionTitle(text: L("catalog_downloads"))
                ForEach(activeDownloads) { item in activeRow(item) }
            }
        }
    }

    // MARK: one section

    @ViewBuilder private func sectionList(_ section: CatalogSection) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if subIndex == nil {
                if !section.comment.isEmpty {
                    Text(section.comment).font(AppFont.bodyMedium).foregroundStyle(m3.onSurfaceVariant)
                }
                ForEach(Array(section.subsections.enumerated()), id: \.offset) { offset, sub in
                    M3Card(corner: AppShape.medium, padding: 12) {
                        Button { subIndex = offset } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "folder").font(.system(size: 20))
                                    .foregroundStyle(m3.onSurfaceVariant).frame(width: 26)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(sub.name).font(AppFont.titleMedium).foregroundStyle(m3.onSurface)
                                    Text(LP("catalog_rom_count", sub.roms.count))
                                        .font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
                                }
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right").foregroundStyle(m3.onSurfaceVariant)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                ForEach(section.roms) { rom in romCard(rom) }
            } else if let sub = subIndex, sub < section.subsections.count {
                ForEach(section.subsections[sub].roms) { rom in romCard(rom) }
            }
            if section.romCount == 0 {
                Text(L("catalog_empty")).font(AppFont.bodyMedium).foregroundStyle(m3.onSurfaceVariant)
            }
        }
    }

    // MARK: search

    private var searchList: some View {
        VStack(alignment: .leading, spacing: 10) {
            M3TextField(label: L("catalog_search"), text: $query)
            let hits = catalog.search(query)
            if !query.trimmingCharacters(in: .whitespaces).isEmpty {
                Text(LP("catalog_search_results", hits.count))
                    .font(AppFont.labelLarge).foregroundStyle(m3.onSurfaceVariant)
            }
            ForEach(hits) { rom in romCard(rom) }
        }
    }

    // MARK: ROM card (SubmittedRomCard / CatalogRomCard)

    private func romCard(_ rom: CatalogRom) -> some View {
        M3Card(corner: AppShape.medium, padding: 12) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(rom.name.isEmpty ? rom.device : rom.name)
                        .font(AppFont.titleMedium).foregroundStyle(m3.onSurface)
                    if !rom.device.isEmpty && !rom.name.isEmpty {
                        Text(rom.device).font(AppFont.bodySmall).foregroundStyle(m3.onSurface)
                    }
                    if !rom.romVersion.isEmpty {
                        Text(rom.romVersion).font(AppFont.bodySmall).foregroundStyle(m3.onSurface)
                    }
                    if !rom.versionLabel.isEmpty {
                        Text(rom.versionLabel).font(AppFont.bodySmall)
                            .foregroundStyle(m3.onSurfaceVariant)
                    }
                    if !rom.emulatorVersion.isEmpty {
                        Text("\(L("catalog_tested_on")) \(rom.emulatorVersion)")
                            .font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
                    }
                    if !rom.notes.isEmpty {
                        Text(rom.notes).font(AppFont.bodySmall).foregroundStyle(m3.onSurface)
                    }
                    if !rom.submittedBy.isEmpty {
                        Text("\(L("catalog_submitted_by")) \(rom.submittedBy)")
                            .font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
                    }
                    stateRow(rom)
                }
                Spacer(minLength: 0)
                actions(rom)
            }
        }
    }

    private func actions(_ rom: CatalogRom) -> some View {
        VStack(spacing: 2) {
            Button { begin(rom) } label: {
                Image(systemName: "arrow.down.circle").font(.system(size: 22))
                    .foregroundStyle(m3.primary).frame(width: 40, height: 40)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(L("catalog_download")) \(rom.name)")
            Button {
                UIPasteboard.general.string = rom.url
                error = L("catalog_link_copied")
            } label: {
                Image(systemName: "doc.on.doc").font(.system(size: 18))
                    .foregroundStyle(m3.onSurfaceVariant).frame(width: 40, height: 36)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("catalog_copy_link"))
        }
    }

    @ViewBuilder private func stateRow(_ rom: CatalogRom) -> some View {
        if resolving == rom.id {
            HStack(spacing: 8) {
                ProgressView()
                Text(L("catalog_resolving")).font(AppFont.bodySmall)
                    .foregroundStyle(m3.onSurfaceVariant)
            }
        } else if let item = downloads.items.first(where: { $0.romId == rom.id }) {
            switch item.phase {
            case .queued, .downloading, .paused:
                VStack(alignment: .leading, spacing: 4) {
                    M3Progress(value: item.total > 0 ? item.fraction : nil)
                    HStack(spacing: 8) {
                        Text(byteText(item)).font(AppFont.bodySmall)
                            .foregroundStyle(m3.onSurfaceVariant)
                        if item.phase == .paused {
                            M3Button(title: L("resume"), icon: "play.fill", style: .text) { downloads.resume(item) }
                        } else {
                            M3Button(title: L("pause"), icon: "pause.fill", style: .text) { downloads.pause(item) }
                        }
                        M3Button(title: L("cancel"), style: .text) { downloads.cancel(item) }
                    }
                }
            case .verifying, .extracting:
                HStack(spacing: 8) {
                    ProgressView()
                    Text(item.phase == .verifying ? L("catalog_verifying") : L("catalog_extracting"))
                        .font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
                }
            case .finished:
                Label(L("catalog_in_library"), systemImage: "checkmark.circle")
                    .font(AppFont.bodySmall).foregroundStyle(m3.primary)
            case .failed(let message):
                VStack(alignment: .leading, spacing: 4) {
                    Text(message).font(AppFont.bodySmall).foregroundStyle(m3.error)
                    M3Button(title: L("retry"), icon: "arrow.clockwise", style: .tonal) {
                        downloads.retry(item)
                    }
                }
            }
        }
    }

    private func activeRow(_ item: DownloadItem) -> some View {
        M3Card(corner: AppShape.medium, padding: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.romName).font(AppFont.titleSmall).foregroundStyle(m3.onSurface)
                if case .failed(let message) = item.phase {
                    Text(message).font(AppFont.bodySmall).foregroundStyle(m3.error)
                } else {
                    M3Progress(value: item.total > 0 ? item.fraction : nil)
                    Text(byteText(item)).font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant)
                }
            }
        }
    }

    private var activeDownloads: [DownloadItem] {
        downloads.items.filter { $0.phase.isActive || $0.phase.isFailed || $0.phase == .paused }
    }

    private func byteText(_ item: DownloadItem) -> String {
        let received = ByteCountFormatter.string(fromByteCount: item.received, countStyle: .file)
        var text = received
        if item.total > 0 {
            text += " / " + ByteCountFormatter.string(fromByteCount: item.total, countStyle: .file)
            text += " · " + "\(Int((item.fraction * 100).rounded()))%"
        }
        if item.speed > 0 {
            text += " · " + ByteCountFormatter.string(fromByteCount: item.speed, countStyle: .file) + "/s"
        }
        if let remaining = item.remaining {
            text += " · " + L("catalog_time_left") + " " + durationText(remaining)
        }
        return text
    }

    private func durationText(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total >= 3600 { return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60) }
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    // MARK: download

    private func begin(_ rom: CatalogRom) {
        guard rom.hasLink else {
            error = L("catalog_no_url")
            return
        }
        error = nil
        resolving = rom.id
        Task {
            do {
                let resolution = try await LinkResolver.resolve(rom)
                await MainActor.run {
                    resolving = nil
                    let item = downloads.start(url: resolution.url, fileName: rom.downloadName,
                                               sha256: rom.sha256, romName: rom.name, romId: rom.id,
                                               transform: resolution.transform)
                    dialogHidden = false
                    _ = item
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
