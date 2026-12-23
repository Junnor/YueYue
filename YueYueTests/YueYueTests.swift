import AVFoundation
import XCTest
import UIKit
@testable import YueYue

@MainActor
final class YueYueTests: XCTestCase {
    // Create a quiet, short test recording, with no dependence on a music library.
    private func fixture(_ dir: URL, name: String, frames: Int = 44100, frequency: Double = 220) throws -> URL {
        let file = dir.appendingPathComponent(name + ".wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<frames {
            buffer.floatChannelData?[0][i] = Float(sin(Double(i) * frequency * 2 * .pi / 44100) * 0.0001)
        }
        let writer = try AVAudioFile(forWriting: file, settings: format.settings)
        try writer.write(from: buffer)
        return file
    }

    private func temporary() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func selectAllSongs(_ controller: MusicViewController, table: UITableView) throws {
        let strip = try XCTUnwrap(controller.tableView(table, viewForHeaderInSection: 0))
        let button = try XCTUnwrap(strip.subviews.compactMap { $0 as? UIButton }.first { $0.currentTitle == "全部歌曲" })
        button.sendActions(for: .touchUpInside)
        controller.view.layoutIfNeeded()
    }

    func testCopiesDuplicatesBadFileAndPersistence() async throws {
        let dir = try temporary()
        let library = Library(root: dir.appendingPathComponent("store"))
        let player = Player(library: library, useRemote: false)
        let a = try fixture(dir, name: "晚风")
        let b = dir.appendingPathComponent("改名.wav")
        try FileManager.default.copyItem(at: a, to: b)
        let bad = dir.appendingPathComponent("bad.mp3")
        try Data("invalid".utf8).write(to: bad)
        await player.importFiles([a, bad, b])
        XCTAssertEqual(player.tracks.count, 1)
        XCTAssertTrue(player.message?.contains("重复") == true)
        XCTAssertTrue(player.message?.contains("bad.mp3") == true)
        let song = try XCTUnwrap(player.current)
        XCTAssertEqual(song.title, "晚风")
        XCTAssertEqual(song.duration, 1, accuracy: 0.01)
        player.favorite(song)
        try FileManager.default.removeItem(at: a)
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.audio(song).path))
        let other = try fixture(dir, name: "晚风", frequency: 330)
        await player.importFiles([other])
        let reload = Player(library: library, useRemote: false)
        XCTAssertEqual(reload.tracks.count, 2)
        XCTAssertEqual(reload.tracks.last?.favorite, true)
        reload.delete(song)
        XCTAssertEqual(try library.read().count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.audio(song).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    func testProjectMusicAlongsidePhoneImports() async throws {
        let dir = try temporary()
        let music = dir.appendingPathComponent("Music")
        let album = music.appendingPathComponent("专辑 A")
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: true)
        let library = Library(root: dir.appendingPathComponent("store"), musicFolder: music)
        let local = try fixture(dir, name: "手机歌曲")
        let player = Player(library: library, useRemote: false)
        await player.importFiles([local])
        let imported = try XCTUnwrap(player.current)
        player.favorite(imported)
        let song = try fixture(album, name: "晚风", frames: 132300, frequency: 330)
        try FileManager.default.copyItem(at: local, to: music.appendingPathComponent("重复.wav"))
        try Data("skip".utf8).write(to: music.appendingPathComponent("说明.txt"))
        await player.loadBundledMusic()
        XCTAssertFalse(player.message?.contains("无法导入") == true)
        XCTAssertEqual(player.tracks.count, 2)
        let bundled = try XCTUnwrap(player.tracks.first { $0.bundled != nil })
        XCTAssertEqual(bundled.title, "晚风")
        XCTAssertEqual(library.audio(bundled).standardizedFileURL, song.standardizedFileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.root.appendingPathComponent(bundled.file).path))
        player.select(bundled, in: player.tracks)
        defer { player.pause() }
        for _ in 0..<35 {
            try await Task.sleep(for: .milliseconds(50))
            if player.position > 0.05 { break }
        }
        XCTAssertGreaterThan(player.position, 0.05)
        player.pause()
        player.favorite(bundled)
        // Copying the Music folder during an incremental build may rewrite timestamps.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: song.path)
        let next = Player(library: library, useRemote: false)
        await next.loadBundledMusic()
        XCTAssertEqual(next.tracks.count, 2)
        XCTAssertTrue(next.tracks.allSatisfy(\.favorite))
        XCTAssertEqual(next.queue, next.tracks.map(\.id))
        next.delete(try XCTUnwrap(next.tracks.first { $0.id == bundled.id }))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2000)], ofItemAtPath: song.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: song.path))
        let reopened = Player(library: library, useRemote: false)
        await reopened.loadBundledMusic()
        XCTAssertEqual(reopened.tracks.map(\.id), [imported.id])
    }

    func testProjectMusicReplacementAndRemoval() async throws {
        let dir = try temporary()
        let music = dir.appendingPathComponent("Music")
        try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
        let library = Library(root: dir.appendingPathComponent("store"), musicFolder: music)
        let song = try fixture(music, name: "同名")
        let original = Player(library: library, useRemote: false)
        await original.loadBundledMusic()
        let id = try XCTUnwrap(original.currentID)
        try FileManager.default.removeItem(at: song)
        _ = try fixture(music, name: "同名", frames: 88200)
        let changed = Player(library: library, useRemote: false)
        await changed.loadBundledMusic()
        XCTAssertNotEqual(changed.currentID, id)
        XCTAssertEqual(changed.tracks.count, 1)
        try FileManager.default.removeItem(at: song)
        let empty = Player(library: library, useRemote: false)
        await empty.loadBundledMusic()
        XCTAssertTrue(empty.tracks.isEmpty)
        XCTAssertNil(empty.currentID)
        XCTAssertTrue(empty.queue.isEmpty)
    }

    func testQueueSeekAndControls() async throws {
        let dir = try temporary()
        let player = Player(library: Library(root: dir.appendingPathComponent("store")), useRemote: false)
        let a = try fixture(dir, name: "海浪")
        let b = try fixture(dir, name: "月光", frequency: 440)
        await player.importFiles([a, b])
        defer { player.pause() }
        let first = try XCTUnwrap(player.current)
        player.seek(0.3)
        XCTAssertEqual(player.position, 0.3, accuracy: 0.02)
        XCTAssertFalse(player.playing)
        player.resume()
        XCTAssertTrue(player.playing)
        player.pause()
        XCTAssertEqual(player.position, 0.3, accuracy: 0.18)
        player.toggle()
        XCTAssertTrue(player.playing)
        player.step(1)
        XCTAssertNotEqual(player.currentID, first.id)
        player.step(-1)
        XCTAssertEqual(player.currentID, first.id)
        player.mode = .single
        player.step(1, automatic: true)
        XCTAssertEqual(player.currentID, first.id)
        player.mode = .shuffle
        player.step(1)
        XCTAssertNotEqual(player.currentID, first.id)
        player.step(-1)
        XCTAssertEqual(player.currentID, first.id)
        player.delete(first)
        XCTAssertNotEqual(player.currentID, first.id)
        XCTAssertFalse(player.playing)
        player.delete(try XCTUnwrap(player.current))
        XCTAssertNil(player.current)
        XCTAssertTrue(player.queue.isEmpty)
    }

    func testEmbeddedFLACArtworkAndExistingLibrary() async throws {
        let dir = try temporary()
        let music = dir.appendingPathComponent("Music")
        try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
        let url = music.appendingPathComponent("封面.flac")
        do {
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatFLAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1]
            let out = try AVAudioFile(forWriting: url, settings: settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: out.processingFormat, frameCapacity: 44100))
            buffer.frameLength = buffer.frameCapacity
            buffer.floatChannelData?[0].update(repeating: 0, count: Int(buffer.frameLength))
            try out.write(from: buffer)
        }

        // Insert a front-cover PICTURE block after STREAMINFO, preserving the last-block bit.
        var flac = try Data(contentsOf: url)
        XCTAssertEqual(flac.prefix(4), Data("fLaC".utf8))
        let png = try XCTUnwrap(UIImage(named: "Coast")?.pngData())
        func bytes(_ n: Int) -> Data { withUnsafeBytes(of: UInt32(n).bigEndian) { Data($0) } }
        var picture = bytes(3) + bytes(9) + Data("image/png".utf8)
        for field in [0, 1800, 900, 24, 0, png.count] { picture.append(bytes(field)) }
        picture.append(png)
        var header = bytes(picture.count)
        header[0] = 6 | (flac[4] & 0x80)
        flac[4] &= 0x7f
        flac.insert(contentsOf: header + picture, at: 42)
        try flac.write(to: url)

        let library = Library(root: dir.appendingPathComponent("store"), musicFolder: music)
        let first = Player(library: library, useRemote: false)
        await first.loadBundledMusic()
        let track = try XCTUnwrap(first.current)
        let cover = library.artwork(track)
        let image = try XCTUnwrap(UIImage(contentsOfFile: cover.path))
        XCTAssertEqual(image.size.width / image.size.height, 2, accuracy: 0.01)
        XCTAssertLessThanOrEqual(image.size.width, 900)
        first.favorite(track)
        try FileManager.default.removeItem(at: cover)
        let restored = Player(library: library, useRemote: false)
        await restored.loadBundledMusic()
        XCTAssertNotNil(UIImage(contentsOfFile: cover.path))
        XCTAssertEqual(restored.current?.id, track.id)
        XCTAssertTrue(restored.current?.favorite == true)
        let imported = Library(root: dir.appendingPathComponent("imports"), musicFolder: dir.appendingPathComponent("empty"))
        let manual = Player(library: imported, useRemote: false)
        await manual.importFiles([url])
        let copy = try XCTUnwrap(manual.current)
        XCTAssertNotNil(UIImage(contentsOfFile: imported.artwork(copy).path))
    }

    func testCommonFormats() async throws {
        let dir = try temporary()
        let player = Player(library: Library(root: dir.appendingPathComponent("store")), useRemote: false)
        // MPEG-1 Layer III, 128 kbps, 44.1 kHz. Empty side information represents silence.
        let mp3 = dir.appendingPathComponent("silence.mp3")
        let frame = Data([0xff, 0xfb, 0x90, 0x64]) + Data(count: 413)
        var data = Data()
        for _ in 0..<60 { data.append(frame) }
        try data.write(to: mp3)
        var inputs = [mp3]
        for (ext, codec) in [("m4a", kAudioFormatMPEG4AAC), ("flac", kAudioFormatFLAC)] {
            let url = dir.appendingPathComponent("silence." + ext)
            let settings: [String: Any] = [AVFormatIDKey: codec, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1]
            let out = try AVAudioFile(forWriting: url, settings: settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: out.processingFormat, frameCapacity: 66150))
            buffer.frameLength = buffer.frameCapacity
            buffer.floatChannelData?[0].update(repeating: 0, count: Int(buffer.frameLength))
            try out.write(from: buffer)
            inputs.append(url)
        }
        await player.importFiles(inputs)
        XCTAssertEqual(Set(player.tracks.map(\.format)), ["MP3", "M4A", "FLAC"], player.message ?? "")
        defer { player.pause() }
        for song in player.tracks {
            player.select(song, in: player.tracks)
            for _ in 0..<40 {
                try await Task.sleep(for: .milliseconds(50))
                if player.position > 0.05 { break }
            }
            XCTAssertEqual(player.currentID, song.id)
            XCTAssertGreaterThan(player.position, 0.05, song.format)
            player.pause()
        }
    }

    func testSharedSongKeepsBothFoldersAndOneLibraryEntry() async throws {
        let dir = try temporary()
        let music = dir.appendingPathComponent("Music")
        let original = music.appendingPathComponent("我喜欢的音乐")
        let list = music.appendingPathComponent("啦啦啦")
        for folder in [original, list] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let source = try fixture(original, name: "12 原曲", frames: 220500)
        let library = Library(root: dir.appendingPathComponent("store"), musicFolder: music)
        let player = Player(library: library, useRemote: false)
        await player.loadBundledMusic()
        let song = try XCTUnwrap(player.current)
        XCTAssertTrue(song.favorite)
        let extra = list.appendingPathComponent("01 原曲.wav")
        try FileManager.default.copyItem(at: source, to: extra)
        try FileManager.default.copyItem(at: source, to: list.appendingPathComponent("03 同一首.wav"))
        _ = try fixture(list, name: "02 新曲", frequency: 320)
        await player.loadBundledMusic()
        let shared = try XCTUnwrap(player.tracks.first { $0.id == song.id })
        XCTAssertEqual(player.tracks.count, 2)
        XCTAssertEqual(shared.folders, ["我喜欢的音乐", "啦啦啦"])
        XCTAssertTrue(shared.favorite)
        XCTAssertEqual(shared.source(in: "啦啦啦")?.path, "啦啦啦/01 原曲.wav")
        let controller = MusicViewController(player: player)
        let navigation = UINavigationController(rootViewController: controller)
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.view.layoutIfNeeded()
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        let tab = try XCTUnwrap(controller.tableView(table, viewForHeaderInSection: 0)?.subviews.compactMap { $0 as? UIButton }.first { $0.currentTitle == "合集" })
        XCTAssertTrue(tab.accessibilityTraits.contains(.selected))
        XCTAssertEqual(table.numberOfRows(inSection: 0), 2)
        controller.tableView(table, didSelectRowAt: IndexPath(row: 1, section: 0))
        let detail = try XCTUnwrap(navigation.topViewController as? MusicViewController)
        XCTAssertFalse(detail === controller)
        let songs = try XCTUnwrap(detail.view.subviews.compactMap { $0 as? UITableView }.first)
        XCTAssertEqual(songs.numberOfRows(inSection: 0), 2)
        detail.tableView(songs, didSelectRowAt: IndexPath(row: 0, section: 0))
        defer { player.pause() }
        XCTAssertEqual(player.currentID, shared.id)
        XCTAssertEqual(player.queue.count, 2)
        for _ in 0..<40 {
            if player.folderInfo["啦啦啦"]?.plays == 1 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(player.folderInfo["啦啦啦"]?.plays, 1)
        XCTAssertNil(player.folderInfo["我喜欢的音乐"])
        player.pause()
        try FileManager.default.removeItem(at: source)
        let reopened = Player(library: library, useRemote: false)
        await reopened.loadBundledMusic()
        let kept = try XCTUnwrap(reopened.tracks.first { $0.id == shared.id })
        XCTAssertEqual(kept.folders, ["啦啦啦"])
        XCTAssertTrue(kept.favorite)
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.audio(kept).path))
        XCTAssertEqual(reopened.tracks.count, 2)
    }

    func testCollectionTabsAndPersistentName() async throws {
        let dir = try temporary()
        let music = dir.appendingPathComponent("Music")
        let favorite = music.appendingPathComponent("我喜欢的音乐")
        let other = music.appendingPathComponent("合集/子目录")
        for path in [favorite, other] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        }
        _ = try fixture(favorite, name: "01 晚风", frames: 220500)
        _ = try fixture(favorite, name: "02 夜色", frequency: 310)
        _ = try fixture(other, name: "晴天", frequency: 380)
        _ = try fixture(music, name: "根目录", frequency: 490)
        let local = try fixture(dir, name: "手机导入", frequency: 520)
        let storage = Library(root: dir.appendingPathComponent("store"), musicFolder: music)
        let player = Player(library: storage, useRemote: false)
        defer { player.pause() }
        await player.loadBundledMusic()
        await player.importFiles([local])
        let phone = try XCTUnwrap(player.tracks.first { $0.bundled == nil })
        player.favorite(phone)
        let library = MusicViewController(player: player)
        let navigation = UINavigationController(rootViewController: library)
        library.view.frame = CGRect(x: 0, y: 0, width: 375, height: 812)
        library.view.layoutIfNeeded()
        let table = try XCTUnwrap(library.view.subviews.compactMap { $0 as? UITableView }.first)
        let buttons = try XCTUnwrap(library.tableView(table, viewForHeaderInSection: 0)?.subviews.compactMap { $0 as? UIButton })
        func tab(_ title: String) throws {
            let button = try XCTUnwrap(buttons.first { $0.currentTitle == title })
            button.sendActions(for: .touchUpInside)
            library.view.layoutIfNeeded()
        }
        XCTAssertEqual(buttons.first { $0.accessibilityTraits.contains(.selected) }?.currentTitle, "合集")
        XCTAssertEqual(table.numberOfRows(inSection: 0), 2)
        try tab("全部歌曲")
        XCTAssertEqual(table.numberOfRows(inSection: 0), 5)
        try tab("合集")
        XCTAssertEqual(table.numberOfRows(inSection: 0), 2)
        let first = IndexPath(row: 0, section: 0)
        XCTAssertNil(library.tableView(table, trailingSwipeActionsConfigurationForRowAt: first))
        library.tableView(table, didSelectRowAt: first)
        let detail = try XCTUnwrap(navigation.topViewController as? MusicViewController)
        XCTAssertFalse(detail === library)
        let songs = try XCTUnwrap(detail.view.subviews.compactMap { $0 as? UITableView }.first)
        XCTAssertEqual(songs.numberOfRows(inSection: 0), 3)
        detail.tableView(songs, didSelectRowAt: first)
        navigation.popViewController(animated: false)
        XCTAssertEqual(player.queue.count, 3)
        XCTAssertEqual(player.currentID, phone.id)
        XCTAssertEqual(player.queue.dropFirst().compactMap { id in player.tracks.first { $0.id == id }?.title },
                       ["01 晚风", "02 夜色"])
        for _ in 0..<40 {
            if player.folderInfo["我喜欢的音乐"]?.plays == 1 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(player.folderInfo["我喜欢的音乐"]?.plays, 1)
        player.pause()
        player.resume()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(player.folderInfo["我喜欢的音乐"]?.plays, 1)
        player.pause()
        XCTAssertEqual(buttons.compactMap(\.currentTitle), ["全部歌曲", "合集"])
        XCTAssertTrue(player.tracks.first(where: { $0.id == phone.id })?.favorite == true)
        try tab("全部歌曲")
        XCTAssertEqual(table.numberOfRows(inSection: 0), 5)
        player.renameFolder("我喜欢的音乐", to: "  我的歌单  ")
        player.renameFolder("合集", to: "我的歌单")
        player.renameFolder("合集", to: "   ")
        let restored = Player(library: storage, useRemote: false)
        XCTAssertEqual(restored.folderName("我喜欢的音乐"), "我的歌单")
        XCTAssertEqual(restored.folderName("合集"), "合集")
        XCTAssertEqual(restored.folderInfo["我喜欢的音乐"]?.plays, 1)
        XCTAssertEqual(restored.tracks.count, 5)
        XCTAssertTrue(FileManager.default.fileExists(atPath: favorite.path))
    }

    func testFavoriteMigrationAndManualUnlike() async throws {
        let dir = try temporary()
        let music = dir.appendingPathComponent("Music")
        let favorites = music.appendingPathComponent("我喜欢的音乐")
        let other = music.appendingPathComponent("原合集")
        for folder in [favorites, other] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let source = try fixture(other, name: "海浪")
        let library = Library(root: dir.appendingPathComponent("store"), musicFolder: music)
        let player = Player(library: library, useRemote: false)
        await player.loadBundledMusic()
        XCTAssertEqual(player.current?.favorite, false)
        let copy = favorites.appendingPathComponent("海浪.wav")
        try FileManager.default.copyItem(at: source, to: copy)
        await player.loadBundledMusic()
        var legacy = try XCTUnwrap(player.current)
        XCTAssertTrue(legacy.favorite)
        legacy.favorite = false
        legacy.favoriteFolderSeeded = nil
        try library.save([legacy])
        let upgraded = Player(library: library, useRemote: false)
        XCTAssertTrue(try XCTUnwrap(upgraded.current).favorite)
        XCTAssertTrue(try XCTUnwrap(library.read().first).favorite)
        upgraded.favorite(legacy)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 123456)], ofItemAtPath: copy.path)
        let reopened = Player(library: library, useRemote: false)
        await reopened.loadBundledMusic()
        let song = try XCTUnwrap(reopened.current)
        XCTAssertFalse(song.favorite)
        XCTAssertEqual(song.collections, ["原合集"])
        XCTAssertEqual(song.folders, ["原合集", "我喜欢的音乐"])
        XCTAssertEqual(reopened.tracks.count, 1)
    }

    func testLatestFavoriteFirstAfterRelikingAndReopening() async throws {
        let dir = try temporary()
        let music = dir.appendingPathComponent("Music")
        let folder = music.appendingPathComponent(Track.favoritesFolder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = try fixture(folder, name: "02 月光", frames: 220500)
        _ = try fixture(folder, name: "01 海浪", frequency: 330)
        _ = try fixture(music, name: "晚风", frequency: 440)
        let library = Library(root: dir.appendingPathComponent("store"), musicFolder: music)
        let player = Player(library: library, useRemote: false)
        await player.loadBundledMusic()
        let moon = try XCTUnwrap(player.tracks.first { $0.title == "02 月光" })
        let wind = try XCTUnwrap(player.tracks.first { $0.title == "晚风" })
        let originalIDs = player.tracks.map(\.id)
        player.favorite(moon)
        player.favorite(wind)
        player.favorite(moon)
        XCTAssertEqual(player.tracks.map(\.id), originalIDs)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 123456)], ofItemAtPath: file.path)
        let reopened = Player(library: library, useRemote: false)
        await reopened.loadBundledMusic()
        defer { reopened.pause() }
        let list = MusicViewController(player: reopened, folder: Track.favoritesFolder)
        let table = try XCTUnwrap(list.view.subviews.compactMap { $0 as? UITableView }.first)
        let first = IndexPath(row: 0, section: 0)
        list.tableView(table, didSelectRowAt: first)
        XCTAssertEqual(reopened.currentID, moon.id)
        XCTAssertEqual(reopened.queue.count, 3)
        reopened.step(1)
        XCTAssertEqual(reopened.currentID, wind.id)
        reopened.favorite(wind)
        reopened.favorite(wind)
        try await Task.sleep(for: .milliseconds(100))
        list.tableView(table, didSelectRowAt: first)
        XCTAssertEqual(reopened.currentID, wind.id)
        XCTAssertEqual(reopened.queue.first, wind.id)
    }

    func testToggleFavoriteKeepsRowsAndUpdatesFavorites() async throws {
        let dir = try temporary()
        let library = Library(root: dir.appendingPathComponent("store"), musicFolder: dir)
        let other = dir.appendingPathComponent("其他")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        _ = try fixture(other, name: "01 海浪")
        _ = try fixture(other, name: "02 月光", frequency: 440)
        let player = Player(library: library, useRemote: false)
        await player.loadBundledMusic()
        let song = try XCTUnwrap(player.tracks.first { $0.title == "01 海浪" })
        let list = MusicViewController(player: player, folder: "其他")
        let liked = MusicViewController(player: player, folder: "我喜欢的音乐")
        func table(_ controller: MusicViewController) throws -> UITableView {
            controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
            controller.view.layoutIfNeeded()
            let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
            table.layoutIfNeeded()
            return table
        }
        let songs = try table(list)
        let favorites = try table(liked)
        let path = IndexPath(row: 0, section: 0)
        let cell = try XCTUnwrap(songs.cellForRow(at: path))
        XCTAssertEqual(cell.selectionStyle, .none)
        func heart(_ row: UITableViewCell) throws -> UIView {
            try XCTUnwrap(row.contentView.subviews.first { $0.accessibilityIdentifier == "songFavoriteMark" })
        }
        let mark = try heart(cell)
        let subtitle = try XCTUnwrap(cell.contentView.subviews.compactMap { $0 as? UILabel }.last)
        let originalFrame = subtitle.frame
        XCTAssertTrue(mark.isHidden)
        songs.contentOffset.y = 60
        let offset = songs.contentOffset
        XCTAssertEqual(favorites.numberOfRows(inSection: 0), 0)
        for expected in [true, false] {
            player.favorite(song)
            try await Task.sleep(for: .milliseconds(100))
            songs.layoutIfNeeded()
            favorites.layoutIfNeeded()
            XCTAssertTrue(songs.cellForRow(at: path) === cell)
            cell.layoutIfNeeded()
            XCTAssertEqual(mark.isHidden, !expected)
            XCTAssertEqual(subtitle.frame.maxX, originalFrame.maxX)
            if expected {
                XCTAssertGreaterThan(subtitle.frame.minX, mark.frame.maxX)
                let likedRow = try XCTUnwrap(favorites.cellForRow(at: path))
                XCTAssertTrue(try heart(likedRow).isHidden)
            } else {
                XCTAssertEqual(subtitle.frame, originalFrame)
            }
            XCTAssertEqual(songs.contentOffset, offset)
            XCTAssertEqual(songs.numberOfRows(inSection: 0), 2)
            XCTAssertEqual(favorites.numberOfRows(inSection: 0), expected ? 1 : 0)
            let actions = list.tableView(songs, trailingSwipeActionsConfigurationForRowAt: path)
            XCTAssertEqual(actions?.actions.last?.title, expected ? "取消喜欢" : "喜欢")
            XCTAssertEqual(try library.read().first(where: { $0.id == song.id })?.favorite, expected)
        }
    }

    func testColdLaunchShowsSavedSongAndArtworkOnFirstLayout() async throws {
        let dir = try temporary()
        let library = Library(root: dir.appendingPathComponent("store"))
        let original = Player(library: library, useRemote: false)
        let first = try fixture(dir, name: "上次播放")
        let second = try fixture(dir, name: "列表第一首", frequency: 440)
        await original.importFiles([first, second])
        let saved = try XCTUnwrap(original.tracks.last)
        original.favorite(saved)
        original.select(saved, in: original.tracks)
        original.pause()
        original.seek(0.3)
        let data = try XCTUnwrap(UIImage(named: "RecordLogo")?.pngData())
        try data.write(to: library.artwork(saved))

        let cold = Library(root: library.root)
        let player = Player(library: cold, useRemote: false)
        let home = MusicViewController(player: player)
        home.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        home.view.layoutIfNeeded()
        XCTAssertEqual(player.currentID, saved.id)
        let mini = try XCTUnwrap(home.view.subviews.compactMap { $0 as? MiniPlayer }.first)
        let table = try XCTUnwrap(home.view.subviews.compactMap { $0 as? UITableView }.first)
        let cell = home.tableView(table, cellForRowAt: IndexPath(row: 0, section: 0))
        let art = try XCTUnwrap(cell.contentView.subviews.compactMap { $0 as? CoverView }.first)
        let image = try XCTUnwrap(art.image)
        XCTAssertTrue(mini.vinyl.cover.image === image)
        player.restorePlayback()
        XCTAssertFalse(player.playing)
        XCTAssertEqual(player.position, 0.3, accuracy: 0.05)
        let large = CoverView()
        large.show(saved, library: cold, pixelSize: 700)
        XCTAssertTrue(large.image === image)
        large.clearCover()
        large.usesCoastFallback = false
        large.show(try XCTUnwrap(player.tracks.first), library: cold)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertNil(large.image)
        XCTAssertTrue(art.image === image)
    }

    func testCellsOnlyShowSongArtwork() async throws {
        let dir = try temporary()
        let player = Player(library: Library(root: dir.appendingPathComponent("store")), useRemote: false)
        let first = try fixture(dir, name: "有封面")
        let second = try fixture(dir, name: "无封面", frequency: 440)
        await player.importFiles([first, second])
        let withArt = try XCTUnwrap(player.tracks.first { $0.title == "有封面" })
        let missing = try XCTUnwrap(player.tracks.first { $0.title == "无封面" })
        let data = try XCTUnwrap(UIImage(named: "RecordLogo")?.pngData())
        try data.write(to: player.library.artwork(withArt))
        let list = MusicViewController(player: player)
        let table = try XCTUnwrap(list.view.subviews.compactMap { $0 as? UITableView }.first)
        try selectAllSongs(list, table: table)
        func cover(at row: Int) throws -> CoverView {
            let cell = list.tableView(table, cellForRowAt: IndexPath(row: row, section: 0))
            return try XCTUnwrap(cell.contentView.subviews.compactMap { $0 as? CoverView }.first)
        }
        let row = try XCTUnwrap(player.tracks.firstIndex(of: withArt))
        let art = try cover(at: row)
        let displayed = try XCTUnwrap(art.image)
        XCTAssertTrue(try cover(at: row).image === displayed)
        art.show(missing, library: player.library)
        XCTAssertNil(art.image)
        let tabs = try XCTUnwrap(list.tableView(table, viewForHeaderInSection: 0))
        let button = try XCTUnwrap(tabs.subviews.compactMap { $0 as? UIButton }.first { $0.currentTitle == "合集" })
        button.sendActions(for: .touchUpInside)
        let emptyFolder = try cover(at: 0)
        XCTAssertNil(emptyFolder.image)
        emptyFolder.show(missing, library: player.library)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(art.image)
        XCTAssertNil(emptyFolder.image)
    }

    func testMiniPlayerDiscMatchesBarAndOpensFromLeftEdge() throws {
        let player = Player(library: Library(root: try temporary()), useRemote: false)
        let song = Track(id: "ab", file: "test.wav", title: "晚风", artist: "歌手", duration: 120)
        let host = UIView()
        let mini = MiniPlayer()
        host.addSubview(mini)
        mini.show(song, player: player)
        for width: CGFloat in [320, 390, 430] {
            host.frame = CGRect(x: 0, y: 0, width: width, height: 844)
            mini.frame = MiniPlayer.barFrame(in: host)
            mini.layoutIfNeeded()
            XCTAssertEqual(mini.frame, CGRect(x: 16, y: 763, width: width - 32, height: 48))
            let disc = mini.vinyl.convert(mini.vinyl.bounds, to: mini)
            XCTAssertEqual(disc, CGRect(x: 0, y: 0, width: 48, height: 48))
            XCTAssertTrue(mini.hitTest(CGPoint(x: 24, y: 24), with: nil) === mini.open)
            let title = try XCTUnwrap(mini.open.subviews.compactMap { $0 as? UILabel }.first)
            XCTAssertEqual(title.text, "晚风 - 歌手")
            XCTAssertEqual(title.frame.midY, mini.bounds.midY)
            XCTAssertGreaterThan(title.frame.minX, disc.maxX)
            XCTAssertLessThanOrEqual(title.frame.maxX, mini.play.frame.minX)
            XCTAssertEqual(mini.play.frame.maxX, mini.nextButton.frame.minX)
            XCTAssertEqual(mini.play.frame.midY, mini.bounds.midY)
            XCTAssertEqual(mini.nextButton.frame.midY, mini.bounds.midY)
        }
    }

    func testListStopsAtMiniPlayerCenterAndClearsLastSong() throws {
        let library = Library(root: try temporary())
        let player = Player(library: library, useRemote: false)
        let home = MusicViewController(player: player)
        home.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        home.view.layoutIfNeeded()
        let empty = try XCTUnwrap(home.view.subviews.compactMap { $0 as? UITableView }.first)
        XCTAssertEqual(empty.frame.maxY, home.view.safeAreaLayoutGuide.layoutFrame.maxY)

        let tracks = (0..<30).map { Track(id: String($0), file: "\($0).wav", title: "歌曲\($0)",
                                         artist: "歌手", duration: 120, favorite: true) }
        try library.save(tracks)
        let loaded = Player(library: library, useRemote: false)
        let allSongs = MusicViewController(player: loaded)
        for list in [allSongs, MusicViewController(player: loaded, folder: Track.favoritesFolder),
                     MusicViewController(player: loaded, searching: true)] {
            list.view.frame = home.view.frame
            list.view.layoutIfNeeded()
            let table = try XCTUnwrap(list.view.subviews.compactMap { $0 as? UITableView }.first)
            let mini = try XCTUnwrap(list.view.subviews.compactMap { $0 as? MiniPlayer }.first)
            if list === allSongs { try selectAllSongs(list, table: table) }
            XCTAssertEqual(table.numberOfRows(inSection: 0), tracks.count)
            XCTAssertTrue(table.clipsToBounds)
            XCTAssertEqual(table.frame.maxY, mini.frame.midY, accuracy: 0.5)
            table.layoutIfNeeded()
            table.contentOffset.y = table.contentSize.height + table.contentInset.bottom - table.bounds.height
            let last = table.rectForRow(at: IndexPath(row: tracks.count - 1, section: 0))
            XCTAssertLessThanOrEqual(table.convert(last, to: list.view).maxY, mini.frame.minY)
        }
    }

    func testMiniDiscRotatesAfterCollapseAndResumesFromPause() async throws {
        let dir = try temporary()
        let player = Player(library: Library(root: dir.appendingPathComponent("store")), useRemote: false)
        let song = try fixture(dir, name: "迷你唱片", frames: 441000)
        await player.importFiles([song])
        player.resume()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let home = MusicViewController(player: player)
        window.rootViewController = home
        window.isHidden = false
        defer { player.pause(); window.isHidden = true }
        let mini = try XCTUnwrap(home.view.subviews.compactMap { $0 as? MiniPlayer }.first)
        let layer = try XCTUnwrap(mini.vinyl.cover.superview?.layer)
        func angle(_ layer: CALayer) -> CGFloat {
            let t = (layer.presentation() ?? layer).affineTransform()
            return atan2(t.b, t.a)
        }
        try await Task.sleep(for: .milliseconds(450))
        if UIAccessibility.isReduceMotionEnabled {
            XCTAssertNil(layer.animation(forKey: "spin"))
            return
        }
        XCTAssertGreaterThan(angle(layer), 0.04)
        mini.open.sendActions(for: .touchUpInside)
        try await Task.sleep(for: .milliseconds(600))
        let playback = try XCTUnwrap(home.presentedViewController as? PlaybackViewController)
        let large = try XCTUnwrap(playback.view.subviews.compactMap { $0 as? VinylView }.first)
        let largeLayer = try XCTUnwrap(large.cover.superview?.layer)
        XCTAssertEqual(angle(layer), angle(largeLayer), accuracy: 0.08)
        let close = try XCTUnwrap(playback.view.subviews.flatMap { $0.subviews }.compactMap { $0 as? UIButton }
            .first { $0.accessibilityLabel == "收起" })
        close.sendActions(for: .touchUpInside)
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertEqual(mini.vinyl.alpha, 1)
        let before = angle(layer)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertGreaterThan(angle(layer), before + 0.04)
        mini.play.sendActions(for: .touchUpInside)
        try await Task.sleep(for: .milliseconds(150))
        let paused = angle(layer)
        XCTAssertNil(layer.animation(forKey: "spin"))
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(angle(layer), paused, accuracy: 0.001)
        mini.play.sendActions(for: .touchUpInside)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertGreaterThan(angle(layer), paused + 0.04)
    }

    func testVinylRotatesOnlyDuringPlayback() async throws {
        let dir = try temporary()
        let player = Player(library: Library(root: dir.appendingPathComponent("store")), useRemote: false)
        let song = try fixture(dir, name: "唱片", frames: 441000)
        await player.importFiles([song])
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let playback = PlaybackViewController(player: player)
        window.rootViewController = playback
        window.isHidden = false
        defer { player.pause(); window.isHidden = true }
        try await Task.sleep(for: .milliseconds(550))
        let disc = try XCTUnwrap(playback.view.subviews.flatMap { $0.subviews }.first { view in
            view.subviews.contains { $0 is CoverView }
        })
        func angle() -> CGFloat {
            let transform = disc.layer.presentation()?.affineTransform() ?? disc.transform
            return atan2(transform.b, transform.a)
        }
        XCTAssertNil(disc.layer.animation(forKey: "spin"))
        player.resume()
        try await Task.sleep(for: .milliseconds(350))
        if UIAccessibility.isReduceMotionEnabled {
            XCTAssertNil(disc.layer.animation(forKey: "spin"))
            return
        }
        let start = angle()
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertGreaterThan(angle(), start + 0.04)
        player.pause()
        try await Task.sleep(for: .milliseconds(100))
        let paused = angle()
        XCTAssertNil(disc.layer.animation(forKey: "spin"))
        XCTAssertGreaterThan(paused, start)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(angle(), paused, accuracy: 0.001)
        player.resume()
        try await Task.sleep(for: .milliseconds(350))
        let spin = try XCTUnwrap(disc.layer.animation(forKey: "spin") as? CABasicAnimation)
        XCTAssertEqual(try XCTUnwrap(spin.fromValue as? NSNumber).doubleValue, Double(paused), accuracy: 0.001)
        XCTAssertGreaterThan(angle(), paused + 0.04)
    }

    func testNextKeepsLibraryAndQueueCells() async throws {
        let dir = try temporary()
        let player = Player(library: Library(root: dir.appendingPathComponent("store")), useRemote: false)
        let first = try fixture(dir, name: "海浪", frames: 220500)
        let second = try fixture(dir, name: "月光", frames: 220500, frequency: 440)
        await player.importFiles([first, second])
        let track = try XCTUnwrap(player.tracks.first)
        let data = try XCTUnwrap(UIImage(named: "RecordLogo")?.pngData())
        try data.write(to: player.library.artwork(track))
        player.resume()
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let library = MusicViewController(player: player)
        let table = try XCTUnwrap(library.view.subviews.compactMap { $0 as? UITableView }.first)
        try selectAllSongs(library, table: table)
        window.rootViewController = library
        window.isHidden = false
        defer { player.pause(); window.isHidden = true }
        let playback = PlaybackViewController(player: player)
        playback.modalPresentationStyle = .overFullScreen
        await withCheckedContinuation { done in
            library.present(playback, animated: false) { done.resume() }
        }
        let queueButton = try XCTUnwrap(playback.view.subviews.flatMap { $0.subviews }.compactMap { $0 as? UIButton }
            .first { $0.accessibilityLabel == "播放列表" })
        queueButton.sendActions(for: .touchUpInside)
        try await Task.sleep(for: .milliseconds(600))
        let navigation = try XCTUnwrap(playback.presentedViewController as? UINavigationController)
        let queue = try XCTUnwrap(navigation.topViewController as? UITableViewController)
        let row = IndexPath(row: 0, section: 0)
        let cell = try XCTUnwrap(table.cellForRow(at: row))
        let cover = try XCTUnwrap(cell.contentView.subviews.compactMap { $0 as? CoverView }.first)
        let image = try XCTUnwrap(cover.image)
        XCTAssertFalse(cell.contentView.subviews.contains { $0 is UIButton })
        let actions = library.tableView(table, trailingSwipeActionsConfigurationForRowAt: row)
        XCTAssertEqual(actions?.actions.map(\.title), ["删除", "喜欢"])
        XCTAssertEqual(actions?.performsFirstActionWithFullSwipe, false)
        let queuedCell = try XCTUnwrap(queue.tableView.cellForRow(at: row))
        let offset = table.contentOffset
        let before = player.currentID
        player.step(1)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertNotEqual(player.currentID, before)
        XCTAssertEqual(table.contentOffset, offset)
        XCTAssertTrue(table.cellForRow(at: row) === cell)
        XCTAssertTrue(cover.image === image)
        XCTAssertTrue(queue.tableView.cellForRow(at: row) === queuedCell)
        let next = try XCTUnwrap(queue.tableView.cellForRow(at: IndexPath(row: 1, section: 0)))
        XCTAssertEqual((next.contentConfiguration as? UIListContentConfiguration)?.textProperties.color, .coral)
    }

    func testSharedSongSwitchesQueueWithoutRestarting() async throws {
        let dir = try temporary()
        let music = dir.appendingPathComponent("Music")
        let a = music.appendingPathComponent("A")
        let b = music.appendingPathComponent("B")
        for folder in [a, b] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let sharedFile = try fixture(a, name: "01 共用", frames: 220500)
        _ = try fixture(a, name: "02 甲", frames: 220500, frequency: 330)
        _ = try fixture(b, name: "01 乙", frames: 220500, frequency: 440)
        try FileManager.default.copyItem(at: sharedFile, to: b.appendingPathComponent("02 共用.wav"))
        let player = Player(library: Library(root: dir.appendingPathComponent("store"), musicFolder: music), useRemote: false)
        await player.loadBundledMusic()
        defer { player.pause() }
        let shared = try XCTUnwrap(player.tracks.first { $0.folders.count == 2 })
        let onlyA = try XCTUnwrap(player.tracks.first { $0.folders == ["A"] })
        let onlyB = try XCTUnwrap(player.tracks.first { $0.folders == ["B"] })
        func tap(_ folder: String?, row: Int) throws {
            let controller = MusicViewController(player: player, folder: folder)
            let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
            if folder == nil { try selectAllSongs(controller, table: table) }
            controller.tableView(table, didSelectRowAt: IndexPath(row: row, section: 0))
        }

        player.mode = .shuffle
        try tap("B", row: 0)
        player.step(1)
        XCTAssertEqual(player.currentID, shared.id)
        player.seek(1.5)
        try tap("A", row: 0)
        XCTAssertEqual(player.queueFolder, "A")
        XCTAssertEqual(player.mode, .shuffle)
        XCTAssertEqual(player.queue, [shared.id, onlyA.id])
        XCTAssertEqual(player.position, 1.5, accuracy: 0.05)
        player.step(-1)
        XCTAssertEqual(player.currentID, onlyA.id)
        player.step(1, automatic: true)
        XCTAssertEqual(player.currentID, shared.id)

        player.pause()
        player.seek(2)
        try tap("B", row: 1)
        XCTAssertEqual(player.queueFolder, "B")
        XCTAssertEqual(player.mode, .shuffle)
        XCTAssertEqual(player.queue, [onlyB.id, shared.id])
        XCTAssertTrue(player.playing)
        XCTAssertEqual(player.position, 2, accuracy: 0.05)
        player.mode = .single
        player.step(1, automatic: true)
        XCTAssertEqual(player.currentID, shared.id)
        player.mode = .loop
        player.step(1, automatic: true)
        XCTAssertEqual(player.currentID, onlyB.id)
        player.mode = .sequential
        player.step(1, automatic: true)
        XCTAssertEqual(player.currentID, shared.id)
        player.step(1, automatic: true)
        XCTAssertFalse(player.playing)

        player.resume()
        try tap(nil, row: try XCTUnwrap(player.tracks.firstIndex { $0.id == shared.id }))
        XCTAssertNil(player.queueFolder)
        XCTAssertEqual(player.mode, .sequential)
        XCTAssertEqual(player.queue, player.tracks.map(\.id))
    }

    func testRestoresLastSongQueueAndGlobalModeWithoutAutoplay() async throws {
        let dir = try temporary()
        let music = dir.appendingPathComponent("Music")
        let folder = music.appendingPathComponent("A")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for n in 1...3 {
            _ = try fixture(folder, name: "曲目\(n)", frames: 220500, frequency: Double(n * 220))
        }
        _ = try fixture(music, name: "其他", frequency: 880)
        let library = Library(root: dir.appendingPathComponent("store"), musicFolder: music)
        let player = Player(library: library, useRemote: false)
        await player.loadBundledMusic()
        let songs = player.tracks.filter { $0.folders.contains("A") }
        let first = try XCTUnwrap(songs.first)
        player.mode = .shuffle
        player.select(first, in: songs, folder: "A")
        player.step(1)
        let lastID = try XCTUnwrap(player.currentID)
        player.seek(1.5)
        XCTAssertTrue(player.playing)
        player.savePlayback()
        let restored = Player(library: library, useRemote: false)
        await restored.loadBundledMusic()
        restored.restorePlayback()
        player.pause()
        XCTAssertEqual(restored.mode, .shuffle)
        XCTAssertEqual(restored.queueFolder, "A")
        XCTAssertEqual(restored.queue, songs.map(\.id))
        XCTAssertEqual(restored.currentID, lastID)
        XCTAssertEqual(restored.position, 1.5, accuracy: 0.2)
        XCTAssertFalse(restored.playing)
        restored.toggle()
        XCTAssertTrue(restored.playing)
        XCTAssertEqual(restored.position, 1.5, accuracy: 0.2)
        restored.step(1)
        XCTAssertEqual(Set([first.id, lastID, try XCTUnwrap(restored.currentID)]), Set(songs.map(\.id)))
        restored.step(-1)
        XCTAssertEqual(restored.currentID, lastID)
        restored.mode = .single
        restored.pause()
        restored.seek(2)
        let paused = Player(library: library, useRemote: false)
        await paused.loadBundledMusic()
        paused.restorePlayback()
        XCTAssertFalse(paused.playing)
        XCTAssertEqual(paused.currentID, lastID)
        XCTAssertEqual(paused.position, 2, accuracy: 0.05)
        XCTAssertEqual(paused.mode, .single)
        paused.delete(try XCTUnwrap(paused.current))
        let missing = Player(library: library, useRemote: false)
        missing.restorePlayback()
        XCTAssertEqual(missing.mode, .single)
        XCTAssertFalse(missing.playing)
        XCTAssertNotEqual(missing.currentID, lastID)
    }

    func testDeletingLastFolderSongDoesNotSwitchToLibrary() async throws {
        let dir = try temporary()
        let player = Player(library: Library(root: dir.appendingPathComponent("store")), useRemote: false)
        let first = try fixture(dir, name: "收藏")
        let other = try fixture(dir, name: "其他", frequency: 440)
        await player.importFiles([first, other])
        let song = try XCTUnwrap(player.current)
        player.favorite(song)
        let list = MusicViewController(player: player, folder: Track.favoritesFolder)
        let table = try XCTUnwrap(list.view.subviews.compactMap { $0 as? UITableView }.first)
        let strip = try XCTUnwrap(list.tableView(table, viewForHeaderInSection: 0))
        let play = try XCTUnwrap(strip.subviews.compactMap { $0 as? UIButton }.first { $0.accessibilityLabel == "播放全部" })
        play.sendActions(for: .touchUpInside)
        XCTAssertEqual(player.queue, [song.id])
        player.delete(song)
        XCTAssertEqual(player.tracks.count, 1)
        XCTAssertTrue(player.queue.isEmpty)
        XCTAssertNil(player.currentID)
        XCTAssertFalse(player.playing)
    }

    func testSequentialEndAndLoop() async throws {
        let dir = try temporary()
        let player = Player(library: Library(root: dir.appendingPathComponent("store")), useRemote: false)
        let last = try fixture(dir, name: "终曲", frames: 13230)
        let first = try fixture(dir, name: "序曲", frames: 13230, frequency: 330)
        await player.importFiles([last, first])
        defer { player.pause() }
        player.mode = .sequential
        player.resume()
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(50))
            if !player.playing { break }
        }
        XCTAssertEqual(player.current?.title, "终曲")
        XCTAssertFalse(player.playing)
        XCTAssertEqual(player.position, 0, accuracy: 0.02)
        player.mode = .loop
        player.step(1, automatic: true)
        XCTAssertEqual(player.current?.title, "序曲")
        XCTAssertTrue(player.playing)
    }

    func testShuffleRoundAndPrevious() async throws {
        let dir = try temporary()
        let player = Player(library: Library(root: dir.appendingPathComponent("store")), useRemote: false)
        let files = try (1...4).map { try fixture(dir, name: "第\($0)首", frequency: Double(220 * $0)) }
        await player.importFiles(files)
        defer { player.pause() }
        let order = player.queue
        player.mode = .shuffle
        var heard = [try XCTUnwrap(player.currentID)]
        for _ in 1..<order.count {
            player.step(1, automatic: true)
            heard.append(try XCTUnwrap(player.currentID))
        }
        XCTAssertEqual(Set(heard), Set(order))
        XCTAssertEqual(player.queue, order)
        player.step(-1)
        XCTAssertEqual(player.currentID, heard[2])
        player.step(1)
        XCTAssertEqual(player.currentID, heard[3])
        player.step(1)
        XCTAssertNotEqual(player.currentID, heard[3])
        player.mode = .sequential
        player.select(player.tracks[0], in: player.tracks)
        player.step(1)
        XCTAssertEqual(player.currentID, order[1])
    }

    func testTrackEndAdvances() async throws {
        let dir = try temporary()
        let player = Player(library: Library(root: dir.appendingPathComponent("store")), useRemote: false)
        let long = try fixture(dir, name: "海浪", frames: 220500)
        let short = try fixture(dir, name: "月光", frames: 11025)
        await player.importFiles([long, short])
        defer { player.pause() }
        XCTAssertEqual(player.current?.title, "月光")
        player.resume()
        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(100))
            if player.current?.title == "海浪" { break }
        }
        XCTAssertEqual(player.current?.title, "海浪")
        XCTAssertTrue(player.playing)
    }
}
