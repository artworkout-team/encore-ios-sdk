//
//  AppearanceHex.swift
//  Encore
//
//  Parses publisher `AppearanceConfig` colours (CSS hex order) for the renderer.
//

import SwiftUI

/// Strict CSS-order hex parser for publisher-supplied colours.
enum AppearanceHex {
    struct RGBA: Hashable {
        let r: UInt8, g: UInt8, b: UInt8, a: UInt8

        var color: Color {
            Color(.sRGB, red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255, opacity: Double(a) / 255)
        }

        /// Black or white text for this background, by WCAG relative luminance (0.179 split).
        var contrastingInk: RGBA {
            luminance > 0.179 ? RGBA(r: 0, g: 0, b: 0, a: 255) : RGBA(r: 255, g: 255, b: 255, a: 255)
        }

        /// WCAG relative luminance, 0...1.
        var luminance: Double {
            func linear(_ c: UInt8) -> Double {
                let v = Double(c) / 255
                return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        }

        /// WCAG contrast ratio between two colours, 1...21.
        static func contrastRatio(_ a: RGBA, _ b: RGBA) -> Double {
            let (hi, lo) = (max(a.luminance, b.luminance), min(a.luminance, b.luminance))
            return (hi + 0.05) / (lo + 0.05)
        }

        /// Itself drawn over `base`'s colour channels: what a translucent colour looks like, opaque.
        func over(_ base: RGBA) -> RGBA {
            func channel(_ top: UInt8, _ bottom: UInt8) -> UInt8 {
                UInt8(((Double(top) * Double(a) + Double(bottom) * Double(255 - a)) / 255).rounded())
            }
            return RGBA(r: channel(r, base.r), g: channel(g, base.g), b: channel(b, base.b), a: 255)
        }

        /// Itself when it reads 2:1 on `background`; else mixed toward black (white on a dark `background`) in 5%
        /// sRGB steps, the first step that reads 3:1. The same rule and steps on Android and web.
        func readable(on background: RGBA) -> RGBA {
            guard Self.contrastRatio(self, background) < 2 else { return self }
            let target = background.contrastingInk
            for step in 1...20 {
                let t = Double(step) / 20
                func mix(_ from: UInt8, _ to: UInt8) -> UInt8 { UInt8((Double(from) + (Double(to) - Double(from)) * t).rounded()) }
                let shade = RGBA(r: mix(r, target.r), g: mix(g, target.g), b: mix(b, target.b), a: a)
                if Self.contrastRatio(shade, background) >= 3 { return shade }
            }
            return target
        }
    }

    /// Whitespace around the hex is trimmed, the same rule as Android and web.
    static func parse(_ value: String) -> RGBA? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix("#") else { return nil }
        let digits = value.dropFirst()
        guard [3, 6, 8].contains(digits.count), digits.allSatisfy(\.isHexDigit),
              let raw = UInt32(digits, radix: 16) else { return nil }
        switch digits.count {
        case 3:
            return RGBA(r: UInt8((raw >> 8) & 0xF) * 17, g: UInt8((raw >> 4) & 0xF) * 17, b: UInt8(raw & 0xF) * 17, a: 255)
        case 6:
            return RGBA(r: UInt8((raw >> 16) & 0xFF), g: UInt8((raw >> 8) & 0xFF), b: UInt8(raw & 0xFF), a: 255)
        default:
            return RGBA(r: UInt8((raw >> 24) & 0xFF), g: UInt8((raw >> 16) & 0xFF), b: UInt8((raw >> 8) & 0xFF), a: UInt8(raw & 0xFF))
        }
    }

    /// Parses a publisher field, logging (truncated) and returning nil when invalid.
    static func parseField(_ value: String?, name: String) -> RGBA? {
        guard let value else { return nil }
        if let parsed = parse(value) { return parsed }
        Logger.warn(.presentation, "[APPEARANCE] Ignoring invalid \(name): \"\(value.prefix(32))\"")
        return nil
    }
}
