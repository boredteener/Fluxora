import Foundation

public enum FluxoraError: LocalizedError, Equatable {
    case notAFluxoraFile
    case newerFormat(Int)
    case damaged(String)
    case missingMedia([String])
    case notEnoughSpace(needed: Int64)
    case message(String)

    public var errorDescription: String? {
        switch self {
        case .notAFluxoraFile: return "This is not a Fluxora file."
        case .newerFormat: return "This file was made with a newer version of Fluxora. Update the app to open it."
        case .damaged(let what): return "The file is damaged: \(what)."
        case .missingMedia(let names): return "Missing media: \(names.joined(separator: ", "))."
        case .notEnoughSpace(let n): return "Not enough free space. This needs \(ByteCountFormatter.string(fromByteCount: n, countStyle: .file))."
        case .message(let m): return m
        }
    }
}

/// The .fluxora share format: a short header, a JSON index, then the files one after another.
/// Media is already compressed, so it is stored as is and copied in chunks to keep memory flat.
public enum Archive {
    static let magic = Data("FLUXORA1".utf8)
    static let chunk = 1 << 20

    struct Entry: Codable { var path: String; var size: Int64 }
    struct Index: Codable { var format: Int; var kind: String; var entries: [Entry] }

    public static func pack(directory: URL, to destination: URL, kind: String, excluding: Set<String> = []) throws {
        let fm = FileManager.default
        let root = directory.resolvingSymlinksInPath().path + "/"
        var entries: [Entry] = []
        let walker = fm.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])
        while let url = walker?.nextObject() as? URL {
            let v = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard v.isRegularFile == true else { continue }
            let path = String(url.resolvingSymlinksInPath().path.dropFirst(root.count))
            guard let first = path.split(separator: "/").first, !excluding.contains(String(first)), !url.lastPathComponent.hasPrefix("proxy-"), !url.lastPathComponent.hasPrefix("part-") else { continue }
            entries.append(Entry(path: path, size: Int64(v.fileSize ?? 0)))
        }
        entries.sort { $0.path < $1.path }
        let index = try JSONEncoder().encode(Index(format: 1, kind: kind, entries: entries))
        try? fm.removeItem(at: destination)
        guard fm.createFile(atPath: destination.path, contents: nil) else { throw FluxoraError.message("Could not create the file.") }
        let out = try FileHandle(forWritingTo: destination)
        defer { try? out.close() }
        try out.write(contentsOf: magic)
        var length = UInt32(index.count).littleEndian
        try out.write(contentsOf: Data(bytes: &length, count: 4))
        try out.write(contentsOf: index)
        for e in entries {
            let input = try FileHandle(forReadingFrom: directory.appendingPathComponent(e.path))
            defer { try? input.close() }
            var left = e.size
            while left > 0 {
                let n = try autoreleasepool { () -> Int in
                    guard let d = try input.read(upToCount: Int(min(left, Int64(chunk)))), !d.isEmpty else { throw FluxoraError.damaged(e.path) }
                    try out.write(contentsOf: d)
                    return d.count
                }
                left -= Int64(n)
            }
        }
    }

    /// Unpacks into a new directory. Paths are checked so a crafted file cannot write outside it.
    @discardableResult
    public static func unpack(_ file: URL, to directory: URL) throws -> String {
        let fm = FileManager.default
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        guard try input.read(upToCount: magic.count) == magic, let lengthData = try input.read(upToCount: 4), lengthData.count == 4 else {
            throw FluxoraError.notAFluxoraFile
        }
        let length = lengthData.enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
        let fileSize = Int64(try fm.attributesOfItem(atPath: file.path)[.size] as? Int ?? 0)
        guard length > 0, Int64(length) < min(fileSize, 64 << 20), let indexData = try input.read(upToCount: length), indexData.count == length,
              let index = try? JSONDecoder().decode(Index.self, from: indexData) else { throw FluxoraError.damaged("the index cannot be read") }
        guard index.format <= 1 else { throw FluxoraError.newerFormat(index.format) }
        var total: Int64 = 0
        for e in index.entries {
            let parts = e.path.split(separator: "/", omittingEmptySubsequences: false)
            guard e.size >= 0, !e.path.isEmpty, !e.path.hasPrefix("/"), !e.path.contains("\0"), !parts.contains(".."), !parts.contains("."), !parts.contains("") else {
                throw FluxoraError.damaged("it contains an unsafe path")
            }
            total += e.size
            guard total <= fileSize else { throw FluxoraError.damaged("it ends too early") }
        }
        let space = try? directory.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        if let space, Int64(space) < total + (50 << 20) { throw FluxoraError.notEnoughSpace(needed: total) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            for e in index.entries {
                let url = directory.appendingPathComponent(e.path)
                try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                fm.createFile(atPath: url.path, contents: nil)
                let out = try FileHandle(forWritingTo: url)
                defer { try? out.close() }
                var left = e.size
                while left > 0 {
                    let n = try autoreleasepool { () -> Int in
                        guard let d = try input.read(upToCount: Int(min(left, Int64(chunk)))), !d.isEmpty else { throw FluxoraError.damaged("it ends too early") }
                        try out.write(contentsOf: d)
                        return d.count
                    }
                    left -= Int64(n)
                }
            }
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
        return index.kind
    }
}
