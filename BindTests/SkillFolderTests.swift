import Foundation
import Testing
@testable import Bind

struct SkillFolderTests {
    fileprivate func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("skills-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    fileprivate func writeSkill(_ name: String, in root: URL, description: String? = "Does things", extra: String? = nil) throws -> URL {
        let folder = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let describe = description.map { "description: \($0)\n" } ?? ""
        try "---\nname: \(name)\n\(describe)---\nBody text\n".write(
            to: folder.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        if let extra {
            try "echo hi".write(to: folder.appendingPathComponent(extra), atomically: true, encoding: .utf8)
        }
        return folder
    }

    @Test func refusesPathsOutsideTheFolder() throws {
        let root = try makeRoot()
        #expect(SkillFolder.resolve("/etc/hosts", root: root) == nil)
        #expect(SkillFolder.resolve("../x", root: root) == nil)
        #expect(SkillFolder.resolve("a/../../x", root: root) == nil)
        #expect(SkillFolder.read(path: "/etc/hosts", root: root).isError)
    }

    @Test func refusesASymlinkThatLeavesTheFolder() throws {
        let root = try makeRoot()
        let link = root.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: "/etc/hosts"))
        #expect(SkillFolder.resolve("escape", root: root) == nil)
    }

    @Test func readsASkillFileByAbsoluteOrRelativePath() throws {
        let root = try makeRoot()
        let skill = try writeSkill("good", in: root)
        #expect(SkillFolder.read(path: "good/SKILL.md", root: root).content.contains("Body text"))
        #expect(SkillFolder.read(path: skill.appendingPathComponent("SKILL.md").path, root: root).content.contains("Body text"))
    }

    @Test func aSkillWithScriptsSaysTheyCannotRun() throws {
        let root = try makeRoot()
        _ = try writeSkill("runner", in: root, extra: "go.sh")
        #expect(SkillFolder.read(path: "runner/SKILL.md", root: root).content.contains("can't run scripts"))
    }

    @Test func importValidatesThenCopies() throws {
        let source = try makeRoot()
        let root = try makeRoot()
        let good = try writeSkill("good", in: source)
        try SkillFolder.install(good, root: root)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("good/SKILL.md").path))
        #expect(throws: SkillFolder.ImportError.alreadyInstalled("good")) { try SkillFolder.install(good, root: root) }

        let noDescription = try writeSkill("bare", in: source, description: nil)
        #expect(throws: SkillFolder.ImportError.self) { try SkillFolder.manifest(of: noDescription) }
        let badName = try writeSkill("Bad_Name", in: source)
        #expect(throws: SkillFolder.ImportError.self) { try SkillFolder.manifest(of: badName) }
    }

    @Test func toolResultsAreCappedAndSaySo() {
        let long = String(repeating: "a", count: ToolOutput.characterCap + 10)
        let capped = ToolOutput.capped(long)
        #expect(capped.contains("Cut at"))
        #expect(ToolOutput.capped("short") == "short")
    }
}

extension SkillFolderTests {
    @Test func listsValidSkillsOnly() throws {
        let root = try makeRoot()
        _ = try writeSkill("zeta", in: root)
        _ = try writeSkill("alpha", in: root)
        _ = try writeSkill("bare", in: root, description: nil)
        #expect(SkillFolder.installed(root: root).map(\.manifest.name) == ["alpha", "zeta"])
    }

    @Test func removingAMovesItOutOfTheFolder() throws {
        let root = try makeRoot()
        _ = try writeSkill("gone", in: root)
        try SkillFolder.remove(SkillFolder.installed(root: root)[0])
        #expect(SkillFolder.installed(root: root).isEmpty)
    }
}
