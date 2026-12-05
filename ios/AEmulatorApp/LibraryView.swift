import SwiftUI
import UIKit
import UniformTypeIdentifiers
import AEmulatorCore

struct LibraryView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var romForNewFolder: Rom?
    @State private var renamingFolder: RomFolder?
    @State private var renameText = ""
    @State private var draggedID: UUID?
    @State private var editingRom: Rom?

    private var rootRoms: [Rom] { model.library.roms(in: nil) }

    var body: some View {
        NavigationStack {
            Group {
                if model.library.roms.isEmpty && model.library.folders.isEmpty {
                    emptyLibrary
                } else if model.layout == .list {
                    listView
                } else {
                    gridView
                }
            }
            .navigationTitle("Library")
            .toolbar { toolbar }
            .overlay(alignment: .bottomTrailing) { galleryButton }
            .sheet(isPresented: $model.isGalleryPresented) {
                RomGalleryView()
                    .environmentObject(model)
            }
            .sheet(item: $editingRom) { rom in
                RomEditorView(rom: rom)
                    .environmentObject(model)
            }
            .alert("New folder", isPresented: $showNewFolder) {
                TextField("Folder name", text: $newFolderName)
                Button("Cancel", role: .cancel) { resetNewFolder() }
                Button("Create") { createFolder() }
            } message: {
                Text("Group ROMs into a named folder. Drop a ROM on it later, or use its menu.")
            }
            .alert("Rename folder", isPresented: renameAlertBinding) {
                TextField("Folder name", text: $renameText)
                Button("Cancel", role: .cancel) { renamingFolder = nil }
                Button("Rename") {
                    if let folder = renamingFolder, !renameText.isEmpty {
                        model.library.renameFolder(folder.id, to: renameText)
                    }
                    renamingFolder = nil
                }
            }
        }
    }

    private var renameAlertBinding: Binding<Bool> {
        Binding(
            get: { renamingFolder != nil },
            set: { if !$0 { renamingFolder = nil } }
        )
    }

    // MARK: Empty state and gallery button

    private var emptyLibrary: some View {
        VStack(spacing: 14) {
            Image(systemName: "square.stack.3d.up.slash")
                .font(.system(size: 46))
                .foregroundStyle(.secondary)
            Text("No ROMs yet")
                .font(.title3.weight(.semibold))
            Text("Open the ROM gallery to import an Android ROM. Nothing is preloaded.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
            Button {
                model.isGalleryPresented = true
            } label: {
                Label("Open ROM gallery", systemImage: "square.grid.2x2")
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemGroupedBackground))
    }

    private var galleryButton: some View {
        Button {
            model.isGalleryPresented = true
        } label: {
            Image(systemName: "square.grid.2x2.fill")
                .font(.title2)
                .foregroundStyle(.white)
                .frame(width: 56, height: 56)
                .background(Circle().fill(.tint))
                .shadow(color: .black.opacity(0.25), radius: 8, y: 4)
        }
        .padding(.trailing, 20)
        .padding(.bottom, 20)
        .accessibilityLabel("ROM gallery")
        .accessibilityHint("Browse, import and launch Android ROMs")
    }

    // MARK: List

    private var listView: some View {
        List {
            Section {
                if rootRoms.isEmpty {
                    Text("No ROMs at the top level").foregroundStyle(.secondary)
                }
                ForEach(rootRoms) { rom in
                    RomRow(rom: rom, onBoot: { model.launch(rom) })
                        .contextMenu { contextMenu(for: rom) }
                }
                .onMove { model.move(within: rootRoms, fromOffsets: $0, toOffset: $1) }
                .onDelete { offsets in
                    offsets.map { rootRoms[$0].id }.forEach { model.library.removeRom(id: $0) }
                }
            } header: {
                Label("All ROMs", systemImage: "square.stack.3d.up")
            }

            ForEach(model.library.folders) { folder in
                folderSection(folder)
            }
        }
        .listStyle(.insetGrouped)
    }

    @ViewBuilder
    private func folderSection(_ folder: RomFolder) -> some View {
        let roms = model.library.roms(in: folder.id)
        Section {
            if roms.isEmpty {
                Text("Empty folder").foregroundStyle(.secondary)
            }
            ForEach(roms) { rom in
                RomRow(rom: rom, onBoot: { model.launch(rom) })
                    .contextMenu { contextMenu(for: rom) }
            }
            .onMove { model.move(within: roms, fromOffsets: $0, toOffset: $1) }
        } header: {
            HStack {
                Label(folder.name, systemImage: "folder")
                Spacer()
                Text("\(roms.count)")
                    .foregroundStyle(.secondary)
                Menu {
                    Button("Rename…") {
                        renameText = folder.name
                        renamingFolder = folder
                    }
                    Button(role: .destructive) {
                        model.library.deleteFolder(folder.id)
                    } label: {
                        Label("Delete folder", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
    }

    // MARK: Grid

    private var gridView: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 14)], spacing: 14) {
                ForEach(model.library.roms) { rom in
                    RomCard(rom: rom, onBoot: { model.launch(rom) })
                        .onDrag {
                            draggedID = rom.id
                            return NSItemProvider(object: rom.id.uuidString as NSString)
                        }
                        .onDrop(
                            of: [UTType.text],
                            delegate: RomGridDropDelegate(
                                target: rom,
                                library: $model.library,
                                dragged: $draggedID
                            )
                        )
                        .contextMenu { contextMenu(for: rom) }
                }
            }
            .padding()
        }
    }

    // MARK: Menu / actions

    @ViewBuilder
    private func contextMenu(for rom: Rom) -> some View {
        Button {
            editingRom = rom
        } label: {
            Label("Edit ROM", systemImage: "slider.horizontal.3")
        }
        Button {
            model.launch(rom)
        } label: {
            Label("Boot Image", systemImage: "play.fill")
        }
        Divider()
        moveMenu(for: rom)
    }

    @ViewBuilder
    private func moveMenu(for rom: Rom) -> some View {
        Menu("Move to folder") {
            Button("Library (top level)") { model.moveToFolder(rom.id, folder: nil) }
            ForEach(model.library.folders) { folder in
                Button(folder.name) { model.moveToFolder(rom.id, folder: folder.id) }
            }
            Divider()
            Button("New folder…") {
                romForNewFolder = rom
                newFolderName = ""
                showNewFolder = true
            }
        }
        Divider()
        Button(role: .destructive) {
            model.library.removeRom(id: rom.id)
        } label: {
            Label("Delete ROM", systemImage: "trash")
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            EditButton()
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            Picker("Layout", selection: $model.layout) {
                ForEach(LibraryLayout.allCases) { layout in
                    Label(layout.title, systemImage: layout.symbol).tag(layout)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 110)

            Menu {
                Button {
                    newFolderName = ""
                    romForNewFolder = nil
                    showNewFolder = true
                } label: {
                    Label("New folder", systemImage: "folder.badge.plus")
                }
                Button {
                    model.isGalleryPresented = true
                } label: {
                    Label("ROM gallery", systemImage: "square.grid.2x2")
                }
            } label: {
                Image(systemName: "plus")
            }
        }
    }

    private func createFolder() {
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { resetNewFolder(); return }
        let folder = model.library.addFolder(named: name)
        if let rom = romForNewFolder {
            model.moveToFolder(rom.id, folder: folder.id)
        }
        resetNewFolder()
    }

    private func resetNewFolder() {
        showNewFolder = false
        newFolderName = ""
        romForNewFolder = nil
    }
}

// MARK: - Rows and cards

private struct RomRow: View {
    let rom: Rom
    let onBoot: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "iphone.gen3")
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(rom.name).font(.body)
                HStack(spacing: 6) {
                    Text(rom.format.displayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let tier = rom.compatTier {
                        Text(tier.title)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(CompatTierStyle.color(for: tier))
                    }
                }
            }
            Spacer()
            if rom.format.isBootableFirmware {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(.green)
                    .font(.caption)
            }
            Button(action: onBoot) {
                Image(systemName: "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.tint)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Boot \(rom.name)")
            .accessibilityHint("Starts this ROM in the QEMU engine")
        }
        .padding(.vertical, 2)
    }
}

private struct RomCard: View {
    let rom: Rom
    let onBoot: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            RoundedRectangle(cornerRadius: 14)
                .fill(.thinMaterial)
                .frame(height: 96)
                .overlay {
                    Image(systemName: "iphone.gen3")
                        .font(.system(size: 34))
                        .foregroundStyle(.tint)
                }
                .overlay(alignment: .topTrailing) {
                    Button(action: onBoot) {
                        Image(systemName: "play.circle.fill")
                            .font(.title2)
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, .black.opacity(0.45))
                            .padding(6)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Boot \(rom.name)")
                    .accessibilityHint("Starts this ROM in the QEMU engine")
                }
            Text(rom.name).font(.subheadline.weight(.medium)).lineLimit(2)
            HStack(spacing: 6) {
                Text(rom.format.displayName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let tier = rom.compatTier {
                    Text(tier.title)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(CompatTierStyle.color(for: tier))
                        .lineLimit(1)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 18).fill(Color(.secondarySystemBackground)))
    }
}

private struct RomGridDropDelegate: DropDelegate {
    let target: Rom
    @Binding var library: RomLibrary
    @Binding var dragged: UUID?

    func dropEntered(info: DropInfo) {
        guard let dragged, dragged != target.id,
              let from = library.roms.firstIndex(where: { $0.id == dragged }),
              let to = library.roms.firstIndex(where: { $0.id == target.id }) else { return }
        library.moveRoms(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        dragged = nil
        return true
    }
}


private enum CompatTierStyle {
    static func color(for tier: CompatTier) -> Color {
        switch tier {
        case .bootsToHome: return .green
        case .bootsWithIssues: return .orange
        case .bootsToRecovery: return .yellow
        case .doesNotBoot: return .red
        case .unsupported: return .secondary
        case .untested: return .blue
        }
    }
}
