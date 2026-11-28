import SwiftUI

/// The skills the agent can load.
///
/// MVP: only skills you import. A trusted marketplace gets its own section here later.
struct SkillsSettingsView: View {
    let layout: LayoutState
    @State private var skills: [SkillFolder.Installed] = []
    @State private var failure: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Skills")
                            .font(.system(size: 15, weight: .semibold))
                        Text("Instructions the agent loads when a task calls for them. Bind can't run a skill's scripts yet.")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Import Skill…") {
                        if layout.importSkill() { reload() }
                    }
                    .controlSize(.small)
                }

                Rectangle()
                    .fill(BindStyle.Color.hairline)
                    .frame(height: BindStyle.Size.hairline)

                Text("Imported")
                    .font(.system(size: 13, weight: .medium))

                if skills.isEmpty {
                    Text("No skills yet. Import a folder that contains a SKILL.md.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(skills) { skill in row(skill) }
                }

                if let failure {
                    Text(failure)
                        .font(.system(size: 12))
                        .foregroundStyle(.red)
                }
            }
            .padding(24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { reload() }
    }

    private func row(_ skill: SkillFolder.Installed) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(skill.manifest.name)
                    .font(.system(size: 13, weight: .medium))
                Text(skill.manifest.description)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button("Remove") { remove(skill) }
                .controlSize(.small)
                .accessibilityLabel("Remove \(skill.manifest.name)")
        }
    }

    private func reload() {
        skills = SkillFolder.installed()
    }

    private func remove(_ skill: SkillFolder.Installed) {
        do {
            try SkillFolder.remove(skill)
            failure = nil
            reload()
        } catch {
            failure = error.localizedDescription
        }
    }
}
