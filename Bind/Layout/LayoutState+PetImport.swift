import AppKit

extension LayoutState {
    /// Asks for a Codex-compatible pet folder (containing `pet.json` and a 1536×1872 spritesheet),
    /// shows its name and description once, copies it into `BindStoragePaths.petsDirectory`, and selects it.
    @discardableResult
    func importPet() -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Pet"
        guard panel.runModal() == .OK, let picked = panel.url else { return false }

        var isDir: ObjCBool = false
        let folder: URL
        if FileManager.default.fileExists(atPath: picked.path, isDirectory: &isDir), isDir.boolValue {
            folder = picked
        } else {
            folder = picked.deletingLastPathComponent()
        }

        let alert = NSAlert()
        do {
            let manifest = try PetFolder.manifest(of: folder)
            alert.messageText = "Import the pet \"\(manifest.displayName)\"?"
            alert.informativeText = manifest.description.isEmpty ? "ID: \(manifest.id)" : manifest.description
            alert.addButton(withTitle: "Import")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return false }
            let installed = try PetFolder.install(folder)
            AgentPetController.shared.selectedPetID = installed.id
            AgentPetController.shared.reloadActiveAtlas()
            return true
        } catch {
            let failure = NSAlert()
            failure.messageText = "Couldn't import that pet"
            failure.informativeText = error.localizedDescription
            failure.runModal()
            return false
        }
    }
}
