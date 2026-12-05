import SwiftUI
import UniformTypeIdentifiers
import AEmulatorCore

struct ThemeEditorView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var exportDocument = AethemeDocument(theme: ThemePresets.sunset)
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ThemePreview(theme: model.theme)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .listRowBackground(Color.clear)
                }

                Section("Presets") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(ThemePresets.all) { preset in
                                Button {
                                    model.applyPreset(preset)
                                } label: {
                                    VStack(spacing: 6) {
                                        ThemePreview(theme: preset)
                                            .frame(width: 64, height: 104)
                                        Text(preset.name)
                                            .font(.caption2)
                                            .lineLimit(1)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section("Keys") {
                    Picker("Glyphs", selection: $model.theme.glyphs) {
                        ForEach(GlyphSet.allCases, id: \.self) { glyph in
                            Text(glyph.rawValue.capitalized).tag(glyph)
                        }
                    }
                    Slider(value: $model.theme.iconScale, in: 0.7...1.5) {
                        Text("Key size")
                    } minimumValueLabel: {
                        Image(systemName: "minus")
                    } maximumValueLabel: {
                        Image(systemName: "plus")
                    }
                    Toggle("Floating bar", isOn: $model.theme.roundedBar)
                    Toggle("Halo", isOn: $model.theme.halo)
                    Toggle("Press glow", isOn: $model.theme.pressGlow)
                }

                Section("Colours") {
                    optionalColorRow(
                        "Bar",
                        value: $model.theme.barColor,
                        fallback: RGBAColor(argb: 0xCC000000)
                    )
                    optionalColorRow(
                        "Keys",
                        value: $model.theme.iconColor,
                        fallback: .white
                    )
                    ColorPicker(
                        "Press",
                        selection: Binding(
                            get: { model.theme.pressColor.color },
                            set: { model.theme.pressColor = RGBAColor($0) }
                        ),
                        supportsOpacity: true
                    )
                }

                Section("Frame") {
                    ColorPicker(
                        "Frame colour",
                        selection: Binding(
                            get: { model.theme.frameColor.color },
                            set: { model.theme.frameColor = RGBAColor($0) }
                        ),
                        supportsOpacity: false
                    )
                    Stepper(
                        "Screen corners: \(model.theme.screenCorner) pt",
                        value: $model.theme.screenCorner,
                        in: 0...60
                    )
                }

                Section("Theme") {
                    TextField("Theme name", text: $model.theme.name)
                }
            }
            .navigationTitle("Theme")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        exportDocument = AethemeDocument(theme: model.theme.clamped())
                        showExporter = true
                    } label: {
                        Label("Share", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        showImporter = true
                    } label: {
                        Label("Import", systemImage: "square.and.arrow.down")
                    }
                }
            }
            .fileExporter(
                isPresented: $showExporter,
                document: exportDocument,
                contentType: .json,
                defaultFilename: AethemeCodec.suggestedFileName(for: model.theme)
            ) { result in
                if case .failure(let error) = result {
                    message = "Export failed: \(error.localizedDescription)"
                }
            }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.json]
            ) { result in
                importTheme(result)
            }
            .alert(
                "Theme",
                isPresented: Binding(
                    get: { message != nil },
                    set: { if !$0 { message = nil } }
                )
            ) {
                Button("OK", role: .cancel) { message = nil }
            } message: {
                Text(message ?? "")
            }
        }
    }

    @ViewBuilder
    private func optionalColorRow(
        _ label: String,
        value: Binding<RGBAColor?>,
        fallback: RGBAColor
    ) -> some View {
        Toggle(
            "\(label): use app colour",
            isOn: Binding(
                get: { value.wrappedValue != nil },
                set: { value.wrappedValue = $0 ? fallback : nil }
            )
        )
        if value.wrappedValue != nil {
            ColorPicker(
                label,
                selection: Binding(
                    get: { (value.wrappedValue ?? fallback).color },
                    set: { value.wrappedValue = RGBAColor($0) }
                ),
                supportsOpacity: true
            )
        }
    }

    private func importTheme(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let error):
            message = "Import failed: \(error.localizedDescription)"
        case .success(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                model.theme = try AethemeCodec.decode(contentsOf: url)
            } catch {
                message = "\(error)"
            }
        }
    }
}
