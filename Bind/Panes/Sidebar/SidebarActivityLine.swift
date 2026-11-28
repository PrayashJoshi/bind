import SwiftUI

/// A 2 pt bar and one secondary line at the bottom of the sidebar; see `ActivityTracker`.
struct SidebarActivityLine: View {
    let tracker: ActivityTracker
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if tracker.isShown, let line = tracker.display {
                VStack(alignment: .leading, spacing: 4) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.quaternary)
                            Capsule().fill(.secondary).frame(width: geo.size.width * (line.fraction ?? 0))
                        }
                    }
                    .frame(height: 2)
                    Text(line.text)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .transition(.opacity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(line.total > 0 ? "\(line.label) \(line.done) of \(line.total)" : line.label)
            }
        }
        .animation(reduceMotion ? nil : BindStyle.Motion.fade, value: tracker.isShown)
    }
}
