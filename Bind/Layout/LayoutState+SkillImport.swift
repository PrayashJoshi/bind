import AppKit

extension LayoutState {
    /// Asks for a skill folder, shows its name and description once, and copies it in on approval.
    @discardableResult
    func importSkill() -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Skill"
        guard panel.runModal() == .OK, let folder = panel.url else { return false }

        let alert = NSAlert()
        do {
            let manifest = try SkillFolder.manifest(of: folder)
            alert.messageText = "Import the skill \"\(manifest.name)\"?"
            alert.informativeText = manifest.description
            alert.addButton(withTitle: "Import")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
            try SkillFolder.install(folder)
            return true
        } catch {
            let failure = NSAlert()
            failure.messageText = "Couldn't import that skill"
            failure.informativeText = error.localizedDescription
            failure.runModal()
            return false
        }
    }
}
