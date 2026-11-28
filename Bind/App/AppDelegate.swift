//
//  AppDelegate.swift
//  Bind
//
//  App delegate managing the custom BindWindow and application lifecycle.
//

import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: BindWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        createAndShowWindow()
        LibraryEventHub.shared.attach(to: .shared)
        Task { await LibraryWatcher.shared.start() }
        startIndexing()
    }

    /// The search index follows library events, catches up at launch, and pauses after 60 s in the background.
    private func startIndexing() {
        Task { await IndexingService.shared.start() }
        Task.detached(priority: .utility) { await SourceNameIndex.shared.run(store: .shared) { await BindStorageProvider.shared.imageURLs() }
        }
        Task { @MainActor in
            for await (done, total) in IndexingService.shared.activity {
                if total == 0 { ActivityTracker.shared.finish(.indexing) }
                else { ActivityTracker.shared.update(.indexing, label: "Indexing", done: done, total: total) }
            }
        }
        let digests = DigestLive.makeService()
        Task { @MainActor in
            for await event in LibraryEventHub.shared.subscribe() {
                if case .settled(let id) = event {
                    ActivityLog.shared.record(.edited, sourceID: id)
                    await digests?.sourceSettled(id)
                }
                await IndexingService.shared.handle(event)
            }
        }
        var pauseTask: Task<Void, Never>?
        let center = NotificationCenter.default
        center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in DocumentSessionStore.shared.settleAll() }
            pauseTask = Task {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled else { return }
                await IndexingService.shared.setPaused(true)
            }
        }
        center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            pauseTask?.cancel()
            Task { await IndexingService.shared.setPaused(false) }
        }
    }

    /// Edits are debounced; make sure the last ones reach disk before quitting.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        SurfaceStore.shared.saveAllPositions()
        Task {
            await DocumentSessionStore.shared.flushAll()
            await ActivityLog.shared.flush()
            // A note started outside Inbox keeps whatever name it had when it was made; settle it from its heading.
            for session in DocumentSessionStore.shared.sessionsAdoptingTitle {
                _ = await LayoutState.renameFromHeading(sourceID: session.sourceID, text: session.text, isNew: true,
                                                        locked: session.isLocked, provider: .shared)
            }
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            if let window {
                window.makeKeyAndOrderFront(nil)
            } else {
                createAndShowWindow()
            }
        }
        return true
    }

    private func createAndShowWindow() {
        let initialFrame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        let host = NSHostingController(rootView: RootView())
        host.sizingOptions = []                       // SwiftUI must not resize the window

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
        window.isReleasedWhenClosed = false
        window.setFrameAutosaveName("BindMainWindow")
        if !window.setFrameUsingName("BindMainWindow") {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        self.window = window
        AgentPetController.shared.attach(to: window)
    }
}
