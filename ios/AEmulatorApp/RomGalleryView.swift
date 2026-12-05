import SwiftUI
import UIKit
import AEmulatorCore

/// The ROM gallery: a grid of imported ROMs opened from the floating button on
/// the library screen. Tapping a ROM starts it.
struct RomGalleryView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var showImporter = false

    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 14)]

    var body: some View {
        NavigationStack {
            ZStack {
                Color(.systemGroupedBackground).ignoresSafeArea()
                content
                if model.isImporting {
                    importingOverlay
                }
            }
            .navigationTitle("ROM gallery")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showImporter = true
                    } label: {
                        Label("Import", systemImage: "plus")
                    }
                    .disabled(model.isImporting)
                }
            }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true
            ) { result in
                switch result {
                case .success(let urls):
                    model.importRoms(from: urls)
                case .failure(let error):
                    model.importError = error.localizedDescription
                }
            }
            .fullScreenCover(item: $model.activeRom) { rom in
                VmSessionView(rom: rom)
                    .environmentObject(model)
            }
            .alert(
                "Import failed",
                isPresented: Binding(
                    get: { model.importError != nil },
                    set: { if !$0 { model.importError = nil } }
                )
            ) {
                Button("OK", role: .cancel) { model.importError = nil }
            } message: {
                Text(model.importError ?? "")
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if model.library.roms.isEmpty {
            emptyState
        } else {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 14) {
                    ForEach(model.library.roms) { rom in
                        Button {
                            model.launch(rom)
                        } label: {
                            GalleryCard(rom: rom)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding()
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 46))
                .foregroundStyle(.secondary)
            Text("No ROMs in the gallery")
                .font(.title3.weight(.semibold))
            Text("Import an Android firmware file to add it here. Supported formats are detected automatically.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
            Button {
                showImporter = true
            } label: {
                Label("Import ROM", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var importingOverlay: some View {
        ZStack {
            Color.black.opacity(0.3).ignoresSafeArea()
            VStack(spacing: 12) {
                ProgressView()
                Text("Importing…").font(.subheadline)
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        }
    }
}

private struct GalleryCard: View {
    let rom: Rom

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
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "play.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.white, .tint)
                        .padding(8)
                }
            Text(rom.name)
                .font(.subheadline.weight(.medium))
                .lineLimit(2)
                .foregroundStyle(.primary)
            Text(rom.format.displayName)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 18).fill(Color(.secondarySystemGroupedBackground)))
    }
}
