// The firmware library: the Android app's Home screen (Home.kt, MainActivity.kt).
import SwiftUI
import UniformTypeIdentifiers

private struct ScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }

}

struct LibraryView: View {
    @EnvironmentObject private var model: LibraryModel
    @EnvironmentObject private var prefs: AppPrefs
    @Environment(\.m3) private var m3

    @State private var collapsed = false
    @State private var addMenu = false
    @State private var importPicker = false
    @State private var showHelp = false
    @State private var showSettings = false
    @State private var showCatalog = false
    @State private var showLibrary = false
    @State private var showSystemImages = false
    @State private var snack: String? = nil

    @State private var settingsFor: GuestImage? = nil
    @State private var deleteFor: GuestImage? = nil
    @State private var resetFor: GuestImage? = nil
    @State private var renameFor: GuestImage? = nil
    @State private var containerFor: GuestImage? = nil
    @State private var moveFor: GuestImage? = nil
    @State private var newFolderFor: GuestImage? = nil
    @State private var renameFolder: LibFolder? = nil
    @State private var deleteFolderFor: LibFolder? = nil
    @State private var renameText = ""
    @State private var folderName = ""
    @State private var containerName = ""
    @State private var copyData = false

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            m3.background.ignoresSafeArea()
            VStack(spacing: 0) {
                M3TopBar(title: "AEmulator Plus", collapsed: collapsed) {
                    M3IconButton(icon: "list.bullet", label: L("catalog_title")) { showCatalog = true }
                    M3IconButton(icon: "info.circle", label: L("help")) { showHelp = true }
                    M3IconButton(icon: "gearshape", label: L("settings")) { showSettings = true }
                }
                ScrollView {
                    VStack(spacing: 0) {
                        GeometryReader { proxy in
                            Color.clear.preference(key: ScrollOffsetKey.self,
                                                   value: proxy.frame(in: .named("library")).minY)
                        }
                        .frame(height: 0)
                        content
                    }
                }
                .coordinateSpace(name: "library")
                .onPreferenceChange(ScrollOffsetKey.self) { value in
                    withAnimation(.easeOut(duration: 0.15)) { collapsed = value < -30 }
                }
            }
            fab
        }
        .fileImporter(isPresented: $importPicker, allowedContentTypes: [.item],
                      allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { model.importFiles(urls) }
        }
        .sheet(isPresented: $showHelp) {
            HelpSheet(onClose: { showHelp = false })
        }
        .sheet(isPresented: $showSettings) {
            AppSettingsView().environmentObject(prefs)
        }
        .sheet(isPresented: $showCatalog) {
            RomCatalogView(onClose: { showCatalog = false })
        }
        .sheet(isPresented: $showSystemImages) {
            SystemImagesView(model: model, onClose: { showSystemImages = false })
        }
        .sheet(isPresented: $showLibrary) {
            LibrarySheet(model: model, onClose: { showLibrary = false },
                         onImport: { showLibrary = false; importPicker = true })
        }
        .sheet(item: $settingsFor) { image in
            SettingsSheet(image: image, onClose: { settingsFor = nil }) { settings, name in
                model.updateSettings(image, settings: settings, name: name)
                settingsFor = nil
            }
        }
        .alert(L("heal_title"), isPresented: Binding(
            get: { model.healMessage != nil },
            set: { if !$0 { model.healMessage = nil } }
        )) {
            Button(L("ok")) { model.healMessage = nil }
            Button(L("export_log")) { exportLog() }
        } message: {
            Text(model.healMessage ?? "")
        }
        .fullScreenCover(item: $model.activeImage) { image in
            VmView(image: image)
        }
        .overlay { dialogs }
        .overlay(alignment: .bottom) {
            if let snack {
                M3Snackbar(text: snack)
                    .padding(.bottom, 96)
                    .transition(.opacity)
                    .onAppear {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                            withAnimation { self.snack = nil }
                        }
                    }
            }
        }
    }

    // MARK: content

    @ViewBuilder private var content: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 148), spacing: 12)], spacing: 12) {
            if model.importState.active || model.importState.error != nil || model.importState.done != nil {
                ImportCard(state: model.importState,
                           onCancel: model.cancelImport,
                           onDismiss: model.dismissImport)
                    .gridCellColumns(2)
            }
            if model.images.isEmpty && !model.importState.active {
                EmptyState(onHelp: { showHelp = true })
                    .gridCellColumns(2)
            }
            ForEach(model.rows()) { row in
                switch row {
                case .folder(let folder):
                    FolderHeader(folder: folder,
                                 onToggle: { model.toggleFolder(folder.id) },
                                 onRename: { renameText = folder.name; renameFolder = folder },
                                 onDelete: { deleteFolderFor = folder },
                                 onNewFolder: { newFolderFor = nil; folderName = ""; renameFolder = nil })
                        .gridCellColumns(2)
                case .rom(let image, let folderId):
                    MachineCard(image: image,
                                baseName: model.images.first(where: { $0.id == image.baseId })?.name,
                                active: model.runningIds.contains(image.id),
                                inFolder: folderId != nil,
                                onStart: { Task { await model.open(image) } },
                                onSettings: { settingsFor = image },
                                onRename: { renameText = image.name; renameFor = image },
                                onNewMachine: { containerName = image.name; copyData = false; containerFor = image },
                                onMoveToSystem: {
                                    model.moveToSystem(image) { error in
                                        snack = error ?? LF("moved_to_system", image.name)
                                    }
                                },
                                onReset: { resetFor = image },
                                onDelete: { deleteFor = image },
                                onMoveToFolder: { moveFor = image },
                                onMoveEarlier: { move(image, offset: -1) },
                                onMoveLater: { move(image, offset: 1) },
                                onDrag: { image.id })
                        .onDrop(of: [.text], delegate: RomDropDelegate(target: image.id, model: model))
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 120)
    }

    private func move(_ image: GuestImage, offset: Int) {
        guard let index = model.layout.order.firstIndex(of: image.id) else { return }
        let target = index + offset
        guard target >= 0, target < model.layout.order.count else { return }
        let before = offset < 0 ? model.layout.order[index - 1] : nil
        model.layout.order.removeAll { $0 == image.id }
        if let before, let at = model.layout.order.firstIndex(of: before) {
            model.layout.order.insert(image.id, at: offset < 0 ? at : at + 1)
        } else {
            model.layout.order.insert(image.id, at: min(target, model.layout.order.count))
        }
        model.save()
    }

    // MARK: floating action button (M3 Expressive FAB menu)

    private var fab: some View {
        VStack(alignment: .trailing, spacing: 10) {
            if addMenu {
                fabItem(L("add_import"), "doc.badge.plus") { addMenu = false; importPicker = true }
                fabItem(L("catalog_title"), "list.bullet.rectangle") { addMenu = false; showCatalog = true }
                fabItem(L("lib_title"), "shippingbox") { addMenu = false; showLibrary = true }
                fabItem(L("system_images"), "externaldrive") { addMenu = false; showSystemImages = true }
                fabItem(L("folder_new"), "folder.badge.plus") { addMenu = false; newFolderFor = nil; folderName = ""; renameFolder = nil }
            }
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) { addMenu.toggle() }
            } label: {
                Image(systemName: addMenu ? "xmark" : "plus")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundStyle(m3.onPrimaryContainer)
                    .frame(width: 64, height: 64)
                    .background(m3.primaryContainer)
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("add_firmware"))
        }
        .padding(20)
    }

    private func fabItem(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon).font(.system(size: 15, weight: .medium))
                Text(title).font(AppFont.labelLarge)
            }
            .foregroundStyle(m3.onSurface)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(m3.surfaceContainerHigh)
            .clipShape(Capsule())
            .shadow(color: .black.opacity(0.12), radius: 4, y: 2)
        }
        .buttonStyle(.plain)
    }

    // MARK: dialogs

    @ViewBuilder private var dialogs: some View {
        if let image = deleteFor {
            dialogOverlay {
                M3Dialog(title: LF("delete_title", image.name),
                         confirmTitle: L("delete"), dismissTitle: L("cancel"), destructive: true,
                         confirm: { model.delete(image); deleteFor = nil },
                         dismiss: { deleteFor = nil }) {
                    Text(LF("delete_text", ByteCountFormatter.string(fromByteCount: image.sizeBytes, countStyle: .file)))
                }
            }
        }
        if let image = resetFor {
            dialogOverlay {
                M3Dialog(title: LF("reset_title", image.name),
                         confirmTitle: L("reset_data"), dismissTitle: L("cancel"), destructive: true,
                         confirm: { model.resetData(image); resetFor = nil },
                         dismiss: { resetFor = nil }) {
                    Text(L("reset_text"))
                }
            }
        }
        if let image = renameFor {
            dialogOverlay {
                M3Dialog(title: L("rename"), confirmTitle: L("save"), dismissTitle: L("cancel"),
                         confirm: { model.rename(image, to: renameText); renameFor = nil },
                         dismiss: { renameFor = nil }) {
                    M3TextField(label: L("name"), text: $renameText)
                }
            }
        }
        if let image = containerFor {
            dialogOverlay {
                M3Dialog(title: L("add_container"), confirmTitle: L("container_create"), dismissTitle: L("cancel"),
                         confirm: {
                             model.newMachine(from: image, copyData: copyData, name: containerName)
                             containerFor = nil
                         },
                         dismiss: { containerFor = nil }) {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(L("add_container_sub"))
                        M3TextField(label: L("name"), text: $containerName)
                        M3SwitchRow(title: L("container_copy_data"), isOn: $copyData)
                    }
                }
            }
        }
        if let folder = renameFolder {
            dialogOverlay {
                M3Dialog(title: L("folder_rename"), confirmTitle: L("save"), dismissTitle: L("cancel"),
                         confirm: { model.renameFolder(folder.id, to: renameText); renameFolder = nil },
                         dismiss: { renameFolder = nil }) {
                    M3TextField(label: L("name"), text: $renameText)
                }
            }
        }
        if isCreatingFolder {
            dialogOverlay {
                M3Dialog(title: L("folder_new"), confirmTitle: L("save"), dismissTitle: L("cancel"),
                         confirm: {
                             model.createFolder(name: folderName, rom: newFolderFor?.id)
                             isCreatingFolder = false
                             newFolderFor = nil
                         },
                         dismiss: { isCreatingFolder = false; newFolderFor = nil }) {
                    M3TextField(label: L("name"), text: $folderName, supporting: L("folder_default_name"))
                }
            }
        }
        if let folder = deleteFolderFor {
            dialogOverlay {
                M3Dialog(title: L("folder_delete"),
                         confirmTitle: L("delete"), dismissTitle: L("cancel"), destructive: true,
                         confirm: { model.deleteFolder(folder.id); deleteFolderFor = nil },
                         dismiss: { deleteFolderFor = nil }) {
                    Text(folder.name)
                }
            }
        }
        if let image = moveFor {
            dialogOverlay {
                VStack(alignment: .leading, spacing: 12) {
                    Text(L("folder_move")).font(AppFont.headlineSmall).foregroundStyle(m3.onSurface)
                    ForEach(model.layout.folders) { folder in
                        M3Button(title: folder.name, icon: "folder", style: .tonal) {
                            model.moveToFolder(image.id, folder: folder.id)
                            moveFor = nil
                        }
                    }
                    M3Button(title: L("folder_new"), icon: "folder.badge.plus", style: .text) {
                        newFolderFor = image
                        moveFor = nil
                        folderName = ""
                        isCreatingFolder = true
                    }
                    if model.layout.folder(of: image.id) != nil {
                        M3Button(title: L("folder_none"), icon: "folder.badge.minus", style: .text) {
                            model.removeFromFolder(image.id)
                            moveFor = nil
                        }
                    }
                    HStack {
                        Spacer()
                        M3Button(title: L("cancel"), style: .text) { moveFor = nil }
                    }
                }
                .padding(24)
                .background(m3.surfaceContainerHigh)
                .clipShape(RoundedRectangle(cornerRadius: AppShape.extraLarge, style: .continuous))
                .padding(28)
            }
        }
    }

    @State private var isCreatingFolder = false

    private func dialogOverlay<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea().onTapGesture { }
            content()
        }
    }

    private func exportLog() {
        let url = SharedFolders.shared.documents.appendingPathComponent("rom-download.log")
        if let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty {
            UIPasteboard.general.string = text
            snack = L("log_copied")
        } else {
            snack = L("log_empty")
        }
    }
}

// MARK: - machine card

struct MachineCard: View {
    @Environment(\.m3) private var m3
    let image: GuestImage
    var baseName: String? = nil
    var active = false
    var inFolder = false
    var onStart: () -> Void
    var onSettings: () -> Void
    var onRename: () -> Void
    var onNewMachine: () -> Void
    var onMoveToSystem: () -> Void
    var onReset: () -> Void
    var onDelete: () -> Void
    var onMoveToFolder: () -> Void
    var onMoveEarlier: () -> Void
    var onMoveLater: () -> Void
    var onDrag: () -> String

    @State private var pressed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                LinearGradient(colors: skinColors(image), startPoint: .topLeading, endPoint: .bottomTrailing)
                VStack(spacing: 2) {
                    Text(String(image.release.prefix(5)))
                        .font(AppFont.displaySmall)
                        .foregroundStyle(.white)
                    Text("API \(image.api)")
                        .font(AppFont.labelMedium)
                        .foregroundStyle(.white.opacity(0.8))
                }
                VStack {
                    HStack(alignment: .top) {
                        Text(image.skin)
                            .font(AppFont.labelLarge)
                            .foregroundStyle(.white.opacity(0.9))
                            .lineLimit(1)
                        Spacer()
                        Menu {
                            Button { onSettings() } label: { Label(L("settings"), systemImage: "slider.horizontal.3") }
                            Button { onRename() } label: { Label(L("rename"), systemImage: "pencil") }
                            Button { onNewMachine() } label: { Label(L("new_machine"), systemImage: "doc.on.doc") }
                            Button { onMoveToSystem() } label: { Label(L("move_to_system"), systemImage: "externaldrive.badge.plus") }
                            Button { onMoveToFolder() } label: { Label(L("folder_move"), systemImage: "folder") }
                            Divider()
                            Button { onMoveEarlier() } label: { Label(L("nav_earlier"), systemImage: "arrow.up") }
                            Button { onMoveLater() } label: { Label(L("nav_later"), systemImage: "arrow.down") }
                            Divider()
                            Button { onReset() } label: { Label(L("reset_data"), systemImage: "arrow.counterclockwise") }
                            Button(role: .destructive) { onDelete() } label: { Label(L("delete"), systemImage: "trash") }
                        } label: {
                            Image(systemName: "ellipsis").foregroundStyle(.white).frame(width: 36, height: 36)
                        }
                    }
                    Spacer()
                    HStack {
                        if active {
                            Circle().fill(Color(hex: 0x4CAF50)).frame(width: 10, height: 10)
                        }
                        Spacer()
                        Button(action: onStart) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(skinColors(image).last ?? .black)
                                .frame(width: 44, height: 44)
                                .background(Color.white)
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L(active ? "open_vm" : "start"))
                    }
                }
                .padding(12)
            }
            .aspectRatio(0.9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .padding(8)
            .onDrag { NSItemProvider(object: onDrag() as NSString) }
            .scaleEffect(pressed ? 0.96 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: pressed)

            VStack(alignment: .leading, spacing: 3) {
                Text(image.name).font(AppFont.titleMedium).foregroundStyle(m3.onSurface).lineLimit(2)
                Text(meta).font(AppFont.bodySmall).foregroundStyle(m3.onSurfaceVariant).lineLimit(1)
                if let baseName {
                    Text(LF("container_of", baseName)).font(AppFont.bodySmall)
                        .foregroundStyle(m3.onSurfaceVariant).lineLimit(1)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
        }
        .background(m3.surfaceContainerHigh)
        .clipShape(RoundedRectangle(cornerRadius: AppShape.extraLarge, style: .continuous))
        .overlay(inFolder ? RoundedRectangle(cornerRadius: AppShape.extraLarge, style: .continuous)
            .stroke(m3.secondary.opacity(0.55), lineWidth: 2) : nil)
    }

    private var meta: String {
        var parts = ["\(image.settings.width)×\(image.settings.height)",
                     ByteCountFormatter.string(fromByteCount: image.sizeBytes, countStyle: .file)]
        if image.lastBootMs > 0 { parts.append("\(image.lastBootMs / 1000) s") }
        return parts.joined(separator: " · ")
    }

    /// Home.kt skinColors: the vendor's gradient, so TouchWiz, MIUI, Sense and Xperia differ at a glance.
    private func skinColors(_ image: GuestImage) -> [Color] {
        let skin = image.skin.lowercased()
        let s = (image.skin + " " + image.brand).lowercased()
        if skin == "wear" || skin.hasPrefix("wear ") { return [Color(hex: 0xFFCA28), Color(hex: 0xC77800)] }
        if skin.hasSuffix(" tv") { return [Color(hex: 0xD65DB1), Color(hex: 0x6A1B6E)] }
        if skin.hasPrefix("glass") { return [Color(hex: 0x90A4AE), Color(hex: 0x37474F)] }
        if skin == "desktop" { return [Color(hex: 0x00ACC1), Color(hex: 0x1A237E)] }
        if s.contains("miui") || s.contains("hyperos") { return [Color(hex: 0xFF8A3D), Color(hex: 0xE2462E)] }
        if s.contains("touchwiz") || s.contains("one ui") || s.contains("samsung") { return [Color(hex: 0x3D7BFF), Color(hex: 0x1B2F9E)] }
        if s.contains("sense") || s.contains("htc") { return [Color(hex: 0x7BC74D), Color(hex: 0x2E7D32)] }
        if s.contains("xperia") || s.contains("sony") { return [Color(hex: 0x8E7CFF), Color(hex: 0x3B2A8F)] }
        if s.contains("coloros") || s.contains("realme") || s.contains("oppo") { return [Color(hex: 0x2FD6A7), Color(hex: 0x0E7C68)] }
        if s.contains("xos") || s.contains("xui") || s.contains("hios") || s.contains("infinix") || s.contains("tecno") { return [Color(hex: 0x39C8F0), Color(hex: 0x1765B5)] }
        if s.contains("motoblur") || s.contains("motorola") { return [Color(hex: 0x5C6BC0), Color(hex: 0x263238)] }
        if s.contains("emui") || s.contains("huawei") || s.contains("honor") { return [Color(hex: 0xFF5252), Color(hex: 0x9B0F1B)] }
        if s.contains("funtouch") || s.contains("originos") || s.contains("vivo") { return [Color(hex: 0x536DFE), Color(hex: 0x1A237E)] }
        if s.contains("flyme") || s.contains("meizu") { return [Color(hex: 0x4FC3F7), Color(hex: 0x01579B)] }
        if s.contains("cyanogen") || s.contains("lineage") { return [Color(hex: 0x9CCC65), Color(hex: 0x33691E)] }
        if s.contains("lg") { return [Color(hex: 0xE5486B), Color(hex: 0x8E1F3E)] }
        return [Color(hex: 0x34C08E), Color(hex: 0x0B6E66)]
    }
}

struct RomDropDelegate: DropDelegate {
    let target: String
    let model: LibraryModel

    func performDrop(info: DropInfo) -> Bool {
        guard let provider = info.itemProviders(for: [.text]).first else { return false }
        provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? NSString else { return }
            Task { @MainActor in
                model.moveRom(text as String, before: target)
            }
        }
        return true
    }
}

// MARK: - folder header

struct FolderHeader: View {
    @Environment(\.m3) private var m3
    let folder: LibFolder
    var onToggle: () -> Void
    var onRename: () -> Void
    var onDelete: () -> Void
    var onNewFolder: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onToggle) {
                HStack(spacing: 12) {
                    Image(systemName: folder.open ? "folder.fill" : "folder")
                        .font(.system(size: 20))
                        .foregroundStyle(m3.onSecondaryContainer)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(folder.name).font(AppFont.titleMedium).foregroundStyle(m3.onSecondaryContainer)
                        Text(folder.roms.isEmpty ? L("folder_empty") : LP("folder_roms", folder.roms.count))
                            .font(AppFont.bodySmall)
                            .foregroundStyle(m3.onSecondaryContainer.opacity(0.75))
                    }
                    Spacer()
                }
            }
            .buttonStyle(.plain)
            Menu {
                Button { onRename() } label: { Label(L("folder_rename"), systemImage: "pencil") }
                Button(role: .destructive) { onDelete() } label: { Label(L("folder_delete"), systemImage: "trash") }
            } label: {
                Image(systemName: "ellipsis").foregroundStyle(m3.onSecondaryContainer).frame(width: 40, height: 40)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(m3.secondaryContainer)
        .clipShape(RoundedRectangle(cornerRadius: AppShape.extraLarge, style: .continuous))
    }
}

// MARK: - small cards

struct EmptyState: View {
    @Environment(\.m3) private var m3
    var onHelp: () -> Void
    var body: some View {
        VStack(spacing: 14) {
            RoundedRectangle(cornerRadius: AppShape.extraLarge, style: .continuous)
                .fill(m3.primaryContainer)
                .frame(width: 112, height: 112)
                .overlay(Image(systemName: "apps.iphone").font(.system(size: 50)).foregroundStyle(m3.onPrimaryContainer))
            Text(L("empty_title")).font(AppFont.headlineSmall).foregroundStyle(m3.onSurface)
            Text(L("empty_text"))
                .font(AppFont.bodyMedium)
                .foregroundStyle(m3.onSurfaceVariant)
                .multilineTextAlignment(.center)
            M3Button(title: L("empty_help"), style: .text, action: onHelp)
        }
        .padding(32)
        .frame(maxWidth: .infinity)
    }
}

struct ImportCard: View {
    @Environment(\.m3) private var m3
    let state: ImportState
    var onCancel: () -> Void
    var onDismiss: () -> Void

    var body: some View {
        M3Card(container: state.error != nil ? m3.errorContainer : m3.secondaryContainer) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    if state.active {
                        ProgressView().tint(m3.primary)
                    } else {
                        Image(systemName: state.error != nil ? "exclamationmark.triangle" : "checkmark.circle")
                            .foregroundStyle(state.error != nil ? m3.error : m3.primary)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(state.error != nil ? L("import_failed") : (state.active ? L("import_running") : L("import_done")))
                            .font(AppFont.titleMedium)
                        Text(state.file).font(AppFont.bodySmall).lineLimit(1)
                    }
                }
                if let error = state.error {
                    Text(error).font(AppFont.bodyMedium)
                } else if state.active {
                    M3Progress(value: state.progress)
                    Text(state.step).font(AppFont.bodySmall).lineLimit(1)
                } else if let done = state.done {
                    Text("\(done.name) · \(done.displayVersion) · \(done.skin)").font(AppFont.bodyMedium)
                }
                HStack {
                    Spacer()
                    M3Button(title: state.active ? L("cancel") : L("ok"), style: .text,
                             action: state.active ? onCancel : onDismiss)
                }
            }
        }
    }
}

// MARK: - library sheet (firmware files and containers)

struct LibrarySheet: View {
    @ObservedObject var model: LibraryModel
    var onClose: () -> Void
    var onImport: () -> Void
    @State private var files: [URL] = []

    var body: some View {
        M3Sheet(title: L("vmos_add_title"), subtitle: L("add_container_sub"), onClose: onClose) {
            M3Card(container: nil, corner: AppShape.extraLarge, onTap: onImport) {
                HStack(spacing: 16) {
                    Circle().fill(.white.opacity(0.001)).frame(width: 0, height: 0)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L("add_import")).font(AppFont.titleMedium)
                        Text(L("add_import_sub")).font(AppFont.bodySmall).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "doc.badge.plus").font(.system(size: 22))
                }
            }
            Text(L("vmos_tab_roms")).font(AppFont.titleMedium)
            if model.images.isEmpty {
                Text(L("lib_empty")).font(AppFont.bodyMedium).foregroundStyle(.secondary)
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.secondary.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: AppShape.large, style: .continuous))
            }
            ForEach(model.images) { image in
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(image.name).font(AppFont.titleMedium).lineLimit(1)
                        Text("\(image.displayVersion) · \(image.skin)").font(AppFont.bodySmall).foregroundStyle(.secondary)
                    }
                    Spacer()
                    M3Button(title: L("container_create"), icon: "plus", style: .filled) {
                        model.newMachine(from: image, copyData: false, name: image.name)
                    }
                }
                .padding(14)
                .background(Color.secondary.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: AppShape.large, style: .continuous))
            }
            if !files.isEmpty {
                Text(L("fw_folder_title")).font(AppFont.titleMedium).foregroundStyle(.primary)
                ForEach(files, id: \.self) { file in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(file.lastPathComponent).font(AppFont.bodyMedium).lineLimit(1)
                            Text(ByteCountFormatter.string(fromByteCount: fileSize(file), countStyle: .file))
                                .font(AppFont.bodySmall).foregroundStyle(.secondary)
                        }
                        Spacer()
                        M3Button(title: L("fw_folder_import"), style: .tonal) { model.importFiles([file]) }
                    }
                    .padding(12)
                    .background(Color.secondary.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: AppShape.medium, style: .continuous))
                }
            }
        }
        .onAppear { files = model.store.firmwareFiles() }
    }

    private func fileSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }
}

struct HelpSheet: View {
    var onClose: () -> Void
    var body: some View {
        M3Sheet(title: L("help_title"), onClose: onClose) {
            Text(L("help_text")).font(AppFont.bodyMedium)
        }
    }
}
