import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import Bind

struct AgentPetTests {
    fileprivate func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("pets-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Creates a synthetic 1536×1872 PNG spritesheet where cell `(col, row)` is filled with `(r: col * 28, g: row * 28, b: 180)`.
    fileprivate func writeSyntheticSheet(to url: URL, width: Int = PetAtlas.atlasWidth, height: Int = PetAtlas.atlasHeight) throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        // Flip so (0, 0) is top-left in bitmap coordinates
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)

        let cw = width / PetAtlas.columns
        let ch = height / PetAtlas.rows
        for row in 0..<PetAtlas.rows {
            for col in 0..<PetAtlas.columns {
                ctx.setFillColor(
                    red: CGFloat(col * 28) / 255.0,
                    green: CGFloat(row * 28) / 255.0,
                    blue: 180.0 / 255.0,
                    alpha: 1.0
                )
                ctx.fill(CGRect(x: col * cw, y: row * ch, width: cw, height: ch))
            }
        }
        let image = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    fileprivate func sampleCenterRGB(_ image: CGImage) -> (UInt8, UInt8, UInt8) {
        var pixel = [UInt8](repeating: 0, count: 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.draw(image, in: CGRect(x: -image.width / 2, y: -image.height / 2, width: image.width, height: image.height))
        return (pixel[0], pixel[1], pixel[2])
    }

    // MARK: - 1. 192×208 Frame Slicer & Atlas Contract

    @Test func builtInAtlasSlicesAllNineRowsAndFiftySevenFrames() {
        let atlas = PetAtlas.builtIn
        #expect(atlas.frames.count == PetAtlas.rows)
        let total = atlas.frames.reduce(0) { $0 + $1.count }
        #expect(total == PetAtlas.totalFrames)

        let expectedCounts = [6, 8, 8, 4, 5, 8, 6, 6, 6]
        for (idx, state) in PetAnimationState.allCases.enumerated() {
            #expect(state.rawValue == idx)
            #expect(state.frameCount == expectedCounts[idx])
            #expect(atlas.frames[idx].count == expectedCounts[idx])
            for frame in atlas.frames[idx] {
                #expect(frame.width == PetAtlas.cellWidth)
                #expect(frame.height == PetAtlas.cellHeight)
            }
        }
    }

    @Test func slicerExtractsExactRowAndColumnCoordinates() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let sheetURL = dir.appendingPathComponent("spritesheet.png")
        try writeSyntheticSheet(to: sheetURL)

        let atlas = try PetAtlas.load(from: sheetURL)
        for state in PetAnimationState.allCases {
            for col in 0..<state.frameCount {
                let frame = atlas.frame(for: state, at: col)
                #expect(frame.width == 192)
                #expect(frame.height == 208)
                let (r, g, b) = sampleCenterRGB(frame)
                #expect(r == UInt8(col * 28))
                #expect(g == UInt8(state.rawValue * 28))
                #expect(b == 180)
            }
        }
    }

    @Test func slicerRejectsMalformedDimensions() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let tooSmall = dir.appendingPathComponent("small.png")
        try writeSyntheticSheet(to: tooSmall, width: 800, height: 600)
        #expect(throws: PetFolder.ImportError.self) {
            _ = try PetAtlas.load(from: tooSmall)
        }

        // Past twice the contract's width is refused before anything is decoded.
        let huge = dir.appendingPathComponent("huge.png")
        try writeSyntheticSheet(to: huge, width: 4096, height: 4992)
        #expect(throws: PetFolder.ImportError.self) {
            _ = try PetAtlas.load(from: huge)
        }

        let badAspect = dir.appendingPathComponent("bad-aspect.png")
        try writeSyntheticSheet(to: badAspect, width: 1536, height: 1800)
        #expect(throws: PetFolder.ImportError.self) {
            _ = try PetAtlas.load(from: badAspect)
        }
    }

    // MARK: - 2. pet.json Manifest, Import & Security

    @Test func petFolderValidatesInstallsListsAndRemoves() throws {
        let sourceRoot = try makeTempDir()
        let installRoot = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: sourceRoot)
            try? FileManager.default.removeItem(at: installRoot)
        }

        let pkg = sourceRoot.appendingPathComponent("pixel-fox", isDirectory: true)
        try FileManager.default.createDirectory(at: pkg, withIntermediateDirectories: true)
        try writeSyntheticSheet(to: pkg.appendingPathComponent("spritesheet.png"))
        try """
        {
          "id": "pixel-fox",
          "displayName": "Pixel Fox",
          "description": "A swift woodland companion.",
          "spritesheetPath": "spritesheet.png"
        }
        """.write(to: pkg.appendingPathComponent("pet.json"), atomically: true, encoding: .utf8)

        try "not part of a pet".write(to: pkg.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: pkg.appendingPathComponent("extras"), withIntermediateDirectories: true)

        let installed = try PetFolder.install(pkg, root: installRoot)
        #expect(installed.id == "pixel-fox")
        // Only the manifest and the sheet come across.
        let installedNames = try FileManager.default.contentsOfDirectory(atPath: installed.url.path).sorted()
        #expect(installedNames == ["pet.json", "spritesheet.png"])
        #expect(installed.manifest.displayName == "Pixel Fox")
        #expect(FileManager.default.fileExists(atPath: installed.spritesheetURL.path))

        // Duplicate install rejected
        #expect(throws: PetFolder.ImportError.alreadyInstalled("pixel-fox")) {
            _ = try PetFolder.install(pkg, root: installRoot)
        }

        let listed = PetFolder.installed(root: installRoot)
        #expect(listed.map(\.id) == ["pixel-fox"])

        try PetFolder.remove(installed)
        #expect(PetFolder.installed(root: installRoot).isEmpty)
    }

    @Test func petFolderRefusesPathTraversalAndSymlinkEscape() throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(PetFolder.resolveSpritesheet("../outside.png", in: root) == nil)
        #expect(PetFolder.resolveSpritesheet("/etc/hosts", in: root) == nil)
        #expect(PetFolder.resolveSpritesheet("sub/../../outside.png", in: root) == nil)
        #expect(PetFolder.resolveSpritesheet("script.sh", in: root) == nil)

        let link = root.appendingPathComponent("escape.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        #expect(PetFolder.resolveSpritesheet("escape.png", in: root) == nil)
    }

    // MARK: - 3. What the pet reads from the chat

    @MainActor
    private func chat(_ configure: (ChatViewModel) -> Void) -> ChatViewModel {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pet-chat-\(UUID().uuidString)", isDirectory: true)
        let vm = ChatViewModel(chatsDirectory: dir, store: SessionStore(baseDirectory: dir))
        configure(vm)
        return vm
    }

    private func record(_ id: String, _ name: String, _ status: ToolUseStatus, input: ToolInput = ToolInput()) -> ToolUseRecord {
        var record = ToolUseRecord(from: ToolCall(id: id, name: name, input: input))
        record.status = status
        return record
    }

    @Test func phasesMapToTheRowThatSaysIt() {
        #expect(PetAnimationState.state(for: .idle, usedTools: false) == .idle)
        #expect(PetAnimationState.state(for: .thinking, usedTools: false) == .waiting)
        #expect(PetAnimationState.state(for: .working, usedTools: true) == .running)
        #expect(PetAnimationState.state(for: .needsYou, usedTools: true) == .waving)
        #expect(PetAnimationState.state(for: .done, usedTools: false) == .jumping)
        #expect(PetAnimationState.state(for: .done, usedTools: true) == .review)
        #expect(PetAnimationState.state(for: .failed, usedTools: false) == .failed)
    }

    @MainActor
    @Test func activityIsReadFromTheChatRunAfterTheLastMessage() {
        // Nothing yet.
        #expect(AgentActivity.read(from: chat { _ in }).phase == .idle)

        // The message is sent and nothing has come back: thinking.
        let sent = chat { $0.turns = [Turn(role: .user, content: "Hi")]; $0.isStreaming = true }
        #expect(AgentActivity.read(from: sent).phase == .thinking)

        // A tool is running: working, with its words from the chat's own wording.
        let tool = record("t1", "read", .executing, input: ["pages": "1-4"])
        let working = chat {
            $0.turns = [Turn(role: .user, content: "Hi"), Turn(role: .assistant, content: "", isStreaming: true, toolUses: [tool])]
            $0.isStreaming = true
        }
        let workingActivity = AgentActivity.read(from: working)
        #expect(workingActivity.phase == .working)
        #expect(workingActivity.steps.map(\.title) == ["Reading pages 1-4"])

        // A write waits for a yes.
        let pending = chat {
            $0.turns = [Turn(role: .user, content: "Hi"), Turn(role: .assistant, content: "", toolUses: [record("t2", "update_memory", .pending)])]
            $0.isStreaming = true
        }
        #expect(AgentActivity.read(from: pending).phase == .needsYou)

        // Done: the last words of this run, not of an earlier one.
        let done = chat {
            $0.turns = [
                Turn(role: .user, content: "Old"), Turn(role: .assistant, content: "Old answer."),
                Turn(role: .user, content: "New"), Turn(role: .assistant, content: "Shall I go on?")
            ]
        }
        let doneActivity = AgentActivity.read(from: done)
        #expect(doneActivity.phase == .done)
        #expect(doneActivity.reply?.content == "Shall I go on?")
        #expect(doneActivity.asksQuestion)

        // Failed.
        let failed = chat { $0.turns = [Turn(role: .user, content: "Hi")]; $0.errorMessage = "Offline" }
        let failedActivity = AgentActivity.read(from: failed)
        #expect(failedActivity.phase == .failed)
        #expect(failedActivity.error == "Offline")
    }

    @MainActor
    @Test func stepsKeepTheLatestFour() {
        let steps = (1...6).map { record("t\($0)", "search_library", .completed, input: ["query": .string("q\($0)")]) }
        let vm = chat { $0.turns = [Turn(role: .user, content: "Hi"), Turn(role: .assistant, content: "Done.", toolUses: steps)] }
        let activity = AgentActivity.read(from: vm)
        #expect(activity.steps.count == AgentActivity.maxSteps)
        #expect(activity.steps.first?.id == "t3")
        #expect(activity.steps.last?.id == "t6")
    }

    // MARK: - 4. The controller

    @MainActor
    private func makeController(enabled: Bool) throws -> (AgentPetController, cleanup: () -> Void) {
        let suiteName = "BindPetTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.set(enabled, forKey: AgentPetController.enabledKey)
        let tempDir = try makeTempDir()
        let controller = AgentPetController(defaults: defaults, petsRoot: tempDir)
        return (controller, {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: tempDir)
        })
    }

    private func presentation(
        _ phase: AgentActivity.Phase,
        session: UUID,
        reply: String? = nil,
        steps: [PetToolStepItem] = [],
        chatVisible: Bool = false,
        exchanges: Int = 1
    ) -> AgentPetController.Presentation {
        let turn = reply.map { Turn(role: .assistant, content: $0) }
        let activity = AgentActivity(
            phase: phase, sessionID: session, steps: steps, reply: turn,
            asksQuestion: phase == .done && (reply?.hasSuffix("?") ?? false),
            question: "What is entropy?",
            exchangeCount: exchanges
        )
        return .init(activity: activity, chatVisible: chatVisible)
    }

    @MainActor
    @Test func theControllerIsOffAndEmptyUntilSwitchedOn() throws {
        let (controller, cleanup) = try makeController(enabled: false)
        defer { cleanup() }
        #expect(!controller.isEnabled)
        #expect(controller.currentAtlas == nil)
        #expect(controller.panel == nil)
        #expect(controller.bubblePanel == nil)
        #expect(!controller.isBubbleVisible)
    }

    @MainActor
    @Test func aRunSeenFromItsStartPopsUpAndStepsAsideForTheChat() throws {
        let (controller, cleanup) = try makeController(enabled: true)
        defer { cleanup() }
        let session = UUID()
        let step = PetToolStepItem(id: "t1", name: "read", title: "Reading pages 1-4", status: .executing)

        // The first reading is a restored session, however it looks: no popup.
        controller.apply(presentation(.done, session: session, reply: "From last week."))
        #expect(!controller.bubbleShown)
        #expect(controller.state == .idle)

        // A run starts: the popup comes and the pet works.
        controller.apply(presentation(.thinking, session: session))
        #expect(controller.bubbleShown)
        #expect(controller.state == .waiting)
        controller.apply(presentation(.working, session: session, steps: [step]))
        #expect(controller.state == .running)

        // It finishes with tools: the pet reviews and the reply stays up.
        controller.apply(presentation(.done, session: session, reply: "Entropy is uncertainty.", steps: [step]))
        #expect(controller.state == .review)
        #expect(controller.isBubbleVisible)

        // Opening the chat panel hands the conversation over: the popup is gone and stays gone after it closes.
        controller.apply(presentation(.done, session: session, reply: "Entropy is uncertainty.", steps: [step], chatVisible: true))
        #expect(!controller.isBubbleVisible)
        controller.apply(presentation(.done, session: session, reply: "Entropy is uncertainty.", steps: [step], chatVisible: false))
        #expect(!controller.isBubbleVisible)
    }

    @MainActor
    @Test func aDifferentConversationIsNotNewsAndAFailureIsShown() throws {
        let (controller, cleanup) = try makeController(enabled: true)
        defer { cleanup() }
        let first = UUID()
        controller.apply(presentation(.idle, session: first))
        controller.apply(presentation(.thinking, session: first))
        #expect(controller.bubbleShown)

        // Switching chats mid-run: the popup goes and the new chat's finished reply doesn't celebrate.
        controller.apply(presentation(.done, session: UUID(), reply: "Another chat."))
        #expect(!controller.bubbleShown)
        #expect(controller.state == .idle)

        let session = UUID()
        controller.apply(presentation(.idle, session: session))
        controller.apply(presentation(.working, session: session))
        controller.apply(presentation(.failed, session: session))
        #expect(controller.state == .failed)
        #expect(controller.isBubbleVisible)
    }

    @MainActor
    @Test func theBubbleWidensWithTheReplyAndNeverNarrowsInARun() throws {
        let (controller, cleanup) = try makeController(enabled: true)
        defer { cleanup() }
        let session = UUID()
        controller.apply(presentation(.thinking, session: session))
        #expect(controller.bubbleWidth == PetBubbleSizing.compactWidth)

        controller.apply(presentation(.working, session: session, reply: String(repeating: "word ", count: 40)))
        #expect(controller.bubbleWidth == PetBubbleSizing.mediumWidth)
        controller.apply(presentation(.working, session: session, reply: String(repeating: "word ", count: 120)))
        #expect(controller.bubbleWidth == PetBubbleSizing.wideWidth)
        controller.apply(presentation(.working, session: session, reply: "short again"))
        #expect(controller.bubbleWidth == PetBubbleSizing.wideWidth)
    }

    @Test func sizingGrowsWithTheReplyAndCapsTheHeight() {
        #expect(PetBubbleSizing.width(forCharacters: 0) == PetBubbleSizing.compactWidth)
        #expect(PetBubbleSizing.width(forCharacters: 89) == PetBubbleSizing.compactWidth)
        #expect(PetBubbleSizing.width(forCharacters: 90) == PetBubbleSizing.mediumWidth)
        #expect(PetBubbleSizing.width(forCharacters: 419) == PetBubbleSizing.mediumWidth)
        #expect(PetBubbleSizing.width(forCharacters: 420) == PetBubbleSizing.wideWidth)
        #expect(PetBubbleSizing.maxReplyHeight(columnHeight: 200) == 160)
        #expect(PetBubbleSizing.maxReplyHeight(columnHeight: 600) == 360)
        #expect(PetBubbleSizing.maxReplyHeight(columnHeight: 2000) == 460)
    }

    @MainActor
    @Test func clickingShowsAndHidesThePopupAndSecondClickOpensTheChat() throws {
        let (controller, cleanup) = try makeController(enabled: true)
        defer { cleanup() }
        let session = UUID()
        controller.apply(presentation(.done, session: session, reply: "Summary is ready."))
        #expect(!controller.bubbleShown)

        controller.handlePetClick(clickCount: 1)
        #expect(controller.bubbleShown)
        #expect(controller.state == .waving)

        controller.handlePetClick(clickCount: 1)
        #expect(!controller.bubbleShown)

        // With no window and no layout attached, opening the chat has nothing to open, and says so by doing nothing.
        controller.handlePetClick(clickCount: 2)
        #expect(!controller.isBubbleVisible)
    }

    @MainActor
    @Test func theMenuHasTheChatControls() throws {
        let (controller, cleanup) = try makeController(enabled: true)
        defer { cleanup() }
        controller.apply(presentation(.done, session: UUID(), reply: "Hi"))
        let titles = controller.buildContextMenu().items.map(\.title)
        #expect(titles.contains("Ask…"))
        #expect(titles.contains("Open Chat"))
        #expect(titles.contains("Show Last Reply"))
        #expect(titles.contains("New Chat"))
        #expect(titles.contains("Hide Pet"))
    }

    @MainActor
    @Test func stepFramesWrapWithinTheRowAndStopWhenOff() throws {
        let (controller, cleanup) = try makeController(enabled: true)
        defer { cleanup() }
        controller.reloadActiveAtlas()
        controller.transition(to: .jumping)
        let start = controller.frameIndex
        controller.stepFrame()
        #expect(controller.frameIndex == (start + 1) % PetAnimationState.jumping.frameCount)

        controller.isEnabled = false
        #expect(controller.currentAtlas == nil)
    }

    // MARK: - 6. Questions, stepping, sound and the keyboard

    @MainActor
    @Test func theQuestionAndEarlierExchangesComeFromTheChat() {
        let vm = chat {
            $0.turns = [
                Turn(role: .user, content: "First\nwith a second line"), Turn(role: .assistant, content: "One."),
                Turn(role: .user, content: "Second"), Turn(role: .assistant, content: "", toolUses: [record("t1", "outline", .completed)]),
                Turn(role: .assistant, content: "Two."),
                Turn(role: .user, content: "Third"), Turn(role: .assistant, content: "Three.")
            ]
        }
        let activity = AgentActivity.read(from: vm)
        #expect(activity.question == "Third")
        #expect(activity.exchangeCount == 3)

        #expect(PetExchange.at(back: 0, in: vm.turns)?.reply?.content == "Three.")
        let middle = PetExchange.at(back: 1, in: vm.turns)
        #expect(middle?.question == "Second")
        #expect(middle?.reply?.content == "Two.")
        let first = PetExchange.at(back: 2, in: vm.turns)
        #expect(first?.question == "First")
        #expect(first?.reply?.content == "One.")
        #expect(PetExchange.at(back: 3, in: vm.turns) == nil)
    }

    @Test func aSwipeSidewaysIsOneStepAndAScrollIsLeftAlone() {
        var tracker = PetSwipeTracker()
        var steps: [PetSwipeTracker.Step] = []
        var consumedAll = true
        // Fingers moving right for a good while: one step back, then nothing more from the same swipe.
        for i in 0..<12 {
            let result = tracker.feed(began: i == 0, ended: i == 11, dx: 6, dy: 0.5)
            consumedAll = consumedAll && result.consumed
            if let step = result.step { steps.append(step) }
        }
        #expect(steps == [.older])
        #expect(consumedAll)

        // The next swipe, to the left, is a step forward.
        var next: PetSwipeTracker.Step?
        for i in 0..<10 {
            if let step = tracker.feed(began: i == 0, ended: i == 9, dx: -6, dy: 0).step { next = step }
        }
        #expect(next == .newer)

        // Mostly up and down is the reply scrolling: not consumed, no step.
        var scrolled = false
        for i in 0..<10 {
            let result = tracker.feed(began: i == 0, ended: i == 9, dx: 1, dy: 12)
            scrolled = scrolled || result.consumed || result.step != nil
        }
        #expect(!scrolled)
    }

    @MainActor
    @Test func steppingStaysWithinTheChatAndANewQuestionBringsYouBack() throws {
        let (controller, cleanup) = try makeController(enabled: true)
        defer { cleanup() }
        let session = UUID()
        controller.apply(presentation(.done, session: session, reply: "Latest.", exchanges: 3))
        #expect(controller.reviewOffset == 0)

        controller.stepExchange(.newer)
        #expect(controller.reviewOffset == 0)
        controller.stepExchange(.older)
        controller.stepExchange(.older)
        controller.stepExchange(.older)
        #expect(controller.reviewOffset == 2)
        #expect(controller.stepsOlder)

        // A reading that changes nothing about the count leaves the place alone.
        controller.apply(presentation(.done, session: session, reply: "Latest.", exchanges: 3))
        #expect(controller.reviewOffset == 2)

        // A new question brings the popup back to the latest.
        controller.apply(presentation(.thinking, session: session, exchanges: 4))
        #expect(controller.reviewOffset == 0)
    }

    @MainActor
    @Test func theCardKeepsItsTallestHeightWhileSteppingAndLetsGoAfter() throws {
        let (controller, cleanup) = try makeController(enabled: true)
        defer { cleanup() }
        let session = UUID()
        controller.apply(presentation(.done, session: session, reply: "Latest.", exchanges: 4))
        controller.noteBodyHeight(120)
        #expect(controller.holdHeight == nil)

        // The first step holds what was showing; a taller answer raises it; a shorter one never lowers it.
        controller.showExchange(back: 2)
        #expect(controller.reviewOffset == 2)
        #expect(controller.holdHeight == 120)
        controller.noteBodyHeight(300)
        controller.noteBodyHeight(90)
        #expect(controller.holdHeight == 300)

        // Jumping from the counter to a place that isn't there does nothing.
        controller.showExchange(back: 9)
        controller.showExchange(back: -1)
        #expect(controller.reviewOffset == 2)

        // A new question lets the card go back to its own size.
        controller.apply(presentation(.thinking, session: session, exchanges: 5))
        #expect(controller.holdHeight == nil)
        #expect(controller.reviewOffset == 0)
    }

    @MainActor
    @Test func theChimePlaysForNewsAndStaysQuietOtherwise() throws {
        let (controller, cleanup) = try makeController(enabled: true)
        defer { cleanup() }
        var played: [String] = []
        controller.playSound = { played.append($0) }
        controller.isAppActive = { true }
        let session = UUID()

        // A chat that was just opened loads its old words quietly.
        controller.apply(presentation(.idle, session: session))
        controller.apply(presentation(.done, session: session, reply: "Old."))
        #expect(played.isEmpty)

        // A run seen from its start chimes when it finishes.
        controller.apply(presentation(.thinking, session: session))
        controller.apply(presentation(.done, session: session, reply: "New."))
        #expect(played == [controller.chimeSound])

        // A tool asking for a yes chimes once, however many readings it takes.
        controller.apply(presentation(.thinking, session: session))
        controller.apply(presentation(.needsYou, session: session))
        controller.apply(presentation(.needsYou, session: session, reply: "Almost."))
        #expect(played.count == 2)

        // Off is off.
        controller.chimeEnabled = false
        controller.apply(presentation(.failed, session: session))
        #expect(played.count == 2)

        // The chat open in front of you needs no chime.
        controller.chimeEnabled = true
        controller.apply(presentation(.working, session: session, chatVisible: true))
        controller.apply(presentation(.done, session: session, reply: "Seen.", chatVisible: true))
        #expect(played.count == 2)
    }

    @MainActor
    @Test func theChimeSettingsAreRememberedAndOnByDefault() throws {
        let suiteName = "BindPetTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let first = AgentPetController(defaults: defaults, petsRoot: tempDir)
        #expect(first.chimeEnabled)
        #expect(first.chimeSound == PetChime.defaultSound)
        first.chimeEnabled = false
        first.chimeSound = "Pop"

        let second = AgentPetController(defaults: defaults, petsRoot: tempDir)
        #expect(!second.chimeEnabled)
        #expect(second.chimeSound == "Pop")
        #expect(PetChime.availableSounds().contains(PetChime.defaultSound))
    }

    @MainActor
    @Test func theFieldIsReadyForTheNextMessageOnlyIfNothingWasTypedSince() throws {
        func run(keySecondsAgo: TimeInterval) throws -> Int {
            let (controller, cleanup) = try makeController(enabled: true)
            defer { cleanup() }
            controller.isAppActive = { true }
            controller.playSound = { _ in }
            controller.secondsSinceLastKey = { keySecondsAgo }
            let session = UUID()
            controller.apply(presentation(.idle, session: session))
            controller.apply(presentation(.thinking, session: session))
            controller.markReplySent(at: Date().addingTimeInterval(-5))
            let before = controller.focusReplyRequest
            controller.apply(presentation(.done, session: session, reply: "Here."))
            return controller.focusReplyRequest - before
        }
        // The last key was the one that sent it, five seconds ago: the person is waiting, so the field is ready.
        #expect(try run(keySecondsAgo: 5.02) == 1)
        // A key since then: they went back to their note, so the popup stays out of the way.
        #expect(try run(keySecondsAgo: 1) == 0)
    }

    @Test func playAreaPositionsStayByTheNearerSide() {
        let area = NSRect(x: 100, y: 50, width: 1000, height: 700)
        let size = NSSize(width: 96, height: 104)

        let left = AgentPetController.Anchor.nearest(origin: NSPoint(x: 116, y: 66), size: size, in: area)
        #expect(left == .init(x: 16, y: 16, fromRight: false))
        let right = AgentPetController.Anchor.nearest(origin: NSPoint(x: 980, y: 300), size: size, in: area)
        #expect(right.fromRight)
        #expect(right.origin(size: size, in: area) == NSPoint(x: 980, y: 300))

        // The window gets narrower: each stays by its own edge.
        let narrower = NSRect(x: 100, y: 50, width: 600, height: 700)
        #expect(left.origin(size: size, in: narrower).x == 116)
        #expect(right.origin(size: size, in: narrower).x == narrower.maxX - size.width - right.x)
    }

    @Test func aSinglePageIsSingular() {
        #expect(ToolActivity.pagesPhrase("465") == "page 465")
        #expect(ToolActivity.pagesPhrase("113-119") == "pages 113-119")
        #expect(ToolActivity.pagesPhrase("3, 7") == "pages 3, 7")
    }

    // MARK: - 5. Panels and placement

    @MainActor
    @Test func panelsFollowTheMarkPillsLeadAndNeverTakeTheKeyUninvited() {
        let pet = AgentPetPanel(contentRect: NSRect(x: 0, y: 0, width: 96, height: 104))
        #expect(!pet.canBecomeKey)
        #expect(!pet.canBecomeMain)
        #expect(!pet.hasShadow)
        #expect(!pet.isOpaque)
        #expect(pet.hidesOnDeactivate)
        #expect(pet.level == .normal)

        let popup = AgentPetBubblePanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100))
        #expect(popup.canBecomeKey)
        #expect(popup.becomesKeyOnlyIfNeeded)
        #expect(!popup.canBecomeMain)
        #expect(popup.level == .normal)
        #expect(popup.hidesOnDeactivate)
    }

    @Test func petAndBubblesNeverClipOutsideTheColumn() {
        let column = NSRect(x: 100, y: 100, width: 900, height: 640)
        let petSize = NSSize(width: 96, height: 104)
        let bubbleSize = NSSize(width: 316, height: 180)

        let candidateOrigins: [NSPoint] = [
            NSPoint(x: -500, y: -500), NSPoint(x: 2000, y: -200), NSPoint(x: 2000, y: 2000),
            NSPoint(x: -300, y: 2000), NSPoint(x: 500, y: 380)
        ]
        for proposed in candidateOrigins {
            let layout = PetBubbleLayout.resolve(parentFrame: column, proposedPetOrigin: proposed, petSize: petSize, bubbleSize: bubbleSize)
            #expect(column.contains(layout.petFrame))
            #expect(column.contains(layout.bubbleFrame))
            #expect(layout.tailCenterX >= 16)
            #expect(layout.tailCenterX <= layout.bubbleFrame.width - 16)
        }

        // Near the top the popup flips below the pet.
        let top = PetBubbleLayout.resolve(parentFrame: column, proposedPetOrigin: NSPoint(x: 800, y: 680), petSize: petSize, bubbleSize: bubbleSize)
        #expect(top.placement == .belowPet)
        #expect(column.contains(top.bubbleFrame))

        // A column narrower than the popup shrinks the popup to fit.
        let narrow = NSRect(x: 0, y: 0, width: 300, height: 500)
        let squeezed = PetBubbleLayout.resolve(parentFrame: narrow, proposedPetOrigin: NSPoint(x: 150, y: 20), petSize: petSize, bubbleSize: NSSize(width: 412, height: 200))
        #expect(narrow.contains(squeezed.bubbleFrame))
    }
}
