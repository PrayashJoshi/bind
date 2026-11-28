import Foundation
import os

/// Shared signposter for storage operations that carry a performance budget.
nonisolated enum BindSignposts {
    static let storage = OSSignposter(subsystem: "com.bind.app", category: "Storage")
    static let index = OSSignposter(subsystem: "com.bind.app", category: "Index")
    static let library = OSSignposter(subsystem: "com.bind.app", category: "Library")
    static let pdf = OSSignposter(subsystem: "com.bind.app", category: "PDF")
}
