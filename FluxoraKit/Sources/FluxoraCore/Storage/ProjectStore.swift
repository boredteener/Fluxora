import Foundation

public struct ProjectSummary: Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var modified: Date
    public var width: Int
    public var height: Int
    public var fps: Double
    public var duration: Double
    public var thumbnail: URL?
    /// Unsaved work from a session that ended unexpectedly.
    public var hasRecovery: Bool
}

/// Projects on disk. Each one is a folder that holds its own copies of imported media, so deleting a project
/// can never touch the photo library, and an edited original can never break a project.
///
///     Projects/<id>/project.json     last saved state
///                   previous.json    the save before it, used if project.json is unreadable
///                   autosave.json    newer edits; still present after a crash
///                   Media/  Proxies/  thumbnail.jpg
public final class ProjectStore: @unchecked Sendable {
    public let root: URL
    private let fm = FileManager.default
    private let lock = NSLock()
    public static let trashLifetime: TimeInterval = 30 * 24 * 3600

    public init(root: URL) throws {
        self.root = root
        for d in [projects, trash, presets] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
    }

    public var projects: URL { root.appendingPathComponent("Projects") }
    public var trash: URL { root.appendingPathComponent("Trash") }
    public var presets: URL { root.appendingPathComponent("Presets") }
    public func directory(_ id: UUID) -> URL { projects.appendingPathComponent(id.uuidString) }
    public func media(_ id: UUID) -> URL { directory(id).appendingPathComponent("Media") }
    public func proxies(_ id: UUID) -> URL { directory(id).appendingPathComponent("Proxies") }
    public func thumbnail(_ id: UUID) -> URL { directory(id).appendingPathComponent("thumbnail.jpg") }

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        e.outputFormatting = [.sortedKeys]
        e.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return e
    }()
    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        d.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return d
    }()

    private func read(_ url: URL) throws -> Project {
        let data = try Data(contentsOf: url)
        struct Header: Decodable { var format: Int }
        if let h = try? Self.decoder.decode(Header.self, from: data), h.format > Project.currentFormat { throw FluxoraError.newerFormat(h.format) }
        return try Self.decoder.decode(Project.self, from: data)
    }

    private func date(_ url: URL) -> Date? { (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date }

    // MARK: Saving

    public func create(_ project: Project) throws {
        try fm.createDirectory(at: media(project.id), withIntermediateDirectories: true)
        try save(project)
    }

    /// Writes the project, keeping the previous save, then drops the autosave it replaces.
    public func save(_ project: Project) throws {
        lock.lock(); defer { lock.unlock() }
        let dir = directory(project.id), main = dir.appendingPathComponent("project.json"), previous = dir.appendingPathComponent("previous.json")
        let data = try Self.encoder.encode(project)
        if (try? read(main)) != nil {
            try? fm.removeItem(at: previous)
            try? fm.copyItem(at: main, to: previous)
        }
        try data.write(to: main, options: .atomic)
        try? fm.removeItem(at: dir.appendingPathComponent("autosave.json"))
    }

    public func autosave(_ project: Project) throws {
        lock.lock(); defer { lock.unlock() }
        try Self.encoder.encode(project).write(to: directory(project.id).appendingPathComponent("autosave.json"), options: .atomic)
    }

    public struct Loaded: Sendable {
        public var project: Project
        /// True when newer autosaved edits were restored.
        public var wasRecovered: Bool
        /// True when the main file was unreadable and the previous save was used.
        public var usedBackup: Bool
    }

    public func load(_ id: UUID) throws -> Loaded {
        lock.lock(); defer { lock.unlock() }
        let dir = directory(id), autosave = dir.appendingPathComponent("autosave.json")
        if fm.fileExists(atPath: autosave.path), let p = try? read(autosave) { return Loaded(project: p, wasRecovered: true, usedBackup: false) }
        do {
            return Loaded(project: try read(dir.appendingPathComponent("project.json")), wasRecovered: false, usedBackup: false)
        } catch let error as FluxoraError {
            throw error
        } catch {
            guard let p = try? read(dir.appendingPathComponent("previous.json")) else { throw FluxoraError.damaged("the project cannot be read") }
            return Loaded(project: p, wasRecovered: false, usedBackup: true)
        }
    }

    // MARK: Library

    public func list() -> [ProjectSummary] { summaries(in: projects) }
    public func listTrash() -> [ProjectSummary] { summaries(in: trash) }

    private func summaries(in folder: URL) -> [ProjectSummary] {
        let dirs = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { dir -> ProjectSummary? in
            guard let id = UUID(uuidString: dir.lastPathComponent) else { return nil }
            let autosave = dir.appendingPathComponent("autosave.json"), thumb = dir.appendingPathComponent("thumbnail.jpg")
            let recovery = fm.fileExists(atPath: autosave.path)
            guard let p = (recovery ? try? read(autosave) : nil) ?? (try? read(dir.appendingPathComponent("project.json")))
                    ?? (try? read(dir.appendingPathComponent("previous.json"))) else { return nil }
            let c = p.mainComposition
            return ProjectSummary(id: id, name: p.name, modified: p.modified, width: c.width, height: c.height, fps: c.fps, duration: c.duration,
                                  thumbnail: fm.fileExists(atPath: thumb.path) ? thumb : nil, hasRecovery: recovery)
        }.sorted { $0.modified > $1.modified }
    }

    public func rename(_ id: UUID, to name: String) throws {
        var p = try load(id).project
        p.name = name
        try save(p)
    }

    @discardableResult
    public func duplicate(_ id: UUID) throws -> Project {
        var p = try load(id).project
        p.id = UUID()
        p.name = uniqueName(p.name + " copy")
        p.created = Date(); p.modified = Date()
        let dir = directory(p.id)
        try fm.copyItem(at: directory(id), to: dir)
        for stale in ["autosave.json", "previous.json", "project.json"] { try? fm.removeItem(at: dir.appendingPathComponent(stale)) }
        do { try save(p) } catch { try? fm.removeItem(at: dir); throw error }
        return p
    }

    public func uniqueName(_ base: String) -> String {
        let names = Set(list().map(\.name))
        guard names.contains(base) else { return base }
        var n = 2
        while names.contains("\(base) \(n)") { n += 1 }
        return "\(base) \(n)"
    }

    /// Moves a project to Recently Deleted.
    public func delete(_ id: UUID) throws {
        let target = trash.appendingPathComponent(id.uuidString)
        try? fm.removeItem(at: target)
        try fm.moveItem(at: directory(id), to: target)
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: target.path)
    }

    public func restore(_ id: UUID) throws { try fm.moveItem(at: trash.appendingPathComponent(id.uuidString), to: directory(id)) }
    public func deletePermanently(_ id: UUID) throws { try fm.removeItem(at: trash.appendingPathComponent(id.uuidString)) }

    public func purgeTrash(now: Date = Date()) {
        for dir in (try? fm.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil)) ?? [] {
            if let d = date(dir), now.timeIntervalSince(d) > Self.trashLifetime { try? fm.removeItem(at: dir) }
        }
    }

    // MARK: Media

    /// Copies a file into the project and returns its stored name.
    public func importMedia(_ source: URL, into id: UUID) throws -> String {
        let folder = media(id)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let ext = source.pathExtension.lowercased()
        let name = UUID().uuidString + (ext.isEmpty ? "" : "." + ext)
        try fm.copyItem(at: source, to: folder.appendingPathComponent(name))
        return name
    }

    public func url(for asset: Asset, in id: UUID) -> URL { media(id).appendingPathComponent(asset.fileName) }

    public func missingMedia(in project: Project) -> [Asset] {
        project.assets.filter { !fm.fileExists(atPath: url(for: $0, in: project.id).path) }
    }

    /// Deletes copied media that nothing in the project uses any more. Call only when no undo history needs it.
    @discardableResult
    public func removeUnusedMedia(_ project: inout Project) -> Int64 {
        let used = project.usedAssetIDs
        project.assets.removeAll { !used.contains($0.id) }
        let keep = Set(project.assets.map(\.fileName) + project.assets.compactMap(\.proxyFileName))
        var freed: Int64 = 0
        for folder in [media(project.id), proxies(project.id)] {
            for f in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? [] where !keep.contains(f.lastPathComponent) {
                freed += Int64((try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                try? fm.removeItem(at: f)
            }
        }
        return freed
    }

    // MARK: Sharing

    public func export(_ id: UUID, to destination: URL) throws {
        let loaded = try load(id)
        if loaded.wasRecovered { try save(loaded.project) }
        try Archive.pack(directory: directory(id), to: destination, kind: "project", excluding: ["autosave.json", "previous.json", "Proxies"])
    }

    /// Imports a shared project as a new one, so it never replaces something already here.
    @discardableResult
    public func importProject(_ file: URL) throws -> Project {
        let staging = root.appendingPathComponent("Import-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staging) }
        guard try Archive.unpack(file, to: staging) == "project" else { throw FluxoraError.notAFluxoraFile }
        var p: Project
        do { p = try read(staging.appendingPathComponent("project.json")) }
        catch let e as FluxoraError { throw e }
        catch { throw FluxoraError.damaged("the project cannot be read") }
        guard !p.compositions.isEmpty, p.assets.allSatisfy({ !$0.fileName.contains("/") && !$0.fileName.contains("..") }) else {
            throw FluxoraError.damaged("the project cannot be read")
        }
        p.id = UUID()
        p.name = uniqueName(p.name)
        p.modified = Date()
        for i in p.assets.indices { p.assets[i].proxyFileName = nil }
        try fm.moveItem(at: staging, to: directory(p.id))
        try fm.createDirectory(at: media(p.id), withIntermediateDirectories: true)
        try save(p)
        return p
    }
}
