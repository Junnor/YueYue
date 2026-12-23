import AVFoundation
import AudioToolbox
import ImageIO
import CryptoKit
import UIKit
import UniformTypeIdentifiers

/*
音乐下载地址:
https://1music.cc/zh-CN
*/

struct BundledSong: Codable, Hashable {
    let path: String
    let size: Int
    let modified: Date

    var folder: String? {
        guard let slash = path.firstIndex(of: "/") else { return nil }
        return String(path[..<slash])
    }
}

struct FolderInfo: Codable {
    var name: String?
    var plays = 0
}

struct Track: Codable, Identifiable, Equatable {
    static let favoritesFolder = "我喜欢的音乐"
    let id: String
    let file: String
    var title: String
    var artist: String
    var album: String?
    let duration: Double
    var favorite = false
    var favoriteOrder: Int?
    var favoriteFolderSeeded: Bool?
    var bundled: BundledSong?
    var hidden: Bool?

    // One audio ID can appear in several folders, each with its own filename and order.
    var additionalSources: [BundledSong]?
    var sources: [BundledSong] { [bundled].compactMap { $0 } + (additionalSources ?? []) }
    var folders: Set<String> { Set(sources.compactMap(\.folder)) }
    var collections: Set<String> {
        var keys = folders
        if favorite { keys.insert(Self.favoritesFolder) }
        else { keys.remove(Self.favoritesFolder) }
        return keys
    }

    // Apply the bundled folder once so a later scan respects a manual unlike.
    mutating func seedFavorite() {
        guard favoriteFolderSeeded != true, folders.contains(Self.favoritesFolder) else { return }
        favorite = true
        favoriteFolderSeeded = true
    }

    var folder: String? { bundled?.folder ?? additionalSources?.first?.folder }

    func source(in key: String) -> BundledSong? {
        sources.filter { $0.folder == key }.min { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    var format: String { (file as NSString).pathExtension.uppercased() }
    var subtitle: String { artist.isEmpty ? format : artist }
    var artistAndAlbum: String {
        [artist, album ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }
    var cover: String { id + ".jpg" }
}

struct Library {
    let root: URL
    let musicFolder: URL
    private var index: URL { root.appendingPathComponent("Library.json") }
    private let covers: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()

    init(root: URL = URL.applicationSupportDirectory.appendingPathComponent("Music"),
         musicFolder: URL = Bundle.main.bundleURL.appendingPathComponent("Music")) {
        self.root = root
        self.musicFolder = musicFolder
    }

    // Use relative paths because the app bundle moves on each installation.
    func bundledSongs() -> [BundledSong] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey]
        guard let files = FileManager.default.enumerator(at: musicFolder,
                includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var songs: [BundledSong] = []
        for case let url as URL in files {
            guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true,
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, let date = values.contentModificationDate else { continue }
            let path = url.pathComponents.dropFirst(musicFolder.pathComponents.count).joined(separator: "/")
            songs.append(BundledSong(path: path, size: size, modified: date))
        }
        return songs.sorted { $0.path.localizedStandardCompare($1.path) == .orderedDescending }
    }

    func read() throws -> [Track] {
        guard FileManager.default.fileExists(atPath: index.path) else { return [] }
        return try JSONDecoder().decode([Track].self, from: Data(contentsOf: index))
    }

    func save(_ list: [Track]) throws {
        try JSONEncoder().encode(list).write(to: index, options: .atomic)
    }

    private var folderIndex: URL { root.appendingPathComponent("Folders.json") }

    func readFolders() throws -> [String: FolderInfo] {
        guard FileManager.default.fileExists(atPath: folderIndex.path) else { return [:] }
        return try JSONDecoder().decode([String: FolderInfo].self, from: Data(contentsOf: folderIndex))
    }

    func saveFolders(_ info: [String: FolderInfo]) throws {
        try JSONEncoder().encode(info).write(to: folderIndex, options: .atomic)
    }

    func audio(_ track: Track) -> URL {
        if let source = track.bundled { return musicFolder.appendingPathComponent(source.path) }
        return root.appendingPathComponent(track.file)
    }
    func artwork(_ track: Track) -> URL { root.appendingPathComponent(track.cover) }

    func cachedArtwork(_ track: Track, pixels: Int) -> UIImage? {
        covers.object(forKey: "\(track.id):\(pixels)" as NSString)
    }

    // The JPEG on disk is already limited to 900 px. Never open the audio file on this path.
    func thumbnail(_ track: Track, pixels: Int = 160) -> UIImage? {
        if let hit = cachedArtwork(track, pixels: pixels) { return hit }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let source = CGImageSourceCreateWithURL(artwork(track) as CFURL, nil),
              let bitmap = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let image = UIImage(cgImage: bitmap)
        covers.setObject(image, forKey: "\(track.id):\(pixels)" as NSString, cost: bitmap.bytesPerRow * bitmap.height)
        return image
    }

    enum ImportResult {
        case song(Track)
        case duplicate(String)
    }

    func prepare(_ url: URL, bundled: BundledSong? = nil, excluding ids: Set<String>) async throws -> ImportResult {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let ext = url.pathExtension.lowercased()
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        defer { try? fm.removeItem(at: temp) }
        // Only external files need a private copy. Bundled songs are read in place.
        if bundled == nil { try copySource(url, to: temp) }
        let source = bundled == nil ? temp : url
        let handle = try FileHandle(forReadingFrom: source)
        defer { try? handle.close() }
        var hash = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        let id = hash.finalize().map { String(format: "%02x", $0) }.joined()
        if ids.contains(id) { return .duplicate(id) }
        let probe = try AVAudioPlayer(contentsOf: source)
        guard probe.duration.isFinite, probe.duration > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let metadata = (try? await AVURLAsset(url: source).load(.commonMetadata)) ?? []
        func value(_ key: AVMetadataKey) async -> String {
            guard let item = metadata.first(where: { $0.commonKey == key }) else { return "" }
            return (try? await item.load(.stringValue))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let title = await value(.commonKeyTitle)
        var track = Track(id: id, file: id + "." + ext,
                          title: title.isEmpty ? url.deletingPathExtension().lastPathComponent : title,
                          artist: await value(.commonKeyArtist), duration: probe.duration, bundled: bundled)
        let album = await value(.commonKeyAlbumName)
        if !album.isEmpty { track.album = album }
        let artworkItem = metadata.first { $0.commonKey == .commonKeyArtwork }
        let artworkData = try? await artworkItem?.load(.dataValue)
        if bundled == nil, !fm.fileExists(atPath: audio(track).path) {
            try fm.moveItem(at: temp, to: audio(track))
        }
        let prepared = completeMetadata(for: track, artworkData: artworkData)
        if fm.fileExists(atPath: artwork(prepared).path) { _ = thumbnail(prepared) }
        return .song(prepared)
    }

    // Core Audio exposes FLAC comments and PICTURE blocks missing from AVAsset.commonMetadata.
    func completeMetadata(for track: Track, artworkData: Data? = nil) -> Track {
        let destination = artwork(track)
        if let artworkData { saveArtwork(artworkData, to: destination) }
        let missingArt = !FileManager.default.fileExists(atPath: destination.path)
        guard track.album == nil || missingArt else { return track }
        var file: AudioFileID?
        guard AudioFileOpenURL(audio(track) as CFURL, .readPermission, 0, &file) == noErr,
              let file else { return track }
        defer { AudioFileClose(file) }

        var result = track
        if track.album == nil {
            var raw: Unmanaged<CFDictionary>?
            var size = UInt32(MemoryLayout.size(ofValue: raw))
            AudioFileGetProperty(file, kAudioFilePropertyInfoDictionary, &size, &raw)
            let info = raw?.takeRetainedValue() as? [String: Any]
            func text(_ key: String) -> String? {
                guard let value = (info?[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !value.isEmpty else { return nil }
                return value
            }
            result.title = text(kAFInfoDictionary_Title) ?? track.title
            result.artist = text(kAFInfoDictionary_Artist) ?? track.artist
            result.album = text(kAFInfoDictionary_Album) ?? ""
        }
        if missingArt {
            var raw: Unmanaged<CFData>?
            var size = UInt32(MemoryLayout.size(ofValue: raw))
            AudioFileGetProperty(file, kAudioFilePropertyAlbumArtwork, &size, &raw)
            if let data = raw?.takeRetainedValue() { saveArtwork(data as Data, to: destination) }
        }
        return result
    }

    private func saveArtwork(_ data: Data, to destination: URL) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 900
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return }
        try? UIImage(cgImage: image).jpegData(compressionQuality: 0.9)?.write(to: destination, options: .atomic)
    }

    func restoreMetadata(for tracks: [Track]) async -> [String: Track] {
        var updates: [String: Track] = [:]
        for track in tracks where track.hidden != true {
            guard !Task.isCancelled else { break }
            let updated = autoreleasepool { completeMetadata(for: track) }
            if updated != track { updates[track.id] = updated }
        }
        return updates
    }

    private func copySource(_ url: URL, to destination: URL) throws {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { source in
            do { try FileManager.default.copyItem(at: source, to: destination) }
            catch { copyError = error }
        }
        if let error = coordinationError ?? copyError { throw error }
    }
}
