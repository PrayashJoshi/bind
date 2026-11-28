import AppKit
import CoreGraphics
import Foundation
import Observation
import QuartzCore
import SwiftUI

/// Borderless child panel that shows the pet. It never takes the keyboard, so typing in a note carries on past it.
final class AgentPetPanel: NSPanel {
    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = true
        isMovableByWindowBackground = false     // the sprite view drags, so every move is clamped to the main column
        isExcludedFromWindowsMenu = true
        isReleasedWhenClosed = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// A layer-backed view that swaps `CALayer.contents` with nearest-neighbour filtering and no implicit animation.
final class PetSpriteView: NSView {
    var onHover: (() -> Void)?
    var onClick: ((Int) -> Void)?
    var onDrag: ((NSPoint) -> Void)?
    var menuProvider: (() -> NSMenu)?

    private var trackingArea: NSTrackingArea?
    private weak var lastRenderedImage: CGImage?
    private var dragStartMouseScreen: NSPoint = .zero
    private var dragStartWindowOrigin: NSPoint = .zero
    private var didDrag = false
    private var isControlClick = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func makeBackingLayer() -> CALayer {
        let layer = CALayer()
        layer.magnificationFilter = .nearest
        layer.minificationFilter = .nearest
        layer.contentsGravity = .resizeAspect
        layer.isOpaque = false
        layer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "contentsRect": NSNull()]
        return layer
    }

    func displayFrame(_ image: CGImage) {
        guard lastRenderedImage !== image else { return }
        lastRenderedImage = image
        layer?.contents = image
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { onHover?() }

    override func mouseDown(with event: NSEvent) {
        // Control-click takes AppKit's menu path, the same as a right click.
        if event.modifierFlags.contains(.control) {
            isControlClick = true
            super.mouseDown(with: event)
            return
        }
        isControlClick = false
        didDrag = false
        dragStartMouseScreen = NSEvent.mouseLocation
        dragStartWindowOrigin = window?.frame.origin ?? .zero
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isControlClick else { return }
        let current = NSEvent.mouseLocation
        let dx = current.x - dragStartMouseScreen.x
        let dy = current.y - dragStartMouseScreen.y
        if didDrag || hypot(dx, dy) >= 3 {
            didDrag = true
            onDrag?(NSPoint(x: dragStartWindowOrigin.x + dx, y: dragStartWindowOrigin.y + dy))
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard !isControlClick else { isControlClick = false; return }
        if !didDrag { onClick?(max(1, event.clickCount)) }
        didDrag = false
    }

    override func menu(for event: NSEvent) -> NSMenu? { menuProvider?() }
}

/// The pet: a sprite in a child panel over the main window, and a small chat popup that comes up beside it
/// whenever the agent has something to say and the chat panel isn't showing it already.
///
/// It reads the chat (`AgentActivity`) and never sits inside the engine. Everything it sends goes through
/// `ChatViewModel.shared`, so the popup, the composer and the history are one conversation with one draft.
/// Off until switched on in Settings, and while it is off nothing is built: no atlas, no panels, no observation.
@Observable
@MainActor
public final class AgentPetController {
    public static let shared = AgentPetController()

    public static let enabledKey = "bind.agentPet.enabled"
    public static let selectedPetIDKey = "bind.agentPet.selectedID"
    public static let scaleKey = "bind.agentPet.scale"
    public static let offsetXKey = "bind.agentPet.position.x"
    public static let offsetYKey = "bind.agentPet.position.y"
    public static let anchorRightKey = "bind.agentPet.position.right"
    public static let chimeKey = "bind.agentPet.chime"
    public static let chimeSoundKey = "bind.agentPet.chimeSound"

    /// From the window's bottom-left corner, until the pet is dragged to somewhere nearer the right.
    public static let defaultOffsetX: CGFloat = 16
    public static let defaultOffsetY: CGFloat = 16
    public static let defaultScale: Double = 0.5   // 96×104 pt, an exact 2× of the 192×208 cell
    /// A reply that asks nothing leaves after this long. One that asks a question stays five times as long.
    public static let bubbleAutoDismissSeconds: TimeInterval = 90

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored public let petsRoot: URL

    public var isEnabled: Bool {
        didSet {
            guard oldValue != isEnabled else { return }
            defaults.set(isEnabled, forKey: Self.enabledKey)
            syncPanelVisibility()
        }
    }

    public var selectedPetID: String {
        didSet {
            guard oldValue != selectedPetID else { return }
            defaults.set(selectedPetID, forKey: Self.selectedPetIDKey)
            if isEnabled { reloadActiveAtlas() }
        }
    }

    public var scale: Double {
        didSet {
            let clamped = min(max(scale, 0.35), 1.0)
            if scale != clamped { scale = clamped; return }
            guard oldValue != scale else { return }
            defaults.set(scale, forKey: Self.scaleKey)
            updatePanelFrame()
        }
    }

    /// A short system sound when a reply arrives, a tool needs you, or a run fails.
    public var chimeEnabled: Bool {
        didSet { if oldValue != chimeEnabled { defaults.set(chimeEnabled, forKey: Self.chimeKey) } }
    }

    /// The name of one of macOS's own sounds.
    public var chimeSound: String {
        didSet { if oldValue != chimeSound { defaults.set(chimeSound, forKey: Self.chimeSoundKey) } }
    }

    public private(set) var state: PetAnimationState = .idle
    public private(set) var activeManifest: PetFolder.Manifest = PetFolder.builtInManifest

    // MARK: What the popup shows

    /// What the chat says the agent is doing. The popup's views read this.
    private(set) var activity = AgentActivity()
    /// The popup is wanted: a run started, the person asked for it, or a reply came in.
    public private(set) var bubbleShown = false
    /// The chat panel is open on the active tab, so it already shows everything the popup would.
    public private(set) var chatVisible = false
    public private(set) var placement: PetBubbleLayout.VerticalPlacement = .abovePet
    public private(set) var tailCenterX: CGFloat = 48
    public private(set) var bubbleWidth: CGFloat = PetBubbleSizing.compactWidth
    public private(set) var maxReplyHeight: CGFloat = 240
    /// Bumped to put the keyboard in the popup's reply field.
    public private(set) var focusReplyRequest = 0
    /// Which earlier question the popup shows: 0 is the latest, 1 the one before.
    public private(set) var reviewOffset = 0
    /// Which way the last step went, so the new words slide in from that side.
    public private(set) var stepsOlder = true
    /// Counts steps through the questions, so the slide plays for a step and not for a new question arriving.
    public private(set) var stepTick = 0
    /// While stepping through questions, the height the body keeps so the card doesn't jump between short and long answers.
    private(set) var holdHeight: CGFloat?

    /// The popup is on screen. It stays out of the way of the chat panel, which shows the same words.
    public var isBubbleVisible: Bool { isEnabled && bubbleShown && !chatVisible }

    // MARK: Not observed

    @ObservationIgnored public private(set) var frameIndex = 0
    @ObservationIgnored public private(set) var currentAtlas: PetAtlas?
    @ObservationIgnored private(set) var panel: AgentPetPanel?
    @ObservationIgnored public private(set) var bubblePanel: AgentPetBubblePanel?
    @ObservationIgnored private var spriteView: PetSpriteView?
    @ObservationIgnored private weak var parentWindow: NSWindow?
    @ObservationIgnored private weak var layout: LayoutState?

    @ObservationIgnored private var frameTimer: Timer?
    @ObservationIgnored private var settleTask: Task<Void, Never>?
    @ObservationIgnored private var dismissTask: Task<Void, Never>?
    @ObservationIgnored private var observation: Task<Void, Never>?
    @ObservationIgnored private var idleTicksRemaining = 0
    @ObservationIgnored private var stateBeforeDrag: PetAnimationState?
    @ObservationIgnored private var bubbleSize: NSSize = .zero
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    /// The reply field wants the keyboard and its view wasn't there yet to take it.
    @ObservationIgnored var focusPending = false
    @ObservationIgnored private var bodyHeight: CGFloat = 0
    /// When the last reply was sent from the popup. Cleared when its answer arrives.
    @ObservationIgnored private var replySentAt: Date?
    /// A chat switched by the popup itself keeps the popup open. One switched elsewhere closes it.
    @ObservationIgnored private var keepBubbleThroughSessionChange = false
    /// A chat that has just been opened: the words that load into it are old news.
    @ObservationIgnored private var quietLoad = false
    @ObservationIgnored private var swipe = PetSwipeTracker()
    @ObservationIgnored private var swallowMomentum = false
    @ObservationIgnored private var swipeMonitor: Any?

    // Seams for tests.
    @ObservationIgnored var playSound: (String) -> Void = { PetChime.play($0) }
    @ObservationIgnored var secondsSinceLastKey: () -> TimeInterval = {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
    }
    @ObservationIgnored var isAppActive: () -> Bool = { NSApp?.isActive == true }

    /// Idle settles after two loops, so a resting pet uses no timer wakeups at all.
    private static let maxIdleLoopsBeforeRest = 2

    public init(defaults: UserDefaults = .standard, petsRoot: URL = BindStoragePaths.petsDirectory) {
        self.defaults = defaults
        self.petsRoot = petsRoot
        self.isEnabled = defaults.bool(forKey: Self.enabledKey)      // off until the person turns it on
        self.selectedPetID = defaults.string(forKey: Self.selectedPetIDKey) ?? PetFolder.builtInID
        self.chimeEnabled = defaults.object(forKey: Self.chimeKey) as? Bool ?? true
        self.chimeSound = defaults.string(forKey: Self.chimeSoundKey) ?? PetChime.defaultSound
        if defaults.object(forKey: Self.scaleKey) != nil {
            self.scale = min(max(defaults.double(forKey: Self.scaleKey), 0.35), 1.0)
        } else {
            self.scale = Self.defaultScale
        }
    }

    // MARK: - Attachment

    /// Called once the window exists.
    public func attach(to window: NSWindow) {
        parentWindow = window
        installObservers(for: window)
        syncPanelVisibility()
    }

    /// Called once the layout exists, so the pet can follow the right panel and the sidebar.
    func attach(layout: LayoutState) {
        self.layout = layout
        startObservingIfNeeded()
    }

    public func toggle() { isEnabled.toggle() }

    public var panelSize: NSSize {
        NSSize(width: round(CGFloat(PetAtlas.cellWidth) * CGFloat(scale)),
               height: round(CGFloat(PetAtlas.cellHeight) * CGFloat(scale)))
    }

    public func resetPosition() {
        defaults.removeObject(forKey: Self.offsetXKey)
        defaults.removeObject(forKey: Self.offsetYKey)
        defaults.removeObject(forKey: Self.anchorRightKey)
        updatePanelFrame()
    }

    // MARK: - Atlas

    /// Loads the chosen pet's sprites. Only runs while the pet is on.
    public func reloadActiveAtlas() {
        if selectedPetID == PetFolder.builtInID {
            currentAtlas = .builtIn
            activeManifest = PetFolder.builtInManifest
        } else if let installed = PetFolder.installed(root: petsRoot).first(where: { $0.id == selectedPetID }),
                  let loaded = try? PetAtlas.load(from: installed.spritesheetURL) {
            currentAtlas = loaded
            activeManifest = installed.manifest
        } else {
            currentAtlas = .builtIn
            activeManifest = PetFolder.builtInManifest
            if selectedPetID != PetFolder.builtInID { selectedPetID = PetFolder.builtInID }
        }
        frameIndex = 0
        applyCurrentFrame()
        wakeIdleIfNeeded()
    }

    // MARK: - Following the chat

    /// Everything the pet reads, in one value, so one change of any of it is one update.
    struct Presentation: Equatable, Sendable {
        var activity: AgentActivity
        var chatVisible: Bool
    }

    private func readPresentation() -> Presentation {
        Presentation(activity: .read(from: .shared), chatVisible: layout?.rightPanelMode == .chat)
    }

    private func startObservingIfNeeded() {
        guard isEnabled, layout != nil, observation == nil else { return }
        // Cancelled when the pet is switched off, which is what ends it.
        observation = Task { @MainActor [weak self] in
            guard let controller = self else { return }
            let updates = Observations<Presentation, Never> { controller.readPresentation() }
            for await presentation in updates {
                if Task.isCancelled { return }
                controller.apply(presentation)
            }
        }
    }

    private func stopObserving() {
        observation?.cancel()
        observation = nil
    }

    /// Takes in one reading of the chat and the layout.
    func apply(_ presentation: Presentation) {
        let old = activity
        let new = presentation.activity

        if activity != new { activity = new }

        // Opening the chat hands the conversation over to it, and the popup steps aside for good.
        if presentation.chatVisible && !chatVisible { bubbleShown = false }
        chatVisible = presentation.chatVisible

        // A different conversation is not this run's news: it neither celebrates, chimes nor pops up.
        if old.sessionID != new.sessionID {
            if !keepBubbleThroughSessionChange { bubbleShown = false }
            keepBubbleThroughSessionChange = false
            quietLoad = true
            replySentAt = nil
            reviewOffset = 0
            holdHeight = nil
            bubbleWidth = PetBubbleSizing.compactWidth
            transition(to: .idle)
        } else if old.phase != new.phase {
            phaseChanged(from: old.phase, to: new)
        }

        // A new question brings the popup back to the latest answer, and never leaves it past the first.
        if new.exchangeCount != old.exchangeCount { reviewOffset = 0; holdHeight = nil }
        reviewOffset = min(reviewOffset, max(new.exchangeCount - 1, 0))

        // The popup widens as the reply grows and never narrows within a run, so it doesn't breathe while streaming.
        let width = PetBubbleSizing.width(forCharacters: new.reply?.content.count ?? 0)
        if width > bubbleWidth { bubbleWidth = width }
        if isBubbleVisible { updatePanelFrame() }
        syncBubblePanel()
    }

    private func phaseChanged(from old: AgentActivity.Phase, to new: AgentActivity) {
        if new.isLive { quietLoad = false }
        switch new.phase {
        case .thinking, .working, .needsYou:
            if !old.isLiveShape {
                bubbleWidth = PetBubbleSizing.compactWidth     // a new run starts small and grows with its reply
                bubbleShown = true
            }
            if new.phase == .needsYou && old != .needsYou { chime() }
            scheduleDismiss(cancelOnly: true)
            transition(to: PetAnimationState.state(for: new.phase, usedTools: new.usedTools))
        case .done, .failed:
            if quietLoad && !old.isLiveShape {              // a chat that was just opened, finishing loading
                quietLoad = false
                transition(to: .idle)
                return
            }
            if old.isLiveShape {                            // only a run seen from its start is news
                bubbleShown = true
                chime()
                if new.phase == .done { takeKeyboardIfUntouched() }
            }
            scheduleDismiss(cancelOnly: false)
            transition(to: PetAnimationState.state(for: new.phase, usedTools: new.usedTools))
        case .idle:
            if !new.hasContent { bubbleShown = false }
            transition(to: .idle)
        }
    }

    // MARK: - Sound and the keyboard

    func markReplySent(at date: Date) { replySentAt = date }

    private func chime() {
        // Someone looking at the chat panel in front of them doesn't need telling.
        guard chimeEnabled, !(chatVisible && isAppActive()) else { return }
        playSound(chimeSound)
    }

    /// The popup's answer is in. If nothing has been typed anywhere since the reply was sent, the person is
    /// waiting for it, so the field is ready for the next message. If they have gone back to typing, it stays out of the way.
    private func takeKeyboardIfUntouched() {
        guard let sentAt = replySentAt else { return }
        replySentAt = nil
        guard isBubbleVisible, isAppActive() else { return }
        let sinceSend = Date().timeIntervalSince(sentAt)
        // The key that sent it counts as before the send; any key after it does not.
        guard secondsSinceLastKey() >= sinceSend - 0.1 else { return }
        focusReply()
    }

    // MARK: - Popup actions

    /// Hides the popup. A click on the pet, or the menu, brings the last reply back.
    public func dismissBubble() {
        dismissTask?.cancel()
        dismissTask = nil
        bubbleShown = false
        holdHeight = nil
        if bubblePanel?.isKeyWindow == true { parentWindow?.makeKey() }
        syncBubblePanel()
    }

    /// Shows the popup, and with `focusing` puts the keyboard in its reply field.
    public func showBubble(focusing: Bool) {
        guard isEnabled else { return }
        if chatVisible { openChat(); return }
        bubbleShown = true
        syncBubblePanel()
        if focusing { focusReply() }
    }

    /// The keyboard goes to the popup's reply field. This is the one place the popup becomes the key window.
    public func focusReply() {
        guard isEnabled else { return }
        if chatVisible { openChat(); return }
        bubbleShown = true
        syncBubblePanel()
        bubblePanel?.makeKey()
        focusPending = true
        focusReplyRequest &+= 1
    }

    /// The conversation on the side: the right panel on Chat with the composer ready, the same session the popup shows.
    public func openChat() {
        guard let layout else { return }
        NSApp.activate()
        parentWindow?.makeKeyAndOrderFront(nil)
        layout.focus(.composer)
        bubbleShown = false
        syncBubblePanel()
    }

    /// A fresh chat, started from the popup: the panel stays closed and the field is ready.
    public func startNewChat() {
        guard isEnabled else { return }
        keepBubbleThroughSessionChange = true
        ChatViewModel.shared.newSession()
        reviewOffset = 0
        focusReply()
    }

    /// Another chat from the popup's list. It replaces the one shown, here and in the panel.
    public func switchChat(to id: UUID) {
        let chat = ChatViewModel.shared
        guard id != chat.sessionId, !chat.isStreaming else { return }
        keepBubbleThroughSessionChange = true
        chat.loadSession(id)
        reviewOffset = 0
        bubbleShown = true
        syncBubblePanel()
    }

    /// The whole list of chats is in the side panel's history.
    public func showAllChats() {
        guard let layout else { return }
        let chat = ChatViewModel.shared
        layout.setRightPanelMode(.chat)
        chat.showHistory = true
        Task { await chat.loadSessionList() }
        openChat()
    }

    /// One step through the chat's questions, by a swipe on the pet or the keyboard.
    func stepExchange(_ step: PetSwipeTracker.Step) {
        showExchange(back: step == .older ? reviewOffset + 1 : reviewOffset - 1)
    }

    /// The question `back` before the latest (0 is the latest), from the counter, a swipe or the keyboard.
    func showExchange(back target: Int) {
        guard target >= 0, target < max(activity.exchangeCount, 1), target != reviewOffset else { return }
        if holdHeight == nil { holdHeight = bodyHeight }
        stepsOlder = target > reviewOffset            // set first, so the slide knows which way to come from
        reviewOffset = target
        stepTick &+= 1
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    /// The popup reports how tall its body is. While stepping, the card never gets shorter than the tallest it has been.
    func noteBodyHeight(_ height: CGFloat) {
        bodyHeight = height
        if let held = holdHeight, height > held + 0.5 { holdHeight = height }
    }

    /// The list of chats, as a native menu that opens upward from the header so it never covers the answer.
    public func showChatMenu() {
        let chat = ChatViewModel.shared
        let menu = NSMenu()
        menu.autoenablesItems = false

        func add(_ title: String, symbol: String? = nil, action: Selector, id: UUID? = nil, checked: Bool = false, enabled: Bool = true) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = id
            item.state = checked ? .on : .off
            item.isEnabled = enabled
            if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            menu.addItem(item)
        }
        add("New Chat", symbol: "square.and.pencil", action: #selector(contextMenuNewChat))
        menu.addItem(.separator())
        for meta in chat.sessionList.prefix(8) {
            let current = meta.id == chat.sessionId
            add(meta.title, action: #selector(chooseChat(_:)), id: meta.id, checked: current, enabled: current || !chat.isStreaming)
        }
        menu.addItem(.separator())
        add("All Chats…", symbol: "clock.arrow.circlepath", action: #selector(chooseAllChats))

        // The pointer is on the header button that was clicked, so the menu's bottom edge goes just above it.
        let mouse = NSEvent.mouseLocation
        menu.popUp(positioning: nil, at: NSPoint(x: mouse.x - 14, y: mouse.y + 14 + menu.size.height), in: nil)
    }

    @objc private func chooseChat(_ item: NSMenuItem) {
        if let id = item.representedObject as? UUID { switchChat(to: id) }
    }
    @objc private func chooseAllChats() { showAllChats() }

    /// For a tool waiting on a yes: its sheet is on the main window.
    public func bringWindowForward() {
        NSApp.activate()
        parentWindow?.makeKeyAndOrderFront(nil)
    }

    /// Sends what the reply field holds, in the chat's own draft, and gives the keyboard back to the document.
    public func sendReply() {
        let chat = ChatViewModel.shared
        let text = chat.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !chat.pendingAttachments.isEmpty else { return }
        if chat.layoutState == nil { chat.layoutState = layout }
        bubbleShown = true
        reviewOffset = 0
        holdHeight = nil
        markReplySent(at: Date())
        if bubblePanel?.isKeyWindow == true { parentWindow?.makeKey() }
        Task { @MainActor in
            await chat.bootstrap()
            chat.sendMessage()
        }
    }

    private func scheduleDismiss(cancelOnly: Bool) {
        dismissTask?.cancel()
        dismissTask = nil
        guard !cancelOnly else { return }
        let seconds = activity.asksQuestion ? Self.bubbleAutoDismissSeconds * 5 : Self.bubbleAutoDismissSeconds
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            // Someone typing in it, or about to, keeps it.
            if self.bubblePanel?.isKeyWindow == true || !ChatViewModel.shared.inputText.isEmpty { return }
            self.dismissBubble()
        }
    }

    /// A click on the pet: with the chat open it goes there, otherwise it shows or hides the popup. A second click opens the chat.
    func handlePetClick(clickCount: Int) {
        if clickCount >= 2 || chatVisible {
            transition(to: .waving)
            openChat()
            return
        }
        if bubbleShown {
            dismissBubble()
        } else {
            transition(to: .waving)
            showBubble(focusing: true)
        }
    }

    // MARK: - Animation

    /// Shows `newState` from its first frame. `force` also restarts a state it is already in.
    public func transition(to newState: PetAnimationState, force: Bool = false) {
        guard isEnabled || force else { return }
        settleTask?.cancel()
        settleTask = nil

        let changed = state != newState
        state = newState
        if changed || force {
            frameIndex = 0
            applyCurrentFrame()
        }
        if newState == .idle { idleTicksRemaining = newState.frameCount * Self.maxIdleLoopsBeforeRest }

        if let delay = newState.settleDelay {
            let returnTarget: PetAnimationState = (newState == .runningLeft || newState == .runningRight)
                ? (stateBeforeDrag ?? .idle) : .idle
            settleTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                self.stateBeforeDrag = nil
                self.transition(to: returnTarget)
            }
        }
        updateTimerState()
    }

    /// Advances one frame and hands it to the layer.
    public func stepFrame() {
        let count = state.frameCount
        guard count > 0 else { return }
        if state == .idle && idleTicksRemaining > 0 {
            idleTicksRemaining -= 1
            if idleTicksRemaining == 0 {
                frameIndex = 0
                applyCurrentFrame()
                stopTimer()
                return
            }
        }
        frameIndex = (frameIndex + 1) % count
        applyCurrentFrame()
    }

    public var currentFrameImage: CGImage? { currentAtlas?.frame(for: state, at: frameIndex) }

    private func applyCurrentFrame() {
        if let image = currentFrameImage { spriteView?.displayFrame(image) }
    }

    private func wakeIdleIfNeeded() {
        guard state == .idle else { return }
        idleTicksRemaining = state.frameCount * Self.maxIdleLoopsBeforeRest
        updateTimerState()
    }

    private var shouldRunTimer: Bool {
        guard isEnabled, let panel, panel.isVisible, NSApp?.isActive != false,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return false }
        return !(state == .idle && idleTicksRemaining <= 0)
    }

    private func updateTimerState() {
        stopTimer()
        guard shouldRunTimer else { return }
        let interval = 1.0 / state.fps
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.stepFrame() }
        }
        timer.tolerance = interval * 0.25      // lets macOS batch the wakeups with the display's
        RunLoop.main.add(timer, forMode: .common)
        frameTimer = timer
    }

    private func stopTimer() {
        frameTimer?.invalidate()
        frameTimer = nil
    }

    // MARK: - Panels

    private func ensurePanel() -> AgentPetPanel {
        if let panel { return panel }
        let rect = NSRect(origin: .zero, size: panelSize)
        let newPanel = AgentPetPanel(contentRect: rect)
        let view = PetSpriteView(frame: rect)
        view.autoresizingMask = [.width, .height]
        view.onHover = { [weak self] in self?.wakeIdleIfNeeded() }
        view.onClick = { [weak self] count in self?.handlePetClick(clickCount: count) }
        view.onDrag = { [weak self] origin in self?.movePet(toProposedOrigin: origin) }
        view.menuProvider = { [weak self] in self?.buildContextMenu() ?? NSMenu() }
        newPanel.contentView = view
        if let image = currentFrameImage { view.displayFrame(image) }
        spriteView = view
        panel = newPanel
        return newPanel
    }

    private func ensureBubblePanel() -> AgentPetBubblePanel {
        if let bubblePanel { return bubblePanel }
        let newPanel = AgentPetBubblePanel(contentRect: NSRect(x: 0, y: 0, width: PetBubbleLayout.maxBubbleWidth, height: 80))
        newPanel.onCancel = { [weak self] in self?.dismissBubble() }
        newPanel.onShortcut = { [weak self] event in self?.forward(event) ?? false }
        let host = PetBubbleHostingView(rootView: AgentPetBubbleContainerView(controller: self, chat: .shared))
        host.sizingOptions = []                     // the panel is sized from what the view reports, not by constraints
        newPanel.contentView = host
        bubblePanel = newPanel
        return newPanel
    }

    /// A Bind shortcut typed in the reply field: the popup lets go and the main window takes it.
    private func forward(_ event: NSEvent) -> Bool {
        // ⌥⌘← and ⌥⌘→ step through the questions without leaving the field.
        if event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command, .option],
           event.keyCode == 123 || event.keyCode == 124 {
            stepExchange(event.keyCode == 123 ? .older : .newer)
            return true
        }
        guard let parentWindow, KeymapStore.shared.action(for: event, activeScopes: [.global]) != nil else { return false }
        parentWindow.makeKey()
        return parentWindow.performKeyEquivalent(with: event)
    }

    private func syncPanelVisibility() {
        guard isEnabled, let parentWindow else {
            stopTimer()
            stopObserving()
            dismissTask?.cancel()
            dismissTask = nil
            bubbleShown = false
            for window in [bubblePanel, panel] {
                guard let window else { continue }
                parentWindow?.removeChildWindow(window)
                window.orderOut(nil)
            }
            // Nothing stays in memory for a pet that is off.
            currentAtlas = nil
            state = .idle
            return
        }
        if currentAtlas == nil { reloadActiveAtlas() }
        let petPanel = ensurePanel()
        updatePanelFrame()
        if petPanel.parent != parentWindow { parentWindow.addChildWindow(petPanel, ordered: .above) }
        petPanel.orderFront(nil)
        startObservingIfNeeded()
        syncBubblePanel()
        wakeIdleIfNeeded()
    }

    private func syncBubblePanel() {
        updateSwipeMonitor()
        guard isBubbleVisible, let parentWindow else {
            if let bubblePanel, bubblePanel.isVisible {
                if bubblePanel.isKeyWindow { parentWindow?.makeKey() }
                parentWindow?.removeChildWindow(bubblePanel)
                bubblePanel.orderOut(nil)
            }
            return
        }
        let bPanel = ensureBubblePanel()
        let appearing = !bPanel.isVisible
        updatePanelFrame()
        if bPanel.parent != parentWindow { parentWindow.addChildWindow(bPanel, ordered: .above) }
        if appearing {
            fadeIn(bPanel)
            if ChatViewModel.shared.sessionList.isEmpty { Task { await ChatViewModel.shared.loadSessionList() } }
        }
    }

    // MARK: - Swiping through questions

    /// Listens for scroll events only while the popup is up. The swipe goes on the pet, which never moves,
    /// not on the popup, whose size changes with each answer.
    private func updateSwipeMonitor() {
        if isBubbleVisible, swipeMonitor == nil {
            swipeMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                let swallow = MainActor.assumeIsolated { self?.handleScroll(event) ?? false }
                return swallow ? nil : event
            }
        } else if !isBubbleVisible, let monitor = swipeMonitor {
            NSEvent.removeMonitor(monitor)
            swipeMonitor = nil
            swipe = PetSwipeTracker()
        }
    }

    /// True to swallow the event: a sideways swipe over the pet is a step, not a scroll.
    private func handleScroll(_ event: NSEvent) -> Bool {
        guard let panel, event.window === panel, event.hasPreciseScrollingDeltas else { return false }
        // The tail of a swipe's momentum belongs to the swipe, so it can't start another.
        if !event.momentumPhase.isEmpty { return swallowMomentum }
        let fingers: CGFloat = event.isDirectionInvertedFromDevice ? 1 : -1
        let result = swipe.feed(
            began: event.phase.contains(.began) || event.phase.contains(.mayBegin),
            ended: event.phase.contains(.ended) || event.phase.contains(.cancelled),
            dx: event.scrollingDeltaX * fingers,
            dy: event.scrollingDeltaY * fingers
        )
        if let step = result.step {
            stepExchange(step)
            // The pet looks the way it went.
            if state != .runningLeft && state != .runningRight { stateBeforeDrag = state }
            transition(to: step == .older ? .runningLeft : .runningRight)
        }
        swallowMomentum = result.consumed
        return result.consumed
    }

    private func fadeIn(_ window: NSWindow) {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        window.alphaValue = reduce ? 1 : 0
        window.orderFront(nil)
        guard !reduce else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = BindStyle.Motion.fadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            window.animator().alphaValue = 1
        }
    }

    /// The popup reports its size, and the panel follows. Called from the view's geometry change.
    func bubbleContentResized(_ size: CGSize) {
        let rounded = NSSize(width: ceil(size.width), height: ceil(size.height))
        guard abs(rounded.width - bubbleSize.width) >= 1 || abs(rounded.height - bubbleSize.height) >= 1 else { return }
        bubbleSize = rounded
        if isBubbleVisible { updatePanelFrame() }
    }

    // MARK: - Placement

    /// Where the pet may go: the whole window below the tab strip, sidebars included. It's the person's call
    /// where it sits, so it can hover over the file tree or the chat as readily as over a note.
    var playArea: NSRect? {
        guard let window = parentWindow, let content = window.contentView else { return nil }
        let full = window.convertToScreen(content.convert(content.bounds, to: nil))
        return NSRect(x: full.minX, y: full.minY, width: max(full.width, 1), height: max(full.height - BindStyle.Size.tabBar, 1))
    }

    /// A remembered place: the distance from the bottom, and from the left edge or the right one, whichever the
    /// pet was nearer when it was dropped, so it stays by that edge when the window is resized.
    nonisolated struct Anchor: Equatable, Sendable {
        var x: CGFloat
        var y: CGFloat
        var fromRight: Bool

        static func nearest(origin: NSPoint, size: NSSize, in area: NSRect) -> Anchor {
            let fromRight = origin.x + size.width / 2 > area.midX
            return Anchor(x: fromRight ? area.maxX - size.width - origin.x : origin.x - area.minX,
                          y: origin.y - area.minY, fromRight: fromRight)
        }

        func origin(size: NSSize, in area: NSRect) -> NSPoint {
            NSPoint(x: fromRight ? area.maxX - size.width - x : area.minX + x, y: area.minY + y)
        }
    }

    private var storedAnchor: Anchor {
        Anchor(
            x: defaults.object(forKey: Self.offsetXKey) != nil ? CGFloat(defaults.double(forKey: Self.offsetXKey)) : Self.defaultOffsetX,
            y: defaults.object(forKey: Self.offsetYKey) != nil ? CGFloat(defaults.double(forKey: Self.offsetYKey)) : Self.defaultOffsetY,
            fromRight: defaults.bool(forKey: Self.anchorRightKey)
        )
    }

    func updatePanelFrame() {
        guard panel != nil, let area = playArea else { return }
        applyFrames(area: area, proposedPetOrigin: storedAnchor.origin(size: panelSize, in: area))
    }

    private func applyFrames(area: NSRect, proposedPetOrigin: NSPoint) {
        guard let panel else { return }
        maxReplyHeight = PetBubbleSizing.maxReplyHeight(columnHeight: area.height)
        let wantsBubble = isBubbleVisible
        let measured = bubbleSize == .zero ? NSSize(width: bubbleWidth + 20, height: 120) : bubbleSize
        let resolved = PetBubbleLayout.resolve(
            parentFrame: area,
            proposedPetOrigin: proposedPetOrigin,
            petSize: panelSize,
            bubbleSize: measured,
            topChromeInset: 8,
            edgeInset: 8
        )
        if placement != resolved.placement { placement = resolved.placement }
        if abs(tailCenterX - resolved.tailCenterX) >= 0.5 { tailCenterX = resolved.tailCenterX }
        panel.setFrame(resolved.petFrame, display: true)
        if wantsBubble, let bubblePanel { bubblePanel.setFrame(resolved.bubbleFrame, display: true) }
    }

    /// A drag: kept inside the window, remembered from the nearer side, and the pet runs the way it goes.
    public func movePet(toProposedOrigin proposedOrigin: NSPoint) {
        guard let panel, let area = playArea else { return }
        let previousX = panel.frame.origin.x
        applyFrames(area: area, proposedPetOrigin: proposedOrigin)

        let origin = panel.frame.origin
        let anchor = Anchor.nearest(origin: origin, size: panel.frame.size, in: area)
        defaults.set(Double(anchor.x), forKey: Self.offsetXKey)
        defaults.set(Double(anchor.y), forKey: Self.offsetYKey)
        defaults.set(anchor.fromRight, forKey: Self.anchorRightKey)

        let dx = origin.x - previousX
        if abs(dx) >= 1 {
            if state != .runningLeft && state != .runningRight { stateBeforeDrag = state }
            transition(to: dx > 0 ? .runningRight : .runningLeft)
        }
    }

    private func installObservers(for window: NSWindow) {
        let center = NotificationCenter.default
        for observer in observers { center.removeObserver(observer) }
        observers.removeAll()
        for name in [NSWindow.didResizeNotification, NSWindow.didMoveNotification] {
            observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePanelFrame() }
            })
        }
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopTimer() }
        })
        observers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.wakeIdleIfNeeded() }
        })
    }

    // MARK: - Context menu

    public func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        let header = NSMenuItem(title: "\(activeManifest.displayName) — \(state.label)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        @discardableResult
        func add(_ title: String, _ symbol: String, _ selector: Selector, checked: Bool = false) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            item.state = checked ? .on : .off
            menu.addItem(item)
            return item
        }
        add("Ask…", "text.bubble", #selector(contextMenuAsk))
        add("New Chat", "square.and.pencil", #selector(contextMenuNewChat))
        add("Open Chat", "sidebar.right", #selector(contextMenuOpenChat))
        if activity.hasContent { add(bubbleShown ? "Hide Reply" : "Show Last Reply", "text.bubble.fill", #selector(contextMenuToggleBubble)) }
        if ChatViewModel.shared.isStreaming { add("Stop Generating", "stop.circle", #selector(contextMenuStop)) }
        menu.addItem(.separator())
        add("Chime", "bell", #selector(contextMenuChime), checked: chimeEnabled)
        add("Wave", "hand.wave", #selector(contextMenuWave))
        add("Reset Position", "arrow.counterclockwise", #selector(contextMenuReset))
        add("Pet Settings…", "gearshape", #selector(contextMenuSettings))
        menu.addItem(.separator())
        add("Hide Pet", "eye.slash", #selector(contextMenuHide))
        return menu
    }

    @objc private func contextMenuAsk() { focusReply() }
    @objc private func contextMenuOpenChat() { openChat() }
    @objc private func contextMenuToggleBubble() { bubbleShown ? dismissBubble() : showBubble(focusing: false) }
    @objc private func contextMenuStop() { ChatViewModel.shared.cancelStream() }
    @objc private func contextMenuNewChat() { startNewChat() }
    @objc private func contextMenuChime() { chimeEnabled.toggle() }
    @objc private func contextMenuWave() { transition(to: .waving) }
    @objc private func contextMenuReset() { resetPosition() }
    @objc private func contextMenuSettings() { layout?.openSettingsTab(category: .pet) }
    @objc private func contextMenuHide() { isEnabled = false }
}

/// The short sounds macOS ships with, played by name.
enum PetChime {
    static let defaultSound = "Tink"

    /// The names in the system's sounds folder, sorted.
    static func availableSounds() -> [String] {
        let folder = URL(fileURLWithPath: "/System/Library/Sounds")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasSuffix(".aiff") }.map { String($0.dropLast(5)) }.sorted()
    }

    static func play(_ name: String) {
        guard let sound = NSSound(named: name) ?? NSSound(named: defaultSound) else { return }
        sound.stop()
        sound.play()
    }
}

private extension AgentActivity.Phase {
    /// The phases of a run that is under way.
    var isLiveShape: Bool { self == .thinking || self == .working || self == .needsYou }
}
