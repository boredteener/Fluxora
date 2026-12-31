import AVFoundation
import CoreGraphics
import Foundation
import FluxoraCore

/// Opens the files of one project. Each renderer has its own, so a running export never disturbs the preview's decoders.
final class MediaLibrary {
    let folder: URL
    private var videos: [(key: String, source: VideoSource)] = []
    private var infos: [String: VideoInfo] = [:]
    private var images: [String: CGImage] = [:]
    /// Decoders that may stay open. Overlapping clips each need one.
    private let limit = 6

    init(folder: URL) { self.folder = folder }

    func url(_ asset: Asset) -> URL { folder.appendingPathComponent(asset.fileName) }

    /// The same clip used on two layers gets two decoders, because each plays at its own position.
    func video(_ asset: Asset, for layer: UUID, proxy: Bool) throws -> VideoSource {
        var file = asset.fileName
        if proxy, let p = asset.proxyFileName, FileManager.default.fileExists(atPath: folder.appendingPathComponent(p).path) { file = p }
        let key = "\(layer.uuidString)|\(file)"
        if let i = videos.firstIndex(where: { $0.key == key }) {
            let v = videos.remove(at: i)
            videos.append(v)
            return v.source
        }
        let source = try VideoSource(url: folder.appendingPathComponent(file), info: try info(file))
        videos.append((key, source))
        if videos.count > limit { videos.removeFirst().source.close() }
        return source
    }

    func info(_ file: String) throws -> VideoInfo {
        if let i = infos[file] { return i }
        let i = try MediaInfoFile.load(for: folder.appendingPathComponent(file))
        infos[file] = i
        return i
    }

    func image(_ asset: Asset) throws -> CGImage {
        if let i = images[asset.fileName] { return i }
        guard let i = ImageFile.load(url(asset)) else { throw MediaError.unreadable(asset.name) }
        if images.count > 6 { images.removeAll() }
        images[asset.fileName] = i
        return i
    }

    func assetsChanged() { infos.removeAll(); images.removeAll() }
    func trim() { for v in videos { v.source.trim() }; images.removeAll() }
}

/// Frame times are stored beside the clip, so opening a project does not have to scan its files again.
public enum MediaInfoFile {
    public static func load(for url: URL) throws -> VideoInfo {
        let side = url.appendingPathExtension("info")
        if let d = try? Data(contentsOf: side), let i = try? PropertyListDecoder().decode(VideoInfo.self, from: d), !i.times.isEmpty { return i }
        let i = try VideoInfo.read(url), encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try? encoder.encode(i).write(to: side, options: .atomic)
        return i
    }
}
