import XCTest
import AEmulatorCore

final class SmokeTests: XCTestCase {
    func testCoreIsLinkedAndRendererDefaultIsMetal() {
        XCTAssertEqual(RendererBackend.defaultBackend, .angleMetal)
    }

    func testThemeCodecRoundTripsInAppTarget() throws {
        let data = try AethemeCodec.encode(ThemePresets.holo)
        XCTAssertEqual(try AethemeCodec.decode(data).glyphs, .holo)
    }
}
