import Foundation

/// Pixel-level verdict for a guest frame. QEMU draws several placeholder
/// surfaces when a graphic console has no scanout; none of them are guest
/// output, and a non-black pixel count alone cannot tell them apart.
public enum DisplayFrameVerdict: String, Codable, Equatable, Sendable {
    case valid
    case placeholder
    case kernelConsole
    case blank
    case uniform
    case invalidDimensions
}

public struct DisplayFrameReport: Codable, Equatable, Sendable {
    public var verdict: DisplayFrameVerdict
    public var width: Int
    public var height: Int
    public var nonDarkPixels: Int
    public var uniqueColors: Int
    public var variance: Double
    public var textRows: Int
    public var textBounds: [Int]
    public var reason: String

    public init(verdict: DisplayFrameVerdict, width: Int, height: Int,
                nonDarkPixels: Int = 0, uniqueColors: Int = 0, variance: Double = 0,
                textRows: Int = 0, textBounds: [Int] = [], reason: String = "") {
        self.verdict = verdict
        self.width = width
        self.height = height
        self.nonDarkPixels = nonDarkPixels
        self.uniqueColors = uniqueColors
        self.variance = variance
        self.textRows = textRows
        self.textBounds = textBounds
        self.reason = reason
    }

    public var isUsable: Bool { verdict == .valid }
}

/// Pure pixel classifier used by both the QMP and VNC display listeners. It
/// deliberately does not depend on CoreGraphics so the same rules run in the
/// Linux test suite and on iOS.
public enum DisplayFrameClassifier {
    /// Luminance at or below this value is treated as background.
    private static let darkThreshold: Double = 0.08
    private static let maximumTrackedColors = 4096

    public static func classify(rgba: [UInt8], width: Int, height: Int) -> DisplayFrameReport {
        guard width > 0, height > 0, rgba.count >= width * height * 4 else {
            return DisplayFrameReport(verdict: .invalidDimensions, width: width, height: height,
                                      reason: "RGBA buffer does not match its dimensions")
        }

        let pixelCount = width * height
        var sum = 0.0
        var sumSquares = 0.0
        var nonDark = 0
        var colors = Set<UInt32>()
        var rowHasText = [Bool](repeating: false, count: height)
        var minX = width
        var maxX = -1
        var minY = height
        var maxY = -1

        for y in 0..<height {
            for x in 0..<width {
                let index = (y * width + x) * 4
                let red = rgba[index]
                let green = rgba[index + 1]
                let blue = rgba[index + 2]
                let luminance = (0.2126 * Double(red) + 0.7152 * Double(green) + 0.0722 * Double(blue)) / 255.0
                sum += luminance
                sumSquares += luminance * luminance

                if colors.count < maximumTrackedColors {
                    colors.insert(UInt32(red) << 16 | UInt32(green) << 8 | UInt32(blue))
                }
                if luminance > darkThreshold {
                    nonDark += 1
                    rowHasText[y] = true
                    minX = min(minX, x)
                    maxX = max(maxX, x)
                    minY = min(minY, y)
                    maxY = max(maxY, y)
                }
            }
        }

        let mean = sum / Double(pixelCount)
        let variance = max(0, sumSquares / Double(pixelCount) - mean * mean)
        let textRows = rowHasText.reduce(0) { $0 + ($1 ? 1 : 0) }
        let bounds = maxX >= minX && maxY >= minY ? [minX, minY, maxX, maxY] : []

        if nonDark == 0 {
            return report(.blank, width, height, nonDark, colors.count, variance, textRows, bounds,
                          "frame is uniformly dark")
        }
        if colors.count <= 2 && variance < 0.0005 {
            return report(.uniform, width, height, nonDark, colors.count, variance, textRows, bounds,
                          "frame is a single flat colour")
        }

        // QEMU placeholders are a single centred line of 2-colour text on a
        // black surface. A kernel console has many rows spanning the screen,
        // and boot animations/launchers contain more than four colours.
        let textHeight = bounds.count == 4 ? bounds[3] - bounds[1] + 1 : height
        let textWidth = bounds.count == 4 ? bounds[2] - bounds[0] + 1 : width
        let centreX = bounds.count == 4 ? Double(bounds[0] + bounds[2]) / 2.0 : Double(width) / 2.0
        let centreY = bounds.count == 4 ? Double(bounds[1] + bounds[3]) / 2.0 : Double(height) / 2.0
        let centredSingleLine = colors.count <= 4
            && nonDark > 20
            && textRows >= 4
            && textRows <= 24
            && textHeight <= max(24, height / 8)
            && textWidth >= width / 5
            && textWidth <= width * 4 / 5
            && abs(centreX - Double(width) / 2.0) <= Double(width) / 10.0
            && abs(centreY - Double(height) / 2.0) <= Double(height) / 10.0

        if centredSingleLine {
            return report(.placeholder, width, height, nonDark, colors.count, variance, textRows, bounds,
                          "single centred 2-colour text line matches QEMU's no-scanout placeholder")
        }

        // fbcon prints many short glyph rows in one or two colours over a dark
        // background. That is a real scanout, but it is not an Android frame:
        // SurfaceFlinger has not drawn yet. Keep it out of FIRST_VALID_FRAME.
        let textConsole = colors.count <= 4
            && textRows >= 16
            && nonDark < pixelCount / 2
            && variance < 0.25
        if textConsole {
            return report(.kernelConsole, width, height, nonDark, colors.count, variance, textRows, bounds,
                          "frame is a kernel/fbcon text console, not an Android UI frame")
        }

        return report(.valid, width, height, nonDark, colors.count, variance, textRows, bounds,
                      "frame contains guest-drawn pixels")
    }

    private static func report(_ verdict: DisplayFrameVerdict, _ width: Int, _ height: Int,
                               _ nonDark: Int, _ colors: Int, _ variance: Double,
                               _ textRows: Int, _ bounds: [Int], _ reason: String) -> DisplayFrameReport {
        DisplayFrameReport(verdict: verdict, width: width, height: height,
                           nonDarkPixels: nonDark, uniqueColors: colors, variance: variance,
                           textRows: textRows, textBounds: bounds, reason: reason)
    }
}
