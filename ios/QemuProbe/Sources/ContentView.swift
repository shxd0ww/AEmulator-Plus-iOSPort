import SwiftUI

struct ContentView: View {
    @StateObject private var runner = QemuRunner()

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Button("Start probe") {
                        runner.start()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(runner.running)

                    Text(runner.running ? "Running" : "Idle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    Spacer()

                    Text(runner.vncStatus)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                GeometryReader { geometry in
                    ZStack {
                        Color.black

                        if let frame = runner.frame {
                            Image(uiImage: frame)
                                .resizable()
                                .interpolation(.none)
                                .aspectRatio(contentMode: .fit)
                                .frame(width: geometry.size.width, height: geometry.size.height)
                                .contentShape(Rectangle())
                                .gesture(
                                    DragGesture(minimumDistance: 0)
                                        .onChanged { value in
                                            if let point = guestPoint(value.location, in: geometry.size) {
                                                runner.sendPointer(x: point.0, y: point.1, buttons: 1)
                                            }
                                        }
                                        .onEnded { value in
                                            if let point = guestPoint(value.location, in: geometry.size) {
                                                runner.sendPointer(x: point.0, y: point.1, buttons: 0)
                                            }
                                        }
                                )
                        } else {
                            VStack(spacing: 8) {
                                ProgressView()
                                Text("Waiting for the guest framebuffer…")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.7))
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .frame(minHeight: 220)
                .layoutPriority(1)

                DisclosureGroup("Serial log") {
                    ScrollView {
                        Text(runner.log)
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 180)
                }
                .font(.caption)
            }
            .padding()
            .navigationTitle("QEMU probe")
        }
    }

    private func guestPoint(_ location: CGPoint, in size: CGSize) -> (Int, Int)? {
        let guest = runner.guestSize
        guard guest.width > 0, guest.height > 0 else { return nil }
        let scale = min(size.width / guest.width, size.height / guest.height)
        guard scale > 0 else { return nil }
        let drawn = CGSize(width: guest.width * scale, height: guest.height * scale)
        let origin = CGPoint(
            x: (size.width - drawn.width) / 2,
            y: (size.height - drawn.height) / 2
        )
        let x = (location.x - origin.x) / scale
        let y = (location.y - origin.y) / scale
        guard x >= 0, y >= 0, x < guest.width, y < guest.height else { return nil }
        return (Int(x), Int(y))
    }
}
