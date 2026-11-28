import Foundation

/// Hard-coded v1 ignore rules for linked-folder indexing.
nonisolated enum IgnoreRules {
    static let ignoredDirectoryNames: Set<String> = [
        "node_modules", ".git", ".build", "build", "DerivedData", "dist",
        ".venv", "venv", "__pycache__", "Pods", ".next", "target",
    ]

    /// True for hidden names and the fixed list of build/dependency directories.
    static func isIgnored(name: String) -> Bool {
        name.hasPrefix(".") || ignoredDirectoryNames.contains(name)
    }

    /// True when any component of a '/'-separated relative path is ignored.
    static func isIgnored(relPath: String) -> Bool {
        relPath.split(separator: "/").contains { isIgnored(name: String($0)) }
    }
}
