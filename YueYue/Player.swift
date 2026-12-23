import AVFoundation
import MediaPlayer
import UIKit
import Combine

enum PlayMode: String, CaseIterable {
    case sequential = "顺序播放", shuffle = "随机播放", loop = "列表循环", single = "单曲循环"
    var icon: String {
        switch self {
        case .sequential: return "arrow.right"
        case .loop: return "repeat"
        case .single: return "repeat.1"
        case .shuffle: return "shuffle"
        }
    }
}

@MainActor
final class Player: NSObject, ObservableObject, AVAudioPlayerDelegate {
    let library: Library
    @Published private(set) var folderInfo: [String: FolderInfo] = [:]
    private var folderLoadFailed = false
    private(set) var queueFolder: String?
    private weak var countedAudio: AVAudioPlayer?
    @Published private(set) var tracks: [Track] = []
    @Published private(set) var currentID: String?
    @Published private(set) var playing = false
    @Published private(set) var position = 0.0
    @Published private(set) var importing = false
    @Published private(set) var queue: [String] = []
    @Published var mode: PlayMode {
        didSet {
            if mode != oldValue {
                history.removeAll()
                shuffleRemaining.removeAll()
                do {
                    try FileManager.default.createDirectory(at: library.root, withIntermediateDirectories: true)
                    try mode.rawValue.write(to: library.root.appendingPathComponent("PlayMode.txt"), atomically: true, encoding: .utf8)
                } catch { message = "无法保存播放模式，请检查剩余空间。" }
                savePlayback()
            }
        }
    }
    @Published var message: String?
    private var audio: AVAudioPlayer?
    private var timer: Timer?
    private let sessionQueue = DispatchQueue(label: "YueYue.audioSession", qos: .userInitiated)
    private var request = UUID()
    private var pending: [(url: URL, bundled: BundledSong?)] = []
    private var hiddenBundled: [Track] = []
    private var interrupted = false
    private var loadFailed = false
    private var history: [String] = []
    private var shuffleRemaining: [String] = []
    var current: Track? { tracks.first { $0.id == currentID } }

    private struct PlaybackState: Codable {
        let id: String
        let seconds: Double
        let folder: String?
        let queue: [String]
        let history: [String]
        let remaining: [String]
    }

    private var playbackFile: URL { library.root.appendingPathComponent("Playback.json") }
    private var launchPlayback: PlaybackState?
    private var lastSavedPosition = 0.0

    func savePlayback() {
        guard let audio, let id = currentID, queue.contains(id) else { return }
        let state = PlaybackState(id: id, seconds: audio.currentTime,
                                  folder: queueFolder, queue: queue, history: history, remaining: shuffleRemaining)
        lastSavedPosition = state.seconds
        do { try JSONEncoder().encode(state).write(to: playbackFile, options: .atomic) }
        catch { message = "无法保存播放进度，请检查剩余空间。" }
    }

    // Restore only after scanning the bundle. A tap during the scan takes priority.
    func restorePlayback() {
        defer { launchPlayback = nil }
        guard !loadFailed, audio == nil, let state = launchPlayback else { return }
        let available = Set(tracks.filter { song in
            state.folder.map { song.collections.contains($0) } ?? true
        }.map(\.id))
        let ids = state.queue.filter(available.contains)
        guard ids.contains(state.id), let song = tracks.first(where: { $0.id == state.id }),
              let restored = try? AVAudioPlayer(contentsOf: library.audio(song)) else { return }
        queueFolder = state.folder
        queue = ids
        if mode == .shuffle {
            let inQueue = Set(ids)
            history = state.history.filter(inQueue.contains)
            shuffleRemaining = state.remaining.filter(inQueue.contains)
        }
        currentID = song.id
        restored.delegate = self
        restored.currentTime = min(max(0, state.seconds), max(0, restored.duration - 0.01))
        audio = restored
        position = restored.currentTime
        lastSavedPosition = position
        if position > 0 { countedAudio = restored }
        updateNowPlaying()
    }

    init(library: Library = Library(), useRemote: Bool = true) {
        self.library = library
        let savedMode = try? String(contentsOf: library.root.appendingPathComponent("PlayMode.txt"), encoding: .utf8)
        mode = savedMode.flatMap(PlayMode.init(rawValue:)) ?? .loop
        super.init()
        do {
            let saved = try library.read()
            hiddenBundled = saved.filter { $0.hidden == true }
            tracks = saved.filter { $0.hidden != true }
            var migrated = tracks
            for i in migrated.indices { migrated[i].seedFavorite() }
            if migrated != tracks {
                tracks = migrated
                do { try library.save(tracks + hiddenBundled) }
                catch { message = "无法保存喜欢状态，请检查剩余空间。" }
            }
        } catch {
            loadFailed = true
            message = "无法读取曲库，已暂停导入以保护原有歌曲。请重新打开\(YueYueApp.displayName)。"
        }
        queue = tracks.map(\.id)
        // Use the saved cover on the very first frame, before the bundle scan finishes.
        if let data = try? Data(contentsOf: playbackFile) {
            launchPlayback = try? JSONDecoder().decode(PlaybackState.self, from: data)
        }
        currentID = launchPlayback.flatMap { queue.contains($0.id) ? $0.id : nil } ?? queue.first
        do { folderInfo = try library.readFolders() }
        catch {
            folderLoadFailed = true
            message = "无法读取合集信息，请重新打开\(YueYueApp.displayName)。"
        }
        if useRemote { setupControls() }
    }

    // Reconcile only the read-only project folder. Files imported on the phone stay local.
    func loadBundledMusic() async {
        guard !loadFailed else { return }
        let files = library.bundledSongs()
        let available = Set(files)
        let saved = tracks + hiddenBundled
        let kept = saved.compactMap { old -> Track? in
            var track = old
            var remaining = old.sources.filter(available.contains)
            if old.bundled != nil {
                guard !remaining.isEmpty else { return nil }
                track.bundled = remaining.removeFirst()
            }
            track.additionalSources = remaining.isEmpty ? nil : remaining
            return track
        }
        if kept != saved {
            do { try library.save(kept) }
            catch { message = "无法更新内置歌曲列表。"; return }
            hiddenBundled = kept.filter { $0.hidden == true }
            tracks = kept.filter { $0.hidden != true }
            queue = tracks.map(\.id)
            if !queue.contains(where: { $0 == currentID }) { currentID = queue.first }
        }
        let known = Set(kept.flatMap(\.sources))
        for file in files where !known.contains(file) {
            pending.append((library.musicFolder.appendingPathComponent(file.path), file))
        }
        // Rebuilding can change every timestamp. Preserve preferences by content ID.
        let previous = saved.filter { $0.bundled != nil }
        await processImports(previous: Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }))
        // Unchanged tracks bypass prepare(), including those indexed before FLAC artwork support.
        let updates = await library.restoreMetadata(for: kept)
        if !updates.isEmpty {
            // Keep any favorite or deletion changes made while the files were being read.
            var next = tracks
            for i in next.indices {
                guard let info = updates[next[i].id] else { continue }
                next[i].title = info.title
                next[i].artist = info.artist
                next[i].album = info.album
            }
            do { try library.save(next + hiddenBundled); tracks = next }
            catch { message = "无法保存歌曲信息，请检查剩余空间。" }
        }
        if playing { updateNowPlaying() }
    }

    func importFiles(_ urls: [URL]) async {
        guard !loadFailed else { return }
        pending += urls.map { ($0, nil) }
        await processImports()
    }

    private func processImports(previous: [String: Track] = [:]) async {
        guard !importing, !pending.isEmpty else { return }
        importing = true
        defer { importing = false }
        var added = 0, duplicates = 0
        var manual = false
        var failed: [String] = []
        while !pending.isEmpty {
            let (url, bundled) = pending.removeFirst()
            if bundled == nil { manual = true }
            do {
                var ids = Set(tracks.map(\.id))
                if bundled != nil { ids.formUnion(hiddenBundled.map(\.id)) }
                var track: Track
                switch try await library.prepare(url, bundled: bundled, excluding: ids) {
                case .duplicate(let id):
                    if let bundled {
                        try attach(bundled, to: id)
                    } else {
                        duplicates += 1
                    }
                    continue
                case .song(let prepared):
                    track = prepared
                }
                if bundled != nil, let old = previous[track.id] {
                    track.favorite = old.favorite
                    track.favoriteOrder = old.favoriteOrder
                    track.favoriteFolderSeeded = old.favoriteFolderSeeded
                    if old.hidden == true {
                        track.hidden = true
                        try library.save(tracks + hiddenBundled + [track])
                        hiddenBundled.append(track)
                        continue
                    }
                }
                track.seedFavorite()
                let next = [track] + tracks
                do { try library.save(next + hiddenBundled) }
                catch {
                    if bundled == nil { try? FileManager.default.removeItem(at: library.audio(track)) }
                    try? FileManager.default.removeItem(at: library.artwork(track))
                    throw error
                }
                if queueFolder == nil && queue == tracks.map(\.id) {
                    queue.insert(track.id, at: 0)
                    if audio == nil && (currentID == nil || currentID != launchPlayback?.id) { currentID = track.id }
                }
                tracks = next
                added += 1
            } catch { failed.append(url.lastPathComponent) }
        }
        guard manual || !failed.isEmpty else { return }
        var parts = ["已导入 \(added) 首"]
        if duplicates > 0 { parts.append("跳过 \(duplicates) 首重复歌曲") }
        if !failed.isEmpty {
            parts.append("\(failed.count) 首无法导入\n" + failed.prefix(3).joined(separator: "、") + "\n请检查文件、格式和可用空间")
        }
        message = parts.joined(separator: " · ")
    }

    private func attach(_ file: BundledSong, to id: String) throws {
        var visible = tracks
        var hidden = hiddenBundled
        if let i = visible.firstIndex(where: { $0.id == id }) {
            visible[i].additionalSources = (visible[i].additionalSources ?? []) + [file]
            visible[i].seedFavorite()
        } else if let i = hidden.firstIndex(where: { $0.id == id }) {
            hidden[i].additionalSources = (hidden[i].additionalSources ?? []) + [file]
        } else { return }
        try library.save(visible + hidden)
        if visible != tracks { tracks = visible }
        hiddenBundled = hidden
    }

    func folderName(_ key: String) -> String { folderInfo[key]?.name ?? key }

    func renameFolder(_ key: String, to text: String) {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { message = "文件夹名称不能为空"; return }
        let others = Set(tracks.flatMap(\.folders)).union([Track.favoritesFolder]).subtracting([key])
        guard !others.contains(where: { folderName($0).localizedCaseInsensitiveCompare(name) == .orderedSame }) else {
            message = "已有同名文件夹"
            return
        }
        var info = folderInfo[key] ?? FolderInfo()
        info.name = name == key ? nil : name
        saveFolder(key, info: info)
    }

    private func saveFolder(_ key: String, info: FolderInfo) {
        guard !folderLoadFailed else { message = "合集信息暂不可用"; return }
        var next = folderInfo
        next[key] = info
        do { try library.saveFolders(next); folderInfo = next }
        catch { message = "无法保存合集信息，请检查剩余空间。" }
    }

    func favorite(_ track: Track) {
        var next = tracks
        guard let i = next.firstIndex(where: { $0.id == track.id }) else { return }
        next[i].favorite.toggle()
        next[i].favoriteOrder = next[i].favorite ? (tracks.compactMap(\.favoriteOrder).max() ?? 0) + 1 : nil
        do { try library.save(next + hiddenBundled); tracks = next }
        catch { message = "无法保存收藏，请检查剩余空间。" }
    }

    func delete(_ track: Track) {
        let next = tracks.filter { $0.id != track.id }
        var hidden = hiddenBundled
        if !track.sources.isEmpty {
            var removed = track
            if removed.bundled == nil {
                removed.bundled = removed.additionalSources?.removeFirst()
            }
            removed.hidden = true
            hidden.append(removed)
        }
        do {
            try library.save(next + hidden)
            hiddenBundled = hidden
            tracks = next
            queue.removeAll { $0 == track.id }
            history.removeAll { $0 == track.id }
            shuffleRemaining.removeAll { $0 == track.id }
            if currentID == track.id {
                pause()
                audio = nil
                position = 0
                currentID = queue.first
                try? FileManager.default.removeItem(at: playbackFile)
                MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            } else {
                savePlayback()
            }
            try? FileManager.default.removeItem(at: library.artwork(track))
            guard track.bundled == nil else { return }
            let file = library.audio(track)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        } catch { message = "删除未全部完成，请检查文件状态。" }
    }

    func select(_ track: Track, in list: [Track], folder: String? = nil) {
        let ids = list.map(\.id)
        let sameSong = currentID == track.id
        let changedList = queueFolder != folder || queue != ids
        if changedList {
            queueFolder = folder
            queue = ids
        }
        if changedList || !sameSong {
            history.removeAll()
            shuffleRemaining.removeAll()
        }
        // A shared song can keep playing while its next and previous songs change.
        if sameSong && audio != nil {
            if !playing { resume() }
            else if changedList { savePlayback() }
        } else {
            start(track)
        }
    }

    private func start(_ track: Track) {
        timer?.invalidate()
        audio?.stop()
        playing = false
        position = 0
        currentID = track.id
        audio = nil
        do {
            let next = try AVAudioPlayer(contentsOf: library.audio(track))
            next.delegate = self
            audio = next
            resume()
        } catch {
            pause()
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            message = "无法播放《\(track.title)》，请检查音频文件。"
        }
    }

    func toggle() { playing ? pause() : resume() }

    func resume() {
        guard let track = current else { return }
        guard let audio else { start(track); return }
        guard !playing else { return }
        interrupted = false
        playing = true
        let token = UUID()
        request = token
        // Serialize activation and release so rapid pause / play cannot reorder them.
        sessionQueue.async { [weak self] in
            let session = AVAudioSession.sharedInstance()
            let result = Result {
                try session.setCategory(.playback, mode: .default)
                try session.setActive(true)
                guard audio.prepareToPlay() else { throw CocoaError(.fileReadCorruptFile) }
            }
            Task { @MainActor [weak self] in
                guard let self, self.request == token, self.playing, let currentAudio = self.audio else { return }
                switch result {
                case .success:
                    self.beginPlayback(currentAudio)
                case .failure:
                    self.pause()
                    self.message = "无法启动音频，请检查输出设备。"
                }
            }
        }
    }

    private func beginPlayback(_ audio: AVAudioPlayer) {
        if audio.currentTime >= audio.duration { audio.currentTime = 0 }
        guard audio.play() else {
            pause()
            message = "播放失败，请检查音频文件和输出设备。"
            return
        }
        if countedAudio !== audio, let song = current,
           let key = queueFolder.flatMap({ song.collections.contains($0) ? $0 : nil })
                ?? song.sources.compactMap(\.folder).first(where: { $0 != Track.favoritesFolder || song.favorite }) {
            countedAudio = audio
            var info = folderInfo[key] ?? FolderInfo()
            info.plays += 1
            saveFolder(key, info: info)
        }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.playing else { return }
                self.position = self.audio?.currentTime ?? 0
                if abs(self.position - self.lastSavedPosition) >= 5 { self.savePlayback() }
            }
        }
        savePlayback()
        updateNowPlaying()
    }

    func pause() {
        interrupted = false
        timer?.invalidate()
        audio?.pause()
        position = audio?.currentTime ?? 0
        playing = false
        savePlayback()
        updateNowPlaying()
        request = UUID()
        sessionQueue.async {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    func seek(_ seconds: Double) {
        if audio == nil, let track = current {
            do {
                audio = try AVAudioPlayer(contentsOf: library.audio(track))
                audio?.delegate = self
            } catch {
                message = "无法读取这首歌，请检查文件。"
                return
            }
        }
        guard let audio, seconds.isFinite else { return }
        position = min(max(0, seconds), max(0, audio.duration - 0.01))
        audio.currentTime = position
        savePlayback()
        updateNowPlaying()
    }

    func step(_ delta: Int, automatic: Bool = false) {
        guard let id = currentID, let index = queue.firstIndex(of: id) else { return }
        if automatic && mode == .sequential && index == queue.count - 1 {
            audio?.currentTime = 0
            countedAudio = nil
            pause()
            return
        }

        var next = queue[(index + delta + queue.count) % queue.count]
        if mode == .single && automatic { next = id }
        if mode == .shuffle && queue.count > 1 {
            if delta < 0, let last = history.popLast() {
                shuffleRemaining.append(id)
                next = last
            } else {
                if shuffleRemaining.isEmpty {
                    // The current song counts as the first pick of the initial round.
                    shuffleRemaining = history.isEmpty ? queue.filter { $0 != id }.shuffled() : queue.shuffled()
                    if shuffleRemaining.last == id {
                        shuffleRemaining.swapAt(0, shuffleRemaining.count - 1)
                    }
                }
                history.append(id)
                if history.count > 100 { history.removeFirst() }
                next = shuffleRemaining.removeLast()
            }
        }
        if let track = tracks.first(where: { $0.id == next }) { start(track) }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard player === audio else { return }
            if flag { step(1, automatic: true) }
            else { pause(); message = "播放中断，音频可能已损坏。" }
        }
    }

    private func updateNowPlaying() {
        guard let track = current, let audio else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: track.title, MPMediaItemPropertyArtist: track.artist,
            MPMediaItemPropertyPlaybackDuration: audio.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: audio.currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0
        ]
        if let image = UIImage(contentsOfFile: library.artwork(track).path) ?? UIImage(named: "Coast") {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func setupControls() {
        let remote = MPRemoteCommandCenter.shared()
        func bind(_ command: MPRemoteCommand, _ action: @escaping @MainActor (Player) -> Void) {
            command.addTarget { [weak self] _ in
                Task { @MainActor in if let self { action(self) } }
                return .success
            }
        }
        bind(remote.playCommand) { $0.resume() }
        bind(remote.pauseCommand) { $0.pause() }
        bind(remote.togglePlayPauseCommand) { $0.toggle() }
        bind(remote.nextTrackCommand) { $0.step(1) }
        bind(remote.previousTrackCommand) { $0.step(-1) }
        remote.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let seconds = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else { return .commandFailed }
            Task { @MainActor in self?.seek(seconds) }
            return .success
        }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(routeChanged), name: AVAudioSession.routeChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(interruption), name: AVAudioSession.interruptionNotification, object: nil)
    }

    @objc nonisolated private func routeChanged(_ note: Notification) {
        guard note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue else { return }
        Task { @MainActor in if playing { pause() } }
    }

    @objc nonisolated private func interruption(_ note: Notification) {
        guard let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt else { return }
        let flags = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
        Task { @MainActor in
            if type == AVAudioSession.InterruptionType.began.rawValue, playing {
                pause()
                interrupted = true
            } else if type == AVAudioSession.InterruptionType.ended.rawValue, interrupted {
                interrupted = false
                if AVAudioSession.InterruptionOptions(rawValue: flags).contains(.shouldResume) { resume() }
            }
        }
    }
}
