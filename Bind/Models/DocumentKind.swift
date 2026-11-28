import Foundation
import UniformTypeIdentifiers

/// Classification of content hosted in a Bind workspace tab.
nonisolated public enum DocumentKind: String, Codable, Sendable, Hashable, CaseIterable {
    /// The landing page. Runtime only: never stored or listed as a file.
    case home = "home"
    case library = "library"
    case pdf = "pdf"
    case markdown = "markdown"
    case plainText = "text"
    case html = "html"
    case excalidraw = "excalidraw"
    case artifact = "artifact"
    case untitled = "untitled"
    case settings = "settings"
    case code = "code"
    case web = "web"
    /// Binary or otherwise unreadable-as-text files: listed, never edited, extracted or rendered from contents.
    case other = "other"
    /// Raster images: real sources, shown in the image surface and in Gallery.
    case image = "image"

    /// Raster extensions that map to `.image`. SVG is not here: it stays as it was.
    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "tiff", "tif", "bmp"
    ]

    /// Source-code extensions that map to `.code`.
    private static let codeExtensions: Set<String> = [
        "swift", "c", "h", "cpp", "hpp", "m", "mm", "rs", "go", "py", "js", "ts", "tsx", "jsx",
        "java", "kt", "rb", "php", "sh", "zsh", "json", "yaml", "yml", "toml", "sql", "css", "scss",
        "lua", "r", "jl", "hs", "ml", "ex", "exs", "zig"
    ]

    /// Infers the document kind from a file URL extension.
    public static func infer(from url: URL) -> DocumentKind {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "pdf": return .pdf
        case "md", "markdown": return .markdown
        case "html", "htm": return .html
        case "excalidraw": return .excalidraw
        case "txt", "text": return .plainText
        default:
            if imageExtensions.contains(ext) { return .image }
            if codeExtensions.contains(ext) { return .code }
            // Unknown or missing extensions stay editable text (Makefile, LICENSE).
            guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return .plainText }
            if textTypes.contains(where: type.conforms(to:)) { return .plainText }
            if binaryTypes.contains(where: type.conforms(to:)) { return .other }
            return .plainText
        }
    }

    private static let textTypes: [UTType] = [.text, .sourceCode, .json, .xml, .propertyList]
    private static let binaryTypes: [UTType] = [
        .image, .audiovisualContent, .archive, .font, .executable, .epub, .diskImage, .database, .spreadsheet, .presentation
    ]

    /// The canonical file extension associated with this document kind (without dot).
    public var defaultFileExtension: String {
        switch self {
        case .markdown: return "md"
        case .pdf: return "pdf"
        case .html: return "html"
        case .excalidraw: return "excalidraw"
        case .plainText: return "txt"
        case .artifact: return "json"
        default: return "txt"
        }
    }

    /// Extension used for a managed payload file (`files/<UUID>.<ext>`). Unknown kinds keep `binddoc`.
    public var managedPayloadExtension: String {
        switch self {
        case .markdown: return "md"
        case .plainText: return "txt"
        case .pdf: return "pdf"
        case .html: return "html"
        case .excalidraw: return "excalidraw"
        default: return "binddoc"
        }
    }

    /// Format-specific SF Symbol according to Bind design specifications.
    public var sidebarIcon: String {
        switch self {
        case .markdown: return "doc.text"
        case .pdf: return "doc.richtext"
        case .excalidraw: return "pencil.and.outline"
        case .html: return "globe"
        case .plainText, .untitled: return "text.alignleft"
        case .artifact: return "sparkles.rectangle.stack"
        case .home: return "house"
        case .library: return "building.columns"
        case .settings: return "gearshape"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .web: return "link"
        case .other: return "doc"
        case .image: return "photo"
        }
    }
}
