//
//  WindowAndTokenTests.swift
//  BindTests
//
//  Tests for design tokens (§4), custom BindWindow, and window configuration.
//

import AppKit
import SwiftUI
import Testing
@testable import Bind

@MainActor
struct WindowAndTokenTests {

    @Test func sizeTokensMatchSpec() {
        #expect(BindStyle.Size.tabBar == 40)
        #expect(BindStyle.Size.toolbar == 30)
        #expect(BindStyle.Size.divider == 1)
        #expect(BindStyle.Size.resizeHitArea == 8)
        #expect(BindStyle.Size.sidebarDefault == 240)
        #expect(BindStyle.Size.sidebarMin == 160)
        #expect(BindStyle.Size.sidebarMax == 400)
        #expect(BindStyle.Size.rightPanelDefault == 420)
        #expect(BindStyle.Size.rightPanelMin == 280)
        #expect(BindStyle.Size.rightPanelMaxRatio == 0.60)
        #expect(BindStyle.Size.mainColumnMin == 320)
        #expect(BindStyle.Size.trafficLightInset == 80)
        #expect(BindStyle.Size.trafficLightFullscreenInset == 8)
        #expect(BindStyle.Size.trafficLightInset(isFullScreen: false) == 80)
        #expect(BindStyle.Size.trafficLightInset(isFullScreen: true) == 8)
    }

    @Test func radiusTokensMatchSpec() {
        #expect(BindStyle.Radius.tabTop == 8)
        #expect(BindStyle.Radius.tabConcave == 10)
        #expect(BindStyle.Radius.control == 8)
        #expect(BindStyle.Radius.pill == 9999)
    }

    @Test func motionTokensMatchSpec() {
        #expect(BindStyle.Motion.fastDuration == 0.2)
        #expect(BindStyle.Motion.slowDuration == 0.32)
        #expect(BindStyle.Motion.fadeDuration == 0.16)
    }

    @Test func dynamicColorsResolveByAppearance() {
        let lightAppearance = NSAppearance(named: .aqua)!
        let darkAppearance = NSAppearance(named: .darkAqua)!

        // Verify base color resolves differently in light vs dark
        var lightBase: (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        var darkBase: (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)

        lightAppearance.performAsCurrentDrawingAppearance {
            let srgb = BindStyle.Color.baseNS.usingColorSpace(.sRGB)!
            lightBase = (srgb.redComponent, srgb.greenComponent, srgb.blueComponent, srgb.alphaComponent)
        }
        darkAppearance.performAsCurrentDrawingAppearance {
            let srgb = BindStyle.Color.baseNS.usingColorSpace(.sRGB)!
            darkBase = (srgb.redComponent, srgb.greenComponent, srgb.blueComponent, srgb.alphaComponent)
        }

        // #E9EAEC vs #141415
        #expect(abs(lightBase.0 - (233.0 / 255.0)) < 0.01)
        #expect(abs(darkBase.0 - (20.0 / 255.0)) < 0.01)

        // Verify pane color resolves differently in light vs dark
        var lightPane: (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        var darkPane: (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)

        lightAppearance.performAsCurrentDrawingAppearance {
            let srgb = BindStyle.Color.paneNS.usingColorSpace(.sRGB)!
            lightPane = (srgb.redComponent, srgb.greenComponent, srgb.blueComponent, srgb.alphaComponent)
        }
        darkAppearance.performAsCurrentDrawingAppearance {
            let srgb = BindStyle.Color.paneNS.usingColorSpace(.sRGB)!
            darkPane = (srgb.redComponent, srgb.greenComponent, srgb.blueComponent, srgb.alphaComponent)
        }

        // #FFFFFF vs #232325
        #expect(abs(lightPane.0 - 1.0) < 0.01)
        #expect(abs(darkPane.0 - (35.0 / 255.0)) < 0.01)

        // Verify hairline alpha: 10% in light, 12% in dark
        var lightHairlineAlpha: CGFloat = 0
        var darkHairlineAlpha: CGFloat = 0

        lightAppearance.performAsCurrentDrawingAppearance {
            lightHairlineAlpha = BindStyle.Color.hairlineNS.alphaComponent
        }
        darkAppearance.performAsCurrentDrawingAppearance {
            darkHairlineAlpha = BindStyle.Color.hairlineNS.alphaComponent
        }

        #expect(abs(lightHairlineAlpha - 0.10) < 0.01)
        #expect(abs(darkHairlineAlpha - 0.12) < 0.01)
    }

    @Test func bindWindowConfigurationAndTrafficLightCentering() {
        let initialFrame = NSRect(x: 100, y: 100, width: 1000, height: 700)
        let host = NSHostingController(rootView: RootView())
        host.sizingOptions = []

        let window = BindWindow(
            contentRect: initialFrame,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = host
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.minSize = NSSize(width: 800, height: 500)
        window.setFrameAutosaveName("BindMainWindow")

        #expect(window.styleMask.contains(.fullSizeContentView))
        #expect(window.titleVisibility == .hidden)
        #expect(window.titlebarAppearsTransparent)
        #expect(window.titlebarSeparatorStyle == .none)
        #expect(window.minSize.width == 800)
        #expect(window.minSize.height == 500)
        #expect(window.frameAutosaveName == "BindMainWindow")

        // Trigger layout pass
        window.layoutIfNeeded()

        // Verify traffic light vertical positioning
        let centerFromTop = BindStyle.Size.tabBar / 2
        for type: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            if let button = window.standardWindowButton(type), let container = button.superview {
                let expectedY = container.frame.height - centerFromTop - button.frame.height / 2
                #expect(abs(button.frame.origin.y - expectedY) <= 0.5)
            }
        }
    }
}
