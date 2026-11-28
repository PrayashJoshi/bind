//
//  ProjectBreadcrumbs.swift
//  Bind
//
//  Breadcrumb models, resolution, and sorting fields for project view.
//

import Foundation

public struct ProjectBreadcrumb: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let location: ActiveStorageLocation

    public init(id: String, title: String, location: ActiveStorageLocation) {
        self.id = id
        self.title = title
        self.location = location
    }
}

public enum ProjectSortField: String, CaseIterable, Identifiable, Sendable {
    case dateModified = "Date Modified"
    case dateCreated = "Date Created"
    case name = "Name"
    case kind = "Kind"

    public var id: String { rawValue }
}

public enum ProjectBreadcrumbResolver {
    /// Resolves interactive breadcrumbs for a given storage location.
    public static func resolveBreadcrumbs(
        for location: ActiveStorageLocation,
        allFolders: [BindFolderRecord] = []
    ) -> [ProjectBreadcrumb] {
        switch location {
        case .rootLibrary:
            return [
                ProjectBreadcrumb(id: "root-library", title: "Bind Library", location: .rootLibrary)
            ]

        case .trash:
            return [
                ProjectBreadcrumb(id: "root-library", title: "Bind Library", location: .rootLibrary),
                ProjectBreadcrumb(id: "trash", title: "Trash", location: .trash)
            ]

        case .gallery:
            return [ProjectBreadcrumb(id: "gallery", title: "Gallery", location: .gallery)]

        case .managedFolder(let record):
            let activeRecord = allFolders.first(where: { $0.id == record.id }) ?? record
            var crumbs: [ProjectBreadcrumb] = [
                ProjectBreadcrumb(
                    id: "managed-\(activeRecord.id.uuidString)",
                    title: activeRecord.name,
                    location: .managedFolder(activeRecord)
                )
            ]
            var currentParentID = activeRecord.parentFolderID
            var visitedIDs: Set<UUID> = [activeRecord.id]
            while let parentID = currentParentID, !visitedIDs.contains(parentID) {
                visitedIDs.insert(parentID)
                if let parentFolder = allFolders.first(where: { $0.id == parentID }) {
                    crumbs.insert(
                        ProjectBreadcrumb(
                            id: "managed-\(parentFolder.id.uuidString)",
                            title: parentFolder.name,
                            location: .managedFolder(parentFolder)
                        ),
                        at: 0
                    )
                    currentParentID = parentFolder.parentFolderID
                } else {
                    break
                }
            }
            if crumbs.first?.id != "managed-\(BindFolderRecord.inboxID.uuidString)" {
                crumbs.insert(
                    ProjectBreadcrumb(id: "root-library", title: "Bind Library", location: .rootLibrary),
                    at: 0
                )
            }
            return crumbs

        case .linkedFolder(let folderRecord, let subpath):
            var crumbs: [ProjectBreadcrumb] = [
                ProjectBreadcrumb(
                    id: "linked-\(folderRecord.id.uuidString)",
                    title: folderRecord.name,
                    location: .linkedFolder(folder: folderRecord, subpath: nil)
                )
            ]
            if let subpath, !subpath.isEmpty {
                let parts = subpath.split(separator: "/").map(String.init)
                var progressivePath = ""
                for part in parts {
                    progressivePath = progressivePath.isEmpty ? part : "\(progressivePath)/\(part)"
                    crumbs.append(
                        ProjectBreadcrumb(
                            id: "linked-\(folderRecord.id.uuidString)/\(progressivePath)",
                            title: part,
                            location: .linkedFolder(folder: folderRecord, subpath: progressivePath)
                        )
                    )
                }
            }
            return crumbs
        }
    }

    /// Resolves the immediate parent location to pop up to, resolving to `.rootLibrary` when at the top.
    public static func resolveParentLocation(
        for location: ActiveStorageLocation,
        allFolders: [BindFolderRecord] = []
    ) -> ActiveStorageLocation? {
        switch location {
        case .rootLibrary:
            return nil

        case .trash, .gallery:
            return .rootLibrary

        case .managedFolder(let record):
            let activeRecord = allFolders.first(where: { $0.id == record.id }) ?? record
            if let parentID = activeRecord.parentFolderID,
               let parent = allFolders.first(where: { $0.id == parentID }) {
                return .managedFolder(parent)
            }
            return .rootLibrary

        case .linkedFolder(let folderRecord, let subpath):
            guard let subpath, !subpath.isEmpty else {
                return .rootLibrary
            }
            let parts = subpath.split(separator: "/").map(String.init)
            if parts.count > 1 {
                let parentSubpath = parts.dropLast().joined(separator: "/")
                return .linkedFolder(folder: folderRecord, subpath: parentSubpath)
            } else {
                return .linkedFolder(folder: folderRecord, subpath: nil)
            }
        }
    }
}
