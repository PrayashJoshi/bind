//
//  BindStyle.swift
//  Bind
//
//  Design tokens for Bind layout and styling.
//

import AppKit
import SwiftUI

public enum BindStyle {

    // MARK: - Colors (§4 Surfaces and lines)

    public enum Color {
        // Dynamic NSColor helpers
        private static func color(hex: UInt32, alpha: CGFloat = 1.0) -> NSColor {
            let r = CGFloat((hex >> 16) & 0xFF) / 255.0
            let g = CGFloat((hex >> 8) & 0xFF) / 255.0
            let b = CGFloat(hex & 0xFF) / 255.0
            return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
        }

        private static func dynamicColor(
            light: @escaping () -> NSColor,
            dark: @escaping () -> NSColor
        ) -> NSColor {
            NSColor(name: nil) { appearance in
                let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                return isDark ? dark() : light()
            }
        }

        // NSColor instances with dynamic light/dark providers
        public static let baseNS: NSColor = dynamicColor(
            light: { color(hex: 0xE9EAEC) },
            dark: { color(hex: 0x141415) }
        )

        public static let paneNS: NSColor = dynamicColor(
            light: { color(hex: 0xFFFFFF) },
            dark: { color(hex: 0x232325) }
        )

        public static let toolbarNS: NSColor = dynamicColor(
            light: { color(hex: 0xF3F4F6) },
            dark: { color(hex: 0x1C1C1E) }
        )

        public static let hairlineNS: NSColor = dynamicColor(
            light: { NSColor(white: 0.0, alpha: 0.10) },
            dark: { NSColor(white: 1.0, alpha: 0.12) }
        )

        public static let hairlineActiveNS: NSColor = NSColor(name: nil) { _ in
            NSColor.controlAccentColor.withAlphaComponent(0.60)
        }

        public static let hoverNS: NSColor = dynamicColor(
            light: { NSColor(white: 0.0, alpha: 0.06) },
            dark: { NSColor(white: 1.0, alpha: 0.08) }
        )

        public static let pressedNS: NSColor = dynamicColor(
            light: { NSColor(white: 0.0, alpha: 0.10) },
            dark: { NSColor(white: 1.0, alpha: 0.12) }
        )

        public static let rowSelectedNS: NSColor = dynamicColor(
            light: { NSColor(white: 0.0, alpha: 0.08) },
            dark: { NSColor(white: 1.0, alpha: 0.10) }
        )

        // Mark intents (Group 4): Revisit amber, Explain purple (never the selection's or a find hit's colour), Note green.
        // The tint sits behind the text; the line under it is the full colour. Tints are light so text keeps its
        // contrast: 0.30 in dark mode took body text from 12.3:1 to 6.5:1; 0.14 keeps about 9.5:1 (13:1 in light).
        public static func markNS(_ intent: MarkIntent) -> NSColor {
            switch intent {
            case .revisit: .systemOrange
            case .explain: .systemPurple
            case .note: .systemGreen
            }
        }

        public static func markTintNS(_ intent: MarkIntent) -> NSColor {
            let base = markNS(intent)
            return dynamicColor(light: { base.withAlphaComponent(0.12) }, dark: { base.withAlphaComponent(0.14) })
        }

        public static func mark(_ intent: MarkIntent) -> SwiftUI.Color { SwiftUI.Color(nsColor: markNS(intent)) }

        // SwiftUI Color accessors
        public static let base = SwiftUI.Color(nsColor: baseNS)
        public static let pane = SwiftUI.Color(nsColor: paneNS)
        public static let toolbar = SwiftUI.Color(nsColor: toolbarNS)
        public static let hairline = SwiftUI.Color(nsColor: hairlineNS)
        public static let hairlineActive = SwiftUI.Color(nsColor: hairlineActiveNS)
        public static let hover = SwiftUI.Color(nsColor: hoverNS)
        public static let pressed = SwiftUI.Color(nsColor: pressedNS)
        public static let rowSelected = SwiftUI.Color(nsColor: rowSelectedNS)
    }

    // MARK: - Sizes (§4 Sizes)

    public enum Size {
        public static let tabBar: CGFloat = 40
        /// Shared height for every in-pane toolbar (sidebar, main column, chat, settings).
        public static let toolbar: CGFloat = 30
        public static let toolbarInset: CGFloat = 10
        public static let toolbarButton: CGFloat = 22
        /// Compact control height inside a toolbar (filter field, pills).
        public static let toolbarControl: CGFloat = 20
        public static let divider: CGFloat = 1
        public static let hairline: CGFloat = 1
        public static let paneDivider: CGFloat = 3
        public static let resizeHitArea: CGFloat = 8
        public static let sidebarDefault: CGFloat = 240
        public static let sidebarMin: CGFloat = 160
        public static let sidebarMax: CGFloat = 400
        public static let rightPanelDefault: CGFloat = 420
        public static let rightPanelMin: CGFloat = 280
        public static let rightPanelMaxRatio: CGFloat = 0.60
        public static let mainColumnMin: CGFloat = 320
        public static let trafficLightInset: CGFloat = 80
        public static let trafficLightFullscreenInset: CGFloat = 8

        public static let tabTopPadding: CGFloat = 6
        public static let tabHoverBottomInset: CGFloat = 6
        public static let tabInnerHorizontalPadding: CGFloat = 10
        public static let tabMinWidth: CGFloat = 100
        public static let tabMaxWidth: CGFloat = 180
        public static let tabOverlap: CGFloat = 7
        public static let tabSeparatorWidth: CGFloat = 1
        public static let tabSeparatorHeight: CGFloat = 16
        public static let tabCloseButtonSize: CGFloat = 16
        public static let tabButtonSize: CGFloat = 28
        public static let pillHeight: CGFloat = 28
        public static let pillHorizontalPadding: CGFloat = 8
        public static let pillIconSpacing: CGFloat = 5
        public static let grabberWidth: CGFloat = 5
        public static let grabberHeight: CGFloat = 48
        public static let grabberInactiveScale: CGFloat = 0.7

        public static func trafficLightInset(isFullScreen: Bool) -> CGFloat {
            isFullScreen ? trafficLightFullscreenInset : trafficLightInset
        }
    }

    // MARK: - Radii (§4 Radii - Tab bar only)
    // There is no Radius.pane or Radius.card. Panes are sharp rectangles.

    public enum Radius {
        public static let tabTop: CGFloat = 8
        public static let tabConcave: CGFloat = 10
        public static let control: CGFloat = 8
        public static let pill: CGFloat = 9999
    }

    // MARK: - Motion (§4 Motion)

    public enum Motion {
        public static let fast: Animation = .spring(duration: 0.2, bounce: 0.1)
        public static let slow: Animation = .spring(duration: 0.32, bounce: 0.1)
        public static let fade: Animation = .easeInOut(duration: 0.16)

        public static let fastDuration: Double = 0.2
        public static let slowDuration: Double = 0.32
        public static let fadeDuration: Double = 0.16
    }

    // MARK: - Font (§4 Type)

    public enum Font {
        public static let tab: SwiftUI.Font = .system(size: 13, weight: .regular)
        public static let pill: SwiftUI.Font = .system(size: 12.5, weight: .medium)
        public static let closeButton: SwiftUI.Font = .system(size: 9, weight: .semibold)
        public static let sectionHeader: SwiftUI.Font = .system(size: 11, weight: .semibold)
        public static let sectionHeaderTracking: CGFloat = 0.5
        public static let sectionHeaderOpacity: Double = 0.55
        public static let row: SwiftUI.Font = .system(size: 13, weight: .regular)
        public static let rowSelected: SwiftUI.Font = .system(size: 13, weight: .medium)

        public static let tabNS: NSFont = .systemFont(ofSize: 13, weight: .regular)
        public static let pillNS: NSFont = .systemFont(ofSize: 12.5, weight: .medium)
        public static let sectionHeaderNS: NSFont = .systemFont(ofSize: 11, weight: .semibold)
        public static let rowNS: NSFont = .systemFont(ofSize: 13, weight: .regular)
        public static let rowSelectedNS: NSFont = .systemFont(ofSize: 13, weight: .medium)
    }
}
