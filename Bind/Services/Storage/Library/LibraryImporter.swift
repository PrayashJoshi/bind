import AppKit
import Foundation
import UniformTypeIdentifiers

/// UI-facing import entry points shared by drag-and-drop and the `library.import` command.
@MainActor
enum LibraryImporter {
    /// The reserved Inbox: where anything not dropped on a specific folder goes.
    static func inboxLocation() async -> ActiveStorageLocation {
        guard let inbox = try? await BindMetadataStore.shared.fetchFolder(id: BindFolderRecord.inboxID) else {
            return .rootLibrary
        }
        return .managedFolder(inbox)
    }

    private static func resolve(_ location: ActiveStorageLocation?) async -> ActiveStorageLocation {
        // Trash and Gallery are views, so a drop on either goes to Inbox.
        guard let location, location.holdsFiles else { return await inboxLocation() }
        return location
    }

    /// Copies files into `location` (the Inbox when `nil`). Directories are offered as linked folders instead,
    /// or passed straight to `link` when the caller already knows that's what's wanted.
    /// Returns the imported items so callers can reveal them.
    @discardableResult
    static func importURLs(
        _ urls: [URL],
        into location: ActiveStorageLocation? = nil,
        link: ((URL) async throws -> Void)? = nil
    ) async -> [BindStorageItem] {
        let target = await resolve(location)
        let isDir: (URL) -> Bool = { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
        let files = urls.filter { !isDir($0) }
        let directories = urls.filter(isDir)

        var imported: [BindStorageItem] = []
        if !files.isEmpty {
            ActivityTracker.shared.update(.importing, label: files.count == 1 ? "Importing 1 file" : "Importing \(files.count) files")
            defer { ActivityTracker.shared.finish(.importing) }
            do {
                imported = try await BindStorageProvider.shared.importFiles(files, into: target)
            } catch {
                present(error: error)
            }
        }
        for dir in directories {
            guard let link else { await offerToLink(dir); continue }
            do { try await link(dir) } catch { present(error: error) }
        }
        return imported
    }

    /// Opens a multi-selection panel and imports the picks into `location` (the Inbox when `nil`).
    static func presentImportPanel(into location: ActiveStorageLocation? = nil) async -> [BindStorageItem] {
        let target = await resolve(location)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Import"
        panel.message = "Import into \(target.displayName)"
        guard panel.runModal() == .OK else { return [] }
        return await importURLs(panel.urls, into: target)
    }

    /// Asks for one folder to link. The folder stays where it is.
    static func chooseFolderToLink() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Link Folder"
        panel.message = "Choose a folder to link. It stays where it is."
        return panel.runModal() == .OK ? panel.url : nil
    }

    /// Reads file URLs out of drop providers, then imports them.
    static func handleDrop(
        _ providers: [NSItemProvider],
        into location: ActiveStorageLocation? = nil,
        onImported: @escaping ([BindStorageItem]) -> Void = { _ in },
        link: ((URL) async throws -> Void)? = nil
    ) -> Bool {
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !fileProviders.isEmpty else { return false }
        Task {
            var urls: [URL] = []
            for p in fileProviders {
                if let url = await loadURL(from: p) { urls.append(url) }
            }
            onImported(await importURLs(urls, into: location, link: link))
        }
        return true
    }

    private static func loadURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { cont in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in cont.resume(returning: url) }
        }
    }

    private static func offerToLink(_ url: URL) async {
        let alert = NSAlert()
        alert.messageText = "Link “\(url.lastPathComponent)”?"
        alert.informativeText = "Folders aren't copied. Linking keeps the folder where it is and shows its files in Bind."
        alert.addButton(withTitle: "Link Folder")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            let bookmark = try BindSecurityScopedBookmark.createBookmark(for: url)
            let created = try await BindMetadataStore.shared.createLinkedFolder(
                BindLinkedFolderRecord(name: url.lastPathComponent, url: url, bookmarkData: bookmark))
            await LibraryWatcher.shared.add(linkedFolderID: created.id)
        } catch {
            present(error: error)
        }
    }

    static func present(error: Error) {
        NSAlert(error: error).runModal()
    }

    static func present(message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.runModal()
    }
}
