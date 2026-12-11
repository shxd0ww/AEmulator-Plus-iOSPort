import XCTest
@testable import AEmulatorCore

final class DisplayFrameClassifierTests: XCTestCase {
    private func frame(width: Int = 640, height: Int = 480,
                       fill: (UInt8, UInt8, UInt8) = (0, 0, 0),
                       draw: ((Int, Int, inout (UInt8, UInt8, UInt8)) -> Void)? = nil) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                var colour = fill
                draw?(x, y, &colour)
                let index = (y * width + x) * 4
                pixels[index] = colour.0
                pixels[index + 1] = colour.1
                pixels[index + 2] = colour.2
                pixels[index + 3] = 255
            }
        }
        return pixels
    }

    private func placeholder(width: Int = 640, height: Int = 480) -> [UInt8] {
        let top = height / 2 - 5
        let bottom = height / 2 + 5
        let left = width / 5
        let right = width * 4 / 5
        return frame(width: width, height: height) { x, y, colour in
            if y >= top && y <= bottom && x >= left && x <= right { colour = (255, 255, 255) }
        }
    }

    func testPlaceholderIsRejected() {
        let report = DisplayFrameClassifier.classify(rgba: placeholder(), width: 640, height: 480)
        XCTAssertEqual(report.verdict, .placeholder)
        XCTAssertFalse(report.isUsable)
        XCTAssertLessThan(report.uniqueColors, 5)
    }

    func testBlankIsRejected() {
        let report = DisplayFrameClassifier.classify(rgba: frame(), width: 640, height: 480)
        XCTAssertEqual(report.verdict, .blank)
        XCTAssertFalse(report.isUsable)
    }

    func testUniformColourIsRejected() {
        let report = DisplayFrameClassifier.classify(
            rgba: frame(fill: (40, 40, 40)), width: 640, height: 480)
        XCTAssertEqual(report.verdict, .uniform)
        XCTAssertFalse(report.isUsable)
    }

    func testKernelConsoleIsNotAnAndroidFrame() {
        let pixels = frame { x, y, colour in
            if y >= 20 && y < 220 && x >= 20 && x < 600 && y % 16 < 9 {
                colour = (220, 220, 220)
            }
        }
        let report = DisplayFrameClassifier.classify(rgba: pixels, width: 640, height: 480)
        XCTAssertEqual(report.verdict, .kernelConsole)
        XCTAssertFalse(report.isUsable)
        XCTAssertGreaterThan(report.textRows, 24)
        XCTAssertTrue(report.reason.contains("not an Android UI frame"))
    }

    func testKernelConsoleIsDistinctFromQemuPlaceholder() {
        let report = DisplayFrameClassifier.classify(rgba: placeholder(), width: 640, height: 480)
        XCTAssertEqual(report.verdict, .placeholder)
        XCTAssertNotEqual(report.verdict, .kernelConsole)
    }

    func testBootAnimationIsAccepted() {
        let pixels = frame { x, y, colour in
            let red = UInt8((x * 255) / 640)
            let green = UInt8((y * 255) / 480)
            colour = (red, green, 160)
        }
        let report = DisplayFrameClassifier.classify(rgba: pixels, width: 640, height: 480)
        XCTAssertEqual(report.verdict, .valid)
    }

    func testLauncherIsAccepted() {
        let pixels = frame { x, y, colour in
            if y < 80 { colour = (30, 90, 180) }
            if y > 100 && x > 40 && x < 280 && y < 260 { colour = (240, 240, 240) }
            if y > 300 { colour = (20, 120, 80) }
        }
        let report = DisplayFrameClassifier.classify(rgba: pixels, width: 640, height: 480)
        XCTAssertEqual(report.verdict, .valid)
    }

    func testPlaceholderAtDifferentResolutionIsRejected() {
        let report = DisplayFrameClassifier.classify(rgba: placeholder(width: 1280, height: 800),
                                                     width: 1280, height: 800)
        XCTAssertEqual(report.verdict, .placeholder)
    }

    func testInvalidDimensions() {
        let report = DisplayFrameClassifier.classify(rgba: [0, 0, 0], width: 10, height: 10)
        XCTAssertEqual(report.verdict, .invalidDimensions)
    }
}
