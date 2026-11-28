import Foundation
import Observation

/// One quiet progress line for background work (importing, indexing). Callers report absolute progress per
/// channel; importing takes precedence over indexing while it runs. The line appears only after the work has
/// lasted about a second and lingers briefly after it ends, so short bursts never flash.
@MainActor @Observable
final class ActivityTracker {
    static let shared = ActivityTracker()

    enum Channel: Hashable { case importing, indexing }

    struct Line: Equatable {
        var label: String
        var done: Int
        var total: Int          // 0 = indeterminate
        var text: String { total > 0 ? "\(label) \(done) / \(total)" : label }
        var fraction: Double? { total > 0 ? min(1, Double(done) / Double(total)) : nil }
    }

    /// What the sidebar shows (kept through the fade-out after the last channel finishes).
    private(set) var display: Line?
    private(set) var isShown = false

    private var lines: [Channel: Line] = [:]
    private var showTask: Task<Void, Never>?
    private var hideTask: Task<Void, Never>?
    private let showDelay: Duration
    private let hideDelay: Duration

    init(showDelay: Duration = .seconds(1), hideDelay: Duration = .milliseconds(600)) {
        self.showDelay = showDelay
        self.hideDelay = hideDelay
    }

    func update(_ channel: Channel, label: String, done: Int = 0, total: Int = 0) {
        lines[channel] = Line(label: label, done: done, total: total)
        display = lines[.importing] ?? lines[.indexing]
        hideTask?.cancel(); hideTask = nil
        guard !isShown, showTask == nil else { return }
        showTask = Task { [showDelay] in
            try? await Task.sleep(for: showDelay)
            guard !Task.isCancelled else { return }
            showTask = nil
            if !lines.isEmpty { isShown = true }
        }
    }

    func finish(_ channel: Channel) {
        lines[channel] = nil
        if let remaining = lines[.importing] ?? lines[.indexing] { display = remaining; return }
        showTask?.cancel(); showTask = nil
        guard isShown else { display = nil; return }
        hideTask = Task { [hideDelay] in
            try? await Task.sleep(for: hideDelay)
            guard !Task.isCancelled else { return }
            isShown = false
            display = nil
        }
    }
}
