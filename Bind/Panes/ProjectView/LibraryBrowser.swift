//
//  LibraryBrowser.swift
//  Bind
//
//  What the Library page is looking at, where the keyboard is on it, and the walk through linked files. Looking never
//  opens a file: no session, no recent, no index job.
//

import Foundation
import Observation
import os
import UniformTypeIdentifiers

/// One stop on a walk. Keeps what was on screen, so going back costs no query.
struct TrailEntry {
    let item: BindStorageItem
    var neighbourhood: Neighbourhood?
    var focus: LibraryBrowser.Focus
}

@MainActor
@Observable
final class LibraryBrowser {
    enum Focus: Equatable {
        case tree, centre, card(Neighbour.ID)
    }

    enum Step {
        case up, down, left, right
    }

    static let trailLimit = 50

    private(set) var looked: BindStorageItem?
    private(set) var focus = Focus.tree {
        didSet { if (focus != .tree) != isInPage { isInPage = focus != .tree } }
    }
    /// Stored apart from `focus`, so only what shows a card's focus re-evaluates on an arrow.
    private(set) var isInPage = false
    private(set) var isGraphShown = false
    private(set) var neighbourhood: Neighbourhood?
    /// The centre that `neighbourhood` is the answer for. It trails `centre` for the few ms of a query.
    private(set) var answeredCentre: UUID?
    private(set) var trail: [TrailEntry] = [] {
        didSet { if trail.isEmpty == hasTrail { hasTrail = !trail.isEmpty } }
    }
    /// Stored apart from `trail`, so the folder page behind only re-evaluates when a walk starts or ends.
    private(set) var hasTrail = false
    private(set) var trailIndex = 0
    /// Goes up each time the page should take the keyboard, including when `focus` is already there.
    private(set) var keyboardRequests = 0
    /// The file in the system's Quick Look panel.
    var quickLookURL: URL?

    @ObservationIgnored var resolveItem: @MainActor (UUID) async -> BindStorageItem? = { await BindStorageProvider.shared.item(forSourceID: $0) }
    @ObservationIgnored var isPresent: @MainActor (UUID) -> Bool = { SourceNameIndex.shared.source(id: $0) != nil }

    @ObservationIgnored private var folderID: String?
    @ObservationIgnored private var isInTrash = false
    /// The card the keyboard last left for the centre, so coming back doesn't lose your place in a long column.
    @ObservationIgnored private var resumeCard: Neighbour.ID?
    @ObservationIgnored private var recentres = 0
    @ObservationIgnored private var connecting: OSSignpostIntervalState?
    @ObservationIgnored private var recentring: OSSignpostIntervalState?

    /// The file the page is about: the highlighted row, or wherever a walk has reached.
    var centre: BindStorageItem? { trail.isEmpty ? looked : trail[trailIndex].item }

    /// The centre whose connections are being followed.
    var centreID: UUID? { isInPage ? centre?.resolvedSourceID : nil }

    /// The file the keyboard is on, if it's on one. A ghost isn't.
    var focusedSourceID: UUID? {
        switch focus {
        case .tree: nil
        case .centre: centreID
        case .card(let id): id.sourceID
        }
    }

    /// Looks at a file. `folder` is where the page goes with it, so arriving there doesn't end the look.
    func look(at item: BindStorageItem, in folder: ActiveStorageLocation?) {
        folderID = folder?.id
        isInTrash = folder?.isTrash ?? false
        if item.id != looked?.id { leavePage() }
        if item != looked { looked = item }
    }

    func clear() {
        folderID = nil
        isInTrash = false
        leavePage()
        if looked != nil { looked = nil }
    }

    // MARK: - The keyboard on the page

    /// Moves the keyboard onto the looked-at file. False if there's nothing to connect: nothing is looked at, it's in
    /// Trash, or the file has no source yet. The graph waits for ↓.
    @discardableResult
    func enterPage() -> Bool {
        guard looked?.resolvedSourceID != nil, !isInTrash else { return false }
        if !isInPage {
            connecting = BindSignposts.library.beginInterval("browse.connect")
            focus = .centre
        }
        keyboardRequests += 1
        return true
    }

    func leavePage() {
        endPendingIntervals()
        recentres += 1          // a re-centre still resolving must not land after this
        quickLookURL = nil
        resumeCard = nil
        if !trail.isEmpty { trail = []; trailIndex = 0 }
        if isGraphShown { isGraphShown = false }
        if neighbourhood != nil { neighbourhood = nil }
        if answeredCentre != nil { answeredCentre = nil }
        if focus != .tree { focus = .tree }
    }

    func focusCard(_ id: Neighbour.ID) {
        guard isInPage || enterPage() else { return }
        focus = .card(id)
        keyboardRequests += 1
    }

    func focusCentre() {
        guard isInPage || enterPage() else { return }
        focus = .centre
        keyboardRequests += 1
    }

    /// Up and down run along a column. Left and right go one column at a time, with the centre between the two.
    /// `isRepeat` is a held key: a held ↑ stops at the centre instead of unwinding the walk.
    func move(_ step: Step, isRepeat: Bool = false) {
        switch (focus, step) {
        case (.centre, .down):
            if isGraphShown { enterColumn(forwardSide) } else { revealGraph() }
        case (.centre, .up):
            guard !isRepeat else { return }
            if !goBack() { hideGraph() }
        case (.centre, .left):
            if isGraphShown { enterColumn(.linkedFrom) } else { leavePage() }
        case (.centre, .right):
            if isGraphShown { enterColumn(.linksTo) }
        case (.card(let id), _):
            guard let area = neighbourhood, let place = area.place(of: id) else { return }
            let cards = area.neighbours(on: place.side)
            switch step {
            case .up:
                if place.index > 0 { focus = .card(cards[place.index - 1].id) } else { returnToCentre(from: id) }
            case .down:
                if place.index + 1 < cards.count { focus = .card(cards[place.index + 1].id) }
            case .left:
                if place.side == .linksTo { returnToCentre(from: id) }
            case .right:
                if place.side == .linkedFrom { returnToCentre(from: id) }
            }
        default:
            break
        }
    }

    /// Nothing to reveal for a file with no links, or before the first answer.
    func revealGraph() {
        guard isInPage, neighbourhood?.isEmpty == false else { return }
        isGraphShown = true
        enterColumn(forwardSide)
    }

    func hideGraph() {
        guard isGraphShown else { return }
        isGraphShown = false
        resumeCard = nil
        focus = .centre
    }

    func toggleGraph() {
        if isGraphShown { hideGraph() } else { enterPage(); revealGraph() }
    }

    /// The column last left, or else the way forward: what this file links to, then what links to it.
    private var forwardSide: Neighbourhood.Side {
        if let resumeCard, let place = neighbourhood?.place(of: resumeCard) { return place.side }
        return neighbourhood?.linksTo.isEmpty == false ? .linksTo : .linkedFrom
    }

    private func enterColumn(_ side: Neighbourhood.Side) {
        let cards = neighbourhood?.neighbours(on: side) ?? []
        guard let card = cards.first(where: { $0.target == resumeCard }) ?? cards.first else { return }
        focus = .card(card.id)
    }

    private func returnToCentre(from card: Neighbour.ID) {
        resumeCard = card
        focus = .centre
    }

    // MARK: - The walk

    /// `id` becomes the centre and the keyboard goes to it. The latest wins, and the old columns stay until the new answer.
    func recentre(on id: UUID) async {
        guard isInPage, id != centreID, let current = centre else { return }
        recentres += 1
        let mine = recentres
        if recentring == nil { recentring = BindSignposts.library.beginInterval("browse.recentre") }
        guard let item = await resolveItem(id), mine == recentres else { return }
        if trail.isEmpty {
            trail = [TrailEntry(item: current, neighbourhood: neighbourhood, focus: focus)]
        } else {
            saveCurrentStop()
            trail.removeSubrange((trailIndex + 1)...)
        }
        trail.append(TrailEntry(item: item, focus: .centre))
        resumeCard = nil
        if trail.count > Self.trailLimit { trail.removeFirst(trail.count - Self.trailLimit) }
        trailIndex = trail.count - 1
        focus = .centre
    }

    /// One stop back, skipping files that have gone. False if there's nowhere to go.
    @discardableResult
    func goBack() -> Bool {
        guard let target = trail[..<min(trailIndex, trail.count)].indices.last(where: { present(trail[$0]) }) else { return false }
        go(to: target)
        return true
    }

    @discardableResult
    func goForward() -> Bool {
        guard !trail.isEmpty, let target = trail[(trailIndex + 1)...].indices.first(where: { present(trail[$0]) }) else { return false }
        go(to: target)
        return true
    }

    func jump(to index: Int) {
        guard trail.indices.contains(index), index != trailIndex, present(trail[index]) else { return }
        go(to: index)
    }

    private func present(_ entry: TrailEntry) -> Bool { entry.item.resolvedSourceID.map(isPresent) ?? false }

    private func saveCurrentStop() {
        trail[trailIndex].neighbourhood = neighbourhood
        trail[trailIndex].focus = focus
    }

    /// Puts back what was on screen. The follow task then refreshes it.
    private func go(to index: Int) {
        recentres += 1
        saveCurrentStop()
        trailIndex = index
        neighbourhood = trail[index].neighbourhood
        answeredCentre = trail[index].item.resolvedSourceID
        focus = trail[index].focus
        resumeCard = nil
        isGraphShown = true
    }

    // MARK: - Quick Look panel

    /// Space: the file under the keyboard goes in the panel, or the panel closes.
    func toggleQuickLook() async {
        if closeQuickLook() { return }
        let item: BindStorageItem?
        if case .card = focus {
            guard let id = focusedSourceID else { return }
            item = await resolveItem(id)
        } else {
            item = centre
        }
        guard let item, Self.hasLivePreview(item) else { return }
        quickLookURL = item.fileURL
    }

    @discardableResult
    func closeQuickLook() -> Bool {
        guard quickLookURL != nil else { return false }
        quickLookURL = nil
        return true
    }

    // MARK: - The answer

    /// An answer for `id`. One for a centre that's no longer current is dropped.
    func show(_ answer: Neighbourhood, for id: UUID) {
        guard id == centreID else { return }
        endPendingIntervals()
        if answeredCentre != id { answeredCentre = id }
        guard answer != neighbourhood else { return }
        let previous = neighbourhood
        neighbourhood = answer
        keepFocus(on: answer, after: previous)
    }

    /// The focused card went away in a live update: the one nearest its place, never nothing.
    private func keepFocus(on answer: Neighbourhood, after previous: Neighbourhood?) {
        guard case .card(let id) = focus, answer.place(of: id) == nil else { return }
        let was = previous?.place(of: id)
        let cards = answer.neighbours(on: was?.side ?? .linksTo)
        focus = cards.isEmpty ? .centre : .card(cards[min(was?.index ?? 0, cards.count - 1)].id)
    }

    private func endPendingIntervals() {
        if let connecting { BindSignposts.library.endInterval("browse.connect", connecting) }
        if let recentring { BindSignposts.library.endInterval("browse.recentre", recentring) }
        connecting = nil
        recentring = nil
    }

    /// The page went somewhere other than the looked-at file's folder.
    func locationChanged(to location: ActiveStorageLocation) {
        if location.id != folderID { clear() }
    }

    /// The same file again after a library change: a new name or modified date.
    func update(_ item: BindStorageItem) {
        if item.id == looked?.id, item != looked { looked = item }
        for index in trail.indices where trail[index].item.id == item.id && trail[index].item != item {
            trail[index] = TrailEntry(item: item, neighbourhood: trail[index].neighbourhood, focus: trail[index].focus)
        }
    }

    /// Whether Quick Look may show this file. A page's script mustn't run because a row was highlighted, and an
    /// Excalidraw preview depends on what's installed, so those keep Bind's own cover.
    nonisolated static func hasLivePreview(_ item: BindStorageItem) -> Bool {
        guard let url = item.fileURL else { return false }
        switch item.kind {
        case .pdf, .markdown, .plainText, .code, .image:
            return true
        case .other:
            guard let type = UTType(filenameExtension: url.pathExtension) else { return true }
            return ![UTType.html, .svg, .webArchive].contains { type.conforms(to: $0) }
        default:
            return false
        }
    }
}
