import Foundation

/// Bind's skills folder: what the agent may read from it, and how a skill gets into it.
///
/// MVP: skills are instructions only. Running a skill's scripts waits for the VM runner.
nonisolated public enum SkillFolder {
    public struct Manifest: Equatable, Sendable {
        public let name: String
        public let description: String
    }

    public enum ImportError: LocalizedError, Equatable {
        case missingManifest
        case invalid(String)
        case alreadyInstalled(String)

        public var errorDescription: String? {
            switch self {
            case .missingManifest: return "That folder has no SKILL.md."
            case .invalid(let reason): return reason
            case .alreadyInstalled(let name): return "A skill named \"\(name)\" is already installed."
            }
        }
    }

    private static let manifestName = "SKILL.md"
    private static let scriptExtensions: Set<String> = ["sh", "bash", "zsh", "py", "js", "mjs", "ts", "rb", "pl"]

    // MARK: - Reading

    /// The file a tool may read for `path`, or nil when it leaves the skills folder. The storage
    /// provider's traversal check doesn't follow symlinks, and here one could point anywhere.
    public static func resolve(_ path: String, root: URL = BindStoragePaths.skillsDirectory) -> URL? {
        guard !path.split(separator: "/").contains("..") else { return nil }
        let candidate = path.hasPrefix("/")
            ? URL(fileURLWithPath: path)
            : root.appendingPathComponent(path)
        let realRoot = root.resolvingSymlinksInPath().path
        guard candidate.resolvingSymlinksInPath().path.hasPrefix(realRoot + "/") else { return nil }
        return candidate.resolvingSymlinksInPath()
    }

    public static func read(path: String, root: URL = BindStoragePaths.skillsDirectory) -> ToolOutput {
        guard let url = resolve(path, root: root) else {
            return .error("\"\(path)\" is outside Bind's skills folder. Only files in that folder can be read by path.")
        }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return .error("Couldn't read \"\(path)\" as text.")
        }
        let note = url.lastPathComponent == manifestName && carriesScripts(url.deletingLastPathComponent())
            ? "Note: this skill includes scripts, and Bind can't run scripts yet. Follow only what can be done without them.\n\n"
            : ""
        return .success(ToolOutput.capped(note + text))
    }

    private static func carriesScripts(_ folder: URL) -> Bool {
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) else { return false }
        return files.contains { ($0 as? URL).map { scriptExtensions.contains($0.pathExtension.lowercased()) } ?? false }
    }

    // MARK: - Installed

    public struct Installed: Identifiable, Equatable, Sendable {
        public let manifest: Manifest
        public let url: URL
        public var id: URL { url }
    }

    /// Skills that would be listed to the model, by name.
    public static func installed(root: URL = BindStoragePaths.skillsDirectory) -> [Installed] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders
            .compactMap { folder in (try? manifest(of: folder)).map { Installed(manifest: $0, url: folder) } }
            .sorted { $0.manifest.name < $1.manifest.name }
    }

    /// Moves a skill to the Trash, so removing one can be undone.
    public static func remove(_ skill: Installed) throws {
        try FileManager.default.trashItem(at: skill.url, resultingItemURL: nil)
    }

    // MARK: - Importing

    /// Applies pi's rules for a skill, so anything accepted here is also listed to the model.
    public static func manifest(of folder: URL) throws -> Manifest {
        let file = folder.appendingPathComponent(manifestName)
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { throw ImportError.missingManifest }
        let fields = frontmatter(text)
        guard let description = fields["description"], !description.isEmpty else {
            throw ImportError.invalid("SKILL.md needs a description in its frontmatter.")
        }
        guard description.count <= 1024 else {
            throw ImportError.invalid("A skill's description can be 1,024 characters at most.")
        }
        let name = fields["name"] ?? folder.lastPathComponent
        guard isValidName(name) else {
            throw ImportError.invalid("\"\(name)\" isn't a valid skill name. Use lowercase letters, digits and single hyphens, 64 characters at most.")
        }
        return Manifest(name: name, description: description)
    }

    /// Copies an approved skill folder in under its own name, returning where it landed.
    @discardableResult
    public static func install(_ folder: URL, root: URL = BindStoragePaths.skillsDirectory) throws -> URL {
        let manifest = try manifest(of: folder)
        let target = root.appendingPathComponent(manifest.name, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: target.path) else {
            throw ImportError.alreadyInstalled(manifest.name)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: folder, to: target)
        return target
    }

    private static func isValidName(_ name: String) -> Bool {
        name.count <= 64
            && name.range(of: "^[a-z0-9]+(-[a-z0-9]+)*$", options: .regularExpression) != nil
    }

    /// The `key: value` lines between the opening and closing `---`.
    private static func frontmatter(_ text: String) -> [String: String] {
        let lines = text.components(separatedBy: .newlines)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return [:] }
        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
            if line.trimmingCharacters(in: .whitespaces) == "---" { break }
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'"))
            fields[key] = value
        }
        return fields
    }
}
