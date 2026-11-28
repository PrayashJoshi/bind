import CoreGraphics
import Foundation
import ImageIO

/// The 9 animation rows of the Codex Pet v1 spritesheet contract (1536×1872, 8×9 cells of 192×208).
nonisolated public enum PetAnimationState: Int, CaseIterable, Sendable {
    case idle = 0
    case runningRight = 1
    case runningLeft = 2
    case waving = 3
    case jumping = 4
    case failed = 5
    case waiting = 6
    case running = 7
    case review = 8

    /// Active frame count in this row of the 8×9 atlas.
    public var frameCount: Int {
        switch self {
        case .idle: return 6
        case .runningRight: return 8
        case .runningLeft: return 8
        case .waving: return 4
        case .jumping: return 5
        case .failed: return 8
        case .waiting: return 6
        case .running: return 6
        case .review: return 6
        }
    }

    /// Playback cadence for this animation row.
    public var fps: Double {
        switch self {
        case .idle, .waiting: return 6.0
        case .waving, .review: return 8.0
        case .running, .runningRight, .runningLeft, .jumping, .failed: return 10.0
        }
    }

    /// Human-readable label shown in Settings and the pet's context menu.
    public var label: String {
        switch self {
        case .idle: return "Idle"
        case .runningRight: return "Moving Right"
        case .runningLeft: return "Moving Left"
        case .waving: return "Greeting"
        case .jumping: return "Celebrating"
        case .failed: return "Error"
        case .waiting: return "Thinking"
        case .running: return "Working"
        case .review: return "Reviewing"
        }
    }

    /// How long a transient state plays before settling back to `.idle`, or `nil` for sustained states.
    public var settleDelay: TimeInterval? {
        switch self {
        case .waving: return 1.0
        case .jumping: return 1.2
        case .review: return 1.4
        case .failed: return 2.0
        case .runningRight, .runningLeft: return 0.25
        case .idle, .waiting, .running: return nil
        }
    }

    /// The row that says what the agent is doing. A finished run celebrates, or reviews when it used tools.
    static func state(for phase: AgentActivity.Phase, usedTools: Bool) -> PetAnimationState {
        switch phase {
        case .idle: return .idle
        case .thinking: return .waiting
        case .working: return .running
        case .needsYou: return .waving
        case .done: return usedTools ? .review : .jumping
        case .failed: return .failed
        }
    }
}

/// Pre-sliced 192×208 `CGImage` frames for all 9 rows of a Codex-compatible pet atlas.
nonisolated public struct PetAtlas: Sendable {
    public static let cellWidth = 192
    public static let cellHeight = 208
    public static let columns = 8
    public static let rows = 9
    public static let atlasWidth = cellWidth * columns   // 1536
    public static let atlasHeight = cellHeight * rows    // 1872
    public static let totalFrames = 57

    /// Indexed by `PetAnimationState.rawValue` (0..<9), each holding `state.frameCount` cropped `CGImage`s.
    public let frames: [[CGImage]]

    public init(frames: [[CGImage]]) {
        self.frames = frames
    }

    /// Returns the `CGImage` for a given animation state and frame index (wrapping modulo the row's frame count).
    public func frame(for state: PetAnimationState, at index: Int) -> CGImage {
        let row = frames[state.rawValue]
        return row[ abs(index) % row.count ]
    }

    /// First idle frame, used as a crisp thumbnail in Settings.
    public var previewImage: CGImage {
        frames[PetAnimationState.idle.rawValue][0]
    }

    /// Largest spritesheet file taken, and the widest (twice the contract's 1536).
    public static let maxFileBytes = 8 * 1024 * 1024
    public static let maxPixelWidth = atlasWidth * 2

    /// Decodes a PNG or WebP spritesheet at `url` immediately into an uncompressed pixel buffer and slices its 57 frames.
    /// The file size and pixel size are checked first, so a hostile sheet is refused before anything is decoded.
    public static func load(from url: URL) throws -> PetAtlas {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        guard size > 0, size <= maxFileBytes else {
            throw PetFolder.ImportError.invalid("A spritesheet can be 8 MB at most.")
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            throw PetFolder.ImportError.invalid("Couldn't read the spritesheet image at \"\(url.lastPathComponent)\".")
        }
        guard width <= maxPixelWidth, height <= maxPixelWidth * atlasHeight / atlasWidth else {
            throw PetFolder.ImportError.invalid("Spritesheet must be \(atlasWidth)×\(atlasHeight) pixels, or twice that; got \(width)×\(height).")
        }
        guard let cgImage = CGImageSourceCreateImageAtIndex(
            source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        ) else {
            throw PetFolder.ImportError.invalid("Couldn't decode spritesheet image at \"\(url.lastPathComponent)\".")
        }
        return try slice(cgImage)
    }

    /// Slices a 1536×1872 (or exact integer multiple) spritesheet into 9 rows of 192×208 cells.
    public static func slice(_ atlas: CGImage) throws -> PetAtlas {
        guard atlas.width >= atlasWidth,
              atlas.height >= atlasHeight,
              atlas.width % columns == 0 else {
            throw PetFolder.ImportError.invalid(
                "Spritesheet must be \(atlasWidth)×\(atlasHeight) pixels (8×9 grid of \(cellWidth)×\(cellHeight) cells); got \(atlas.width)×\(atlas.height)."
            )
        }
        let cw = atlas.width / columns
        let ch = (cw * cellHeight) / cellWidth
        guard cw * cellHeight == ch * cellWidth,
              atlas.height >= ch * rows,
              atlas.height % ch == 0 else {
            throw PetFolder.ImportError.invalid(
                "Spritesheet height (\(atlas.height)) does not match \(cellWidth)×\(cellHeight) cell aspect ratio across \(rows) rows."
            )
        }

        var allRows: [[CGImage]] = []
        allRows.reserveCapacity(rows)

        for state in PetAnimationState.allCases {
            let y = state.rawValue * ch
            var rowFrames: [CGImage] = []
            rowFrames.reserveCapacity(state.frameCount)

            for col in 0..<state.frameCount {
                let rect = CGRect(x: col * cw, y: y, width: cw, height: ch)
                guard let cropped = atlas.cropping(to: rect) else {
                    throw PetFolder.ImportError.invalid("Failed to slice frame (\(col), \(state.rawValue)).")
                }
                rowFrames.append(cropped)
            }
            allRows.append(rowFrames)
        }

        return PetAtlas(frames: allRows)
    }

    /// Built-in zero-dependency pixel-art companion, generated once into a standard 1536×1872 sheet and sliced via `slice(_:)`.
    public static let builtIn: PetAtlas = {
        let image = makeBuiltInAtlasImage()
        return try! slice(image)
    }()

    /// Generates a 1536×1872 RGBA8 atlas with distinct pixel-art poses for all 9 rows.
    public static func makeBuiltInAtlasImage() -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = CGContext(
            data: nil,
            width: atlasWidth,
            height: atlasHeight,
            bitsPerComponent: 8,
            bytesPerRow: atlasWidth * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )!

        // Flip so (0, 0) is top-left, matching CGImage.cropping(to:) pixel coordinates.
        ctx.translateBy(x: 0, y: CGFloat(atlasHeight))
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .none

        let scale = 12 // 16×17 logical grid inside 192×208 cell
        for state in PetAnimationState.allCases {
            for col in 0..<state.frameCount {
                drawBuiltInCell(ctx: ctx, state: state, col: col, pixelSize: scale)
            }
        }

        return ctx.makeImage()!
    }

    private static func drawBuiltInCell(ctx: CGContext, state: PetAnimationState, col: Int, pixelSize: Int) {
        let originX = col * cellWidth
        let originY = state.rawValue * cellHeight

        func px(_ gx: Int, _ gy: Int, _ w: Int = 1, _ h: Int = 1) -> CGRect {
            CGRect(
                x: originX + gx * pixelSize,
                y: originY + gy * pixelSize + 4,
                width: w * pixelSize,
                height: h * pixelSize
            )
        }

        // Bobbing / jumping vertical offset in logical pixels
        let dy: Int
        switch state {
        case .idle:
            dy = (col == 2 || col == 3) ? 1 : 0
        case .runningRight, .runningLeft, .running:
            dy = (col % 2 == 1) ? -1 : 0
        case .jumping:
            let curve = [1, -1, -2, -1, 0]
            dy = curve[col % curve.count]
        case .waving, .waiting, .review:
            dy = (col % 2 == 1) ? 0 : 1
        case .failed:
            dy = 0
        }

        // Horizontal shake on failed
        let dx: Int
        switch state {
        case .failed:
            dx = (col % 2 == 0) ? -1 : 1
        case .runningRight:
            dx = 1
        case .runningLeft:
            dx = -1
        default:
            dx = 0
        }

        // Ground shadow
        ctx.setFillColor(red: 0.08, green: 0.09, blue: 0.12, alpha: 0.24)
        ctx.fill(px(4 + dx, 14, 8, 1))

        // Palette: warm slate body, cream face, accent visor/details
        let isFailed = (state == .failed)
        let bodyR: CGFloat = isFailed ? 0.68 : 0.24
        let bodyG: CGFloat = isFailed ? 0.22 : 0.27
        let bodyB: CGFloat = isFailed ? 0.22 : 0.34

        // Ears / antennae
        ctx.setFillColor(red: bodyR, green: bodyG, blue: bodyB, alpha: 1.0)
        ctx.fill(px(4 + dx, 3 + dy, 2, 2))
        ctx.fill(px(10 + dx, 3 + dy, 2, 2))

        // Head & torso rounded block
        ctx.fill(px(3 + dx, 5 + dy, 10, 7))
        ctx.fill(px(4 + dx, 4 + dy, 8, 9))

        // Face screen
        ctx.setFillColor(red: 0.95, green: 0.96, blue: 0.98, alpha: 1.0)
        ctx.fill(px(4 + dx, 6 + dy, 8, 4))

        // Eyes
        ctx.setFillColor(red: 0.12, green: 0.14, blue: 0.18, alpha: 1.0)
        let eyeShift = (state == .review) ? ((col < 3) ? -1 : 1) : (state == .runningRight ? 1 : (state == .runningLeft ? -1 : 0))
        if state == .idle && col == 4 {
            // Blink
            ctx.fill(px(5 + dx, 8 + dy, 2, 1))
            ctx.fill(px(9 + dx, 8 + dy, 2, 1))
        } else if isFailed {
            // Alert eyes
            ctx.setFillColor(red: 0.85, green: 0.18, blue: 0.18, alpha: 1.0)
            ctx.fill(px(5 + dx, 7 + dy, 2, 2))
            ctx.fill(px(9 + dx, 7 + dy, 2, 2))
        } else {
            ctx.fill(px(5 + dx + eyeShift, 7 + dy, 2, 2))
            ctx.fill(px(9 + dx + eyeShift, 7 + dy, 2, 2))
        }

        // Arms
        ctx.setFillColor(red: bodyR, green: bodyG, blue: bodyB, alpha: 1.0)
        ctx.fill(px(2 + dx, 8 + dy, 1, 3))
        if state == .waving {
            let waveY = (col % 2 == 0) ? 5 : 6
            ctx.fill(px(13 + dx, waveY + dy, 1, 3))
        } else {
            ctx.fill(px(13 + dx, 8 + dy, 1, 3))
        }

        // Feet stride
        let leftFootY = ((state == .runningRight || state == .runningLeft || state == .running) && col % 2 == 0) ? 12 : 13
        let rightFootY = ((state == .runningRight || state == .runningLeft || state == .running) && col % 2 == 1) ? 12 : 13
        ctx.fill(px(5 + dx, leftFootY + dy, 2, 1))
        ctx.fill(px(9 + dx, rightFootY + dy, 2, 1))

        // State indicator accents above head
        switch state {
        case .waiting:
            // Thinking ellipsis dots
            ctx.setFillColor(red: 0.58, green: 0.42, blue: 0.88, alpha: 1.0)
            let dots = (col % 3) + 1
            for d in 0..<dots {
                ctx.fill(px(5 + d * 3, 1, 1, 1))
            }
        case .running:
            // Active work spark
            ctx.setFillColor(red: 0.22, green: 0.62, blue: 0.95, alpha: 1.0)
            let sparkX = (col % 2 == 0) ? 7 : 8
            ctx.fill(px(sparkX, 1, 2, 1))
        case .review:
            // Amber review indicator
            ctx.setFillColor(red: 0.92, green: 0.64, blue: 0.18, alpha: 1.0)
            ctx.fill(px(6 + (col % 4), 2, 2, 1))
        default:
            break
        }
    }
}

/// Manages discovery, validation, import, and removal of Codex-compatible pet packages in `BindStoragePaths.petsDirectory`.
nonisolated public enum PetFolder {
    public static let manifestName = "pet.json"
    public static let builtInID = "bind-companion"

    public struct Manifest: Codable, Equatable, Sendable {
        public let id: String
        public let displayName: String
        public let description: String
        public let spritesheetPath: String

        public init(
            id: String,
            displayName: String,
            description: String = "",
            spritesheetPath: String = "spritesheet.png"
        ) {
            self.id = id
            self.displayName = displayName
            self.description = description
            self.spritesheetPath = spritesheetPath
        }

        enum CodingKeys: String, CodingKey {
            case id
            case displayName
            case description
            case spritesheetPath
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.id = try container.decode(String.self, forKey: .id).trimmingCharacters(in: .whitespacesAndNewlines)
            self.displayName = try container.decode(String.self, forKey: .displayName).trimmingCharacters(in: .whitespacesAndNewlines)
            self.description = (try? container.decodeIfPresent(String.self, forKey: .description))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            self.spritesheetPath = (try? container.decodeIfPresent(String.self, forKey: .spritesheetPath))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "spritesheet.webp"
        }
    }

    public static let builtInManifest = Manifest(
        id: builtInID,
        displayName: "Pi",
        description: "Bind's built-in pixel companion.",
        spritesheetPath: "built-in"
    )

    public enum ImportError: LocalizedError, Equatable {
        case missingManifest
        case invalid(String)
        case alreadyInstalled(String)

        public var errorDescription: String? {
            switch self {
            case .missingManifest:
                return "That folder has no pet.json."
            case .invalid(let reason):
                return reason
            case .alreadyInstalled(let id):
                return "A pet with ID \"\(id)\" is already installed."
            }
        }
    }

    public struct Installed: Identifiable, Equatable, Sendable {
        public let manifest: Manifest
        public let url: URL
        public let spritesheetURL: URL
        public var id: String { manifest.id }
    }

    private static let allowedSpriteExtensions: Set<String> = ["png", "webp"]

    /// Resolves a relative spritesheet path inside `folder`, rejecting `..`, absolute paths, and symlink escapes.
    public static func resolveSpritesheet(_ relativePath: String, in folder: URL) -> URL? {
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.split(separator: "/").contains("..") else {
            return nil
        }
        let realFolder = folder.resolvingSymlinksInPath().path
        let candidate = folder.appendingPathComponent(relativePath).resolvingSymlinksInPath()
        guard candidate.path.hasPrefix(realFolder + "/") else { return nil }
        guard allowedSpriteExtensions.contains(candidate.pathExtension.lowercased()) else { return nil }
        return candidate
    }

    /// Validates `pet.json` and the referenced 1536×1872 spritesheet inside `folder`.
    public static func manifest(of folder: URL) throws -> Manifest {
        let file = folder.appendingPathComponent(manifestName)
        guard let data = try? Data(contentsOf: file) else {
            throw ImportError.missingManifest
        }
        let parsed: Manifest
        do {
            parsed = try JSONDecoder().decode(Manifest.self, from: data)
        } catch {
            throw ImportError.invalid("pet.json is not valid JSON: \(error.localizedDescription)")
        }

        guard isValidID(parsed.id) else {
            throw ImportError.invalid("\"\(parsed.id)\" isn't a valid pet ID. Use letters, digits, hyphens, or underscores (64 characters at most).")
        }
        guard parsed.id != builtInID else {
            throw ImportError.invalid("\"\(builtInID)\" is reserved for the built-in pet.")
        }
        guard !parsed.displayName.isEmpty, parsed.displayName.count <= 80 else {
            throw ImportError.invalid("pet.json needs a displayName between 1 and 80 characters.")
        }
        guard parsed.description.count <= 1024 else {
            throw ImportError.invalid("A pet's description can be 1,024 characters at most.")
        }
        guard let sheetURL = resolveSpritesheet(parsed.spritesheetPath, in: folder),
              FileManager.default.fileExists(atPath: sheetURL.path) else {
            throw ImportError.invalid("Spritesheet \"\(parsed.spritesheetPath)\" was not found inside the pet folder.")
        }

        // Validate that the spritesheet decodes and slices cleanly into the 8×9 (192×208) grid.
        _ = try PetAtlas.load(from: sheetURL)
        return parsed
    }

    /// Copies a validated pet folder into `root` (`BindStoragePaths.petsDirectory`).
    @discardableResult
    public static func install(_ folder: URL, root: URL = BindStoragePaths.petsDirectory) throws -> Installed {
        let validManifest = try manifest(of: folder)
        let target = root.appendingPathComponent(validManifest.id, isDirectory: true)
        guard !FileManager.default.fileExists(atPath: target.path) else {
            throw ImportError.alreadyInstalled(validManifest.id)
        }
        // Only the two files the contract names are taken; anything else in the folder stays behind.
        guard let source = resolveSpritesheet(validManifest.spritesheetPath, in: folder) else {
            throw ImportError.invalid("Spritesheet path could not be resolved.")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        do {
            // Written out as bytes, so a pet.json that is a link is not copied as a link.
            try Data(contentsOf: folder.appendingPathComponent(manifestName)).write(to: target.appendingPathComponent(manifestName))
            let destination = target.appendingPathComponent(validManifest.spritesheetPath)
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: destination)
        } catch {
            try? fm.removeItem(at: target)
            throw error
        }
        guard let sheetURL = resolveSpritesheet(validManifest.spritesheetPath, in: target) else {
            try? fm.removeItem(at: target)
            throw ImportError.invalid("Installed spritesheet path could not be resolved.")
        }
        return Installed(manifest: validManifest, url: target, spritesheetURL: sheetURL)
    }

    /// Lists all valid installed pets in `root`, sorted by `displayName`.
    public static func installed(root: URL = BindStoragePaths.petsDirectory) -> [Installed] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return folders.compactMap { folder -> Installed? in
            guard let m = try? manifest(of: folder),
                  let sheetURL = resolveSpritesheet(m.spritesheetPath, in: folder) else {
                return nil
            }
            return Installed(manifest: m, url: folder, spritesheetURL: sheetURL)
        }
        .sorted { $0.manifest.displayName.localizedStandardCompare($1.manifest.displayName) == .orderedAscending }
    }

    /// Moves an installed pet folder to the Trash.
    public static func remove(_ pet: Installed) throws {
        try FileManager.default.trashItem(at: pet.url, resultingItemURL: nil)
    }

    private static func isValidID(_ id: String) -> Bool {
        !id.isEmpty
            && id.count <= 64
            && id.range(of: "^[a-zA-Z0-9]+([_-][a-zA-Z0-9]+)*$", options: .regularExpression) != nil
    }
}
