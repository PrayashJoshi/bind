import SwiftUI

/// Offers to update the links a rename left behind. Asks each time, and is never shown when nothing links.
struct LinkRepairSheet: View {
    let plan: RepairPlan

    @State private var chosen: Set<UUID>
    @State private var isUpdating = false
    @State private var skips: [RepairSkip]?

    init(plan: RepairPlan) {
        self.plan = plan
        _chosen = State(initialValue: Set(plan.notes.filter { !$0.isLocked }.map(\.id)))
    }

    private var repair: LinkRepair { .shared }
    private var linkCount: Int { plan.notes.reduce(0) { $0 + $1.links } }

    private var title: String {
        guard plan.renames.count == 1, let rename = plan.renames.first else { return "\(plan.renames.count) files renamed" }
        return "“\(rename.oldName)” is now “\(rename.newName)”"
    }

    private func count(_ n: Int, _ noun: String) -> String { "\(n) \(noun)\(n == 1 ? "" : "s")" }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            if let skips {
                Text("Updated what it could. Left as they were:").foregroundStyle(.secondary)
                ForEach(skips) { Text("\($0.name): \($0.reason)") }
                HStack {
                    Spacer()
                    Button("Done") { repair.close() }.keyboardShortcut(.defaultAction)
                }
            } else {
                Text("\(count(linkCount, "link")) in \(count(plan.notes.count, "note")) still use the old name.")
                    .foregroundStyle(.secondary)
                List(plan.notes) { note in
                    Toggle(isOn: Binding(get: { chosen.contains(note.id) && !note.isLocked },
                                         set: { if $0 { chosen.insert(note.id) } else { chosen.remove(note.id) } })) {
                        HStack {
                            Text(note.name).lineLimit(1)
                            Spacer()
                            Text(note.isLocked ? "locked" : count(note.links, "link")).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(note.isLocked)
                }
                .frame(minHeight: 80, maxHeight: 240)
                if plan.keptLinks > 0 {
                    Text("\(count(plan.keptLinks, "link")) still reach another file with the old name, and stay.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button("Not now") { Task { await repair.notNow(plan) } }.keyboardShortcut(.cancelAction)
                    Spacer()
                    Button("Leave links") { Task { await repair.leave(plan) } }
                    Button("Update \(count(chosen.count, "note"))") { update() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(chosen.isEmpty)
                }
                .disabled(isUpdating)
            }
        }
        .padding(20)
        .frame(width: 420)
        .interactiveDismissDisabled()
    }

    private func update() {
        isUpdating = true
        Task {
            let skipped = await repair.update(plan, notes: chosen)
            isUpdating = false
            if skipped.isEmpty { repair.close() } else { skips = skipped }
        }
    }
}
