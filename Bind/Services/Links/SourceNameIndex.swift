import Foundation
import os

/// How a link target is matched: case, diacritics and Unicode form don't matter.
nonisolated enum LinkKey {
    static func make(_ s: String) -> String {
        s.precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespaces)
    }
}

nonisolated struct NamedSource: Sendable, Hashable {
    let id: UUID
    let name: String
    let ext: String?
    let kind: DocumentKind
    /// The folder the file sits in (managed folder id, or linked folder id + sub-path). Same folder wins a tie.
    let folderKey: String
    /// The library root it belongs to (a linked folder id, or "managed"). Same root wins the next tie.
    let rootKey: String
    var lastOpenedAt: Date?
    /// The folders above it, for showing and for `Folder/Name` links: from the library root, or inside the linked folder.
    var path = ""
    var isLocked = false
    /// Where the file is on disk. Filled for images only, by the index's refresh, off main. Not part of what
    /// makes a snapshot new: a moved image changes its folder, which is.
    var fileURL: URL?

    /// "Paper.pdf" for a source with an extension, "Note" for one without.
    var fileName: String { ext.flatMap { $0.isEmpty ? nil : "\(name).\($0)" } ?? name }
}

/// Keys laid end to end, so finding a substring is one `memmem` over the library, not a string compare per name.
/// Bytes are safe to compare: keys and needle are folded the same way, and a valid UTF-8 needle only matches on character boundaries.
nonisolated private struct KeyBlob {
    private var bytes: [UInt8] = []
    private var starts: [Int] = []

    init() {}

    init(_ keys: some Sequence<String>) {
        for key in keys {
            starts.append(bytes.count)
            bytes.append(contentsOf: key.utf8)
            bytes.append(0x0A)
        }
    }

    /// Calls `body` with the index of each key containing `needle`, in order, until it returns false.
    func forEachMatch(of needle: String, _ body: (Int) -> Bool) {
        let pattern = Array(needle.utf8)
        guard !pattern.isEmpty else { return }
        bytes.withUnsafeBytes { hay in
            guard let base = hay.baseAddress else { return }
            var at = 0
            while at < hay.count, let found = memmem(base + at, hay.count - at, pattern, pattern.count) {
                let offset = base.distance(to: UnsafeRawPointer(found))
                var low = 0, high = starts.count                    // first key starting after the hit
                while low < high {
                    let middle = (low + high) / 2
                    if starts[middle] <= offset { low = middle + 1 } else { high = middle }
                }
                guard body(low - 1) else { return }
                at = low < starts.count ? starts[low] : hay.count
            }
        }
    }
}

nonisolated enum LinkResolution: Sendable {
    case found(NamedSource)
    case ambiguous([NamedSource])
    case missing
}

/// Every present source by name, so the editor can answer "does `[[Name]]` exist?" synchronously on main
/// without touching the database. An immutable snapshot is built off main and swapped under a lock.
/// `generation` changes only when a name, extension or folder changed. Open notes then check `liveLinks`, and
/// restyle only if an answer of theirs moved. A new recency swaps the snapshot without a new generation.
nonisolated final class SourceNameIndex: Sendable {
    static let shared = SourceNameIndex()

    private struct Snapshot {
        var byKey: [String: [NamedSource]] = [:]           // "paper" and "paper.pdf" both point at Paper.pdf
        var byID: [UUID: NamedSource] = [:]
        var names: [(key: String, source: NamedSource)] = []   // sorted by name key, for prefix search
        var paths: [(key: String, source: NamedSource)] = []   // "folder/paper.pdf", for typing a folder
        var nameKeys = KeyBlob()                            // `names` and `paths`, in order, for "contains"
        var pathKeys = KeyBlob()
        var recent: [NamedSource] = []                      // for an empty `[[`
        var opened: [UUID: Date] = [:]                      // opens since the last full build; `byKey` still holds the older dates
        var signature = 0
        var recency = 0
        var generation = 0
        var listeners: [UUID: AsyncStream<Int>.Continuation] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: Snapshot())
    private static let recentLimit = 50

    var generation: Int { state.withLock { $0.generation } }
    func source(id: UUID) -> NamedSource? { state.withLock { $0.byID[id] } }

    /// Emits the new generation after each change. Ends when the consumer stops iterating.
    func changes() -> AsyncStream<Int> {
        let token = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            state.withLock { $0.listeners[token] = continuation }
            continuation.onTermination = { [state] _ in state.withLock { _ = $0.listeners.removeValue(forKey: token) } }
        }
    }

    /// Swaps in a new snapshot unless nothing that matters changed. Call off main.
    func replace(with sources: [NamedSource]) {
        var nameSum = 0, recencySum = 0
        for s in sources {
            var h = Hasher()
            h.combine(s.id); h.combine(s.name); h.combine(s.ext); h.combine(s.folderKey); h.combine(s.path)
            nameSum = nameSum &+ h.finalize()
            var r = Hasher()
            r.combine(s.id); r.combine(s.lastOpenedAt); r.combine(s.isLocked)
            recencySum = recencySum &+ r.finalize()
        }
        let signature = nameSum, recency = recencySum
        let (sameNames, sameRecency) = state.withLock {
            ($0.signature == signature && $0.byID.count == sources.count, $0.recency == recency)
        }
        guard !sameNames || !sameRecency else { return }

        var built = Snapshot()
        built.byID.reserveCapacity(sources.count)
        built.names.reserveCapacity(sources.count)
        for s in sources {
            built.byID[s.id] = s
            let nameKey = LinkKey.make(s.name)
            built.byKey[nameKey, default: []].append(s)
            built.names.append((nameKey, s))
            if let ext = s.ext, !ext.isEmpty { built.byKey[LinkKey.make("\(s.name).\(ext)"), default: []].append(s) }
            if !s.path.isEmpty { built.paths.append((LinkKey.make("\(s.path)/\(s.fileName)"), s)) }
        }
        built.names.sort { $0.key < $1.key }
        built.nameKeys = KeyBlob(built.names.lazy.map(\.key))
        built.pathKeys = KeyBlob(built.paths.lazy.map(\.key))
        built.recent = Array(sources.filter { $0.lastOpenedAt != nil }.sorted { $0.lastOpenedAt! > $1.lastOpenedAt! }.prefix(Self.recentLimit))
        built.signature = signature
        built.recency = recency
        let next = built

        let (generation, listeners) = state.withLock { current -> (Int, [AsyncStream<Int>.Continuation]) in
            var swapped = next
            swapped.generation = current.generation + (sameNames ? 0 : 1)
            swapped.listeners = current.listeners
            current = swapped
            return (swapped.generation, Array(swapped.listeners.values))
        }
        guard !sameNames else { return }
        for listener in listeners { listener.yield(generation) }
    }

    /// Opening a file moves it up the recents and may break a name tie. Costs `opened.count` steps, not a rebuild.
    func noteRecency(_ opened: [(id: UUID, at: Date)]) {
        state.withLock { snap in
            var recent: [NamedSource] = []
            recent.reserveCapacity(opened.count)
            for (id, at) in opened {
                snap.opened[id] = at
                guard var source = snap.byID[id] else { continue }
                source.lastOpenedAt = at
                snap.byID[id] = source
                recent.append(source)
            }
            snap.recent = recent
        }
    }

    /// Whether a link to `target` leads anywhere: all a note's styling needs from the index.
    func exists(_ target: String, from: UUID?) -> Bool {
        if LinkParser.isWeb(target) { return true }
        if case .missing = resolve(target, from: from) { return false }
        return true
    }

    /// The links and embeds in `text` that lead somewhere. A note needs a restyle only when this changes, so an
    /// embed counts: a pasted image shows once its file lands. Call off main.
    func liveLinks(in text: String, from: UUID?) -> Set<String> {
        Set(LinkParser.links(in: text).lazy
            .filter { self.exists($0.target, from: from) }
            .map { LinkKey.make($0.target) })
    }

    /// `from` is the linking note, used to break ties between same-named sources. A target with `/` matches on
    /// its last part, then on the folders before it, from the end.
    func resolve(_ target: String, from: UUID?) -> LinkResolution {
        let whole = LinkKey.make(target)
        let slash = whole.lastIndex(of: "/")
        let key = slash.map { String(whole[whole.index(after: $0)...]) } ?? whole
        let (named, origin, opened) = state.withLock { snap in (snap.byKey[key] ?? [], from.flatMap { snap.byID[$0] }, snap.opened) }
        let folders = slash.map { String(whole[..<$0]) }
        let matches = folders.map { folders in named.filter { Self.path($0.path, endsWith: folders) } } ?? named
        guard !matches.isEmpty else { return .missing }
        var pool = matches
        if pool.count > 1, let origin {
            let sameFolder = pool.filter { $0.folderKey == origin.folderKey }
            if !sameFolder.isEmpty { pool = sameFolder }
            else {
                let sameRoot = pool.filter { $0.rootKey == origin.rootKey }
                if !sameRoot.isEmpty { pool = sameRoot }
            }
        }
        if pool.count > 1 {
            // Most recently opened wins, but only if it is strictly ahead of the rest.
            func when(_ source: NamedSource) -> Date { opened[source.id] ?? source.lastOpenedAt ?? .distantPast }
            let ranked = pool.sorted { when($0) > when($1) }
            if let top = ranked.first, when(top) > when(ranked[1]) { return .found(top) }
            return .ambiguous(ranked)
        }
        return .found(pool[0])
    }

    private static func path(_ path: String, endsWith folders: String) -> Bool {
        let key = LinkKey.make(path)
        return key == folders || key.hasSuffix("/\(folders)")
    }

    /// How to write a link to `source`: the bare name, which survives a move, or when another source shares it,
    /// the fewest folders that tell them apart. Bare again if no folder can.
    func linkTarget(for source: NamedSource) -> String {
        let name = QuickNote.linkTarget(for: source)
        let rivals = state.withLock { $0.byKey[LinkKey.make(name)] ?? [] }.filter { $0.id != source.id }
        guard !rivals.isEmpty else { return name }
        let folders = source.path.split(separator: "/")
        for count in folders.indices {
            let tail = folders.suffix(count + 1).joined(separator: "/")
            let key = LinkKey.make(tail)
            if !rivals.contains(where: { Self.path($0.path, endsWith: key) }) { return "\(tail)/\(name)" }
        }
        return name
    }

    /// What a link typed as `typed` should now say after `sourceID` was renamed, or nil to leave it. A link that
    /// still resolves belongs to another file holding the old name, and a folder that never fit was never this file's.
    /// `natural` keeps the link's form, unless that form would now match more than one file.
    func repairTarget(typed: String, natural: String, sourceID: UUID, from: UUID?) -> String? {
        guard case .missing = resolve(typed, from: from), let source = source(id: sourceID) else { return nil }
        let whole = LinkKey.make(typed)
        if let slash = whole.lastIndex(of: "/"), !Self.path(source.path, endsWith: String(whole[..<slash])) { return nil }
        if case .found(let found) = resolve(natural, from: from), found.id == sourceID { return natural }
        return linkTarget(for: source)
    }

    /// Names starting with `prefix` first, then names containing it, then folder paths containing it. An empty
    /// prefix gives recently opened sources, then the rest of the folder `from` sits in.
    /// `kind` limits the list to one kind of source: `![[` offers images only.
    func complete(_ prefix: String, limit: Int, from: UUID? = nil, kind: DocumentKind? = nil) -> [NamedSource] {
        let key = LinkKey.make(prefix)
        @Sendable func wanted(_ s: NamedSource) -> Bool { kind == nil || s.kind == kind }
        return state.withLock { snap in
            if key.isEmpty {
                var list = snap.recent.filter { $0.id != from && wanted($0) }.prefix(limit).map { $0 }
                guard list.count < limit, let folder = from.flatMap({ snap.byID[$0] })?.folderKey else { return list }
                var seen = Set(list.map(\.id))
                if let from { seen.insert(from) }
                for entry in snap.names where entry.source.folderKey == folder && wanted(entry.source) && seen.insert(entry.source.id).inserted {
                    list.append(entry.source)
                    if list.count == limit { break }
                }
                return list
            }
            var found: [NamedSource] = []
            var seen = Set<UUID>()
            var lo = 0, hi = snap.names.count                       // first name >= key
            while lo < hi { let mid = (lo + hi) / 2; if snap.names[mid].key < key { lo = mid + 1 } else { hi = mid } }
            var i = lo
            while i < snap.names.count, found.count < limit, snap.names[i].key.hasPrefix(key) {
                if wanted(snap.names[i].source), seen.insert(snap.names[i].source.id).inserted { found.append(snap.names[i].source) }
                i += 1
            }
            func take(_ source: NamedSource) -> Bool {
                if wanted(source), seen.insert(source.id).inserted { found.append(source) }
                return found.count < limit
            }
            if found.count < limit { snap.nameKeys.forEachMatch(of: key) { take(snap.names[$0].source) } }
            if found.count < limit { snap.pathKeys.forEachMatch(of: key) { take(snap.paths[$0].source) } }
            return found
        }
    }

    /// Reads the library now and again whenever it changes (debounced). Run once, off main. `imageURLs` gives each
    /// image's file, which only the storage provider can work out.
    func run(store: BindMetadataStore, imageURLs: @escaping @Sendable () async -> [UUID: URL]) async {
        await refresh(store, imageURLs)
        let recency = Task { [self] in
            for await _ in store.openedChanges() {
                if let opened = try? await store.fetchRecentlyOpened(limit: Self.recentLimit) { noteRecency(opened) }
            }
        }
        defer { recency.cancel() }
        var pending: Task<Void, Never>?
        for await _ in store.linkIndexChanges() {
            pending?.cancel()
            pending = Task { [self] in
                try? await Task.sleep(for: .milliseconds(300))
                if !Task.isCancelled { await refresh(store, imageURLs) }
            }
        }
    }

    private func refresh(_ store: BindMetadataStore, _ imageURLs: @Sendable () async -> [UUID: URL]) async {
        guard var sources = try? await store.fetchNamedSources() else { return }
        if sources.contains(where: { $0.kind == .image }) {
            let urls = await imageURLs()
            for i in sources.indices where sources[i].kind == .image { sources[i].fileURL = urls[sources[i].id] }
        }
        replace(with: sources)
    }
}
