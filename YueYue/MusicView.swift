import UIKit
import Combine
import UniformTypeIdentifiers

@main
final class YueYueApp: UIResponder, UIApplicationDelegate {
    static let displayName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "音悦"

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        NotificationCenter.default.addObserver(self, selector: #selector(restoreScene),
                                               name: UIScene.willConnectNotification, object: nil)
        return true
    }

    // Existing sessions can retain the previous UI delegate across an in-place upgrade.
    @objc private func restoreScene(_ note: Notification) {
        guard let scene = note.object as? UIWindowScene, scene.session.role == .windowApplication,
              !(scene.delegate is SceneDelegate) else { return }
        let delegate = SceneDelegate()
        scene.delegate = delegate
        delegate.connect(scene)
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private let player = Player()
    private let toast = UILabel()
    private var status: AnyCancellable?
    private var clearMessage: Task<Void, Never>?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        connect(scene)
        open(options.urlContexts)
    }

    func connect(_ scene: UIWindowScene) {
        guard window == nil else { return }
        let window = UIWindow(windowScene: scene)
        let navigation = UINavigationController(rootViewController: MusicViewController(player: player))
        navigation.setNavigationBarHidden(true, animated: false)
        window.rootViewController = navigation
        window.tintColor = .coral
        self.window = window
        window.makeKeyAndVisible()
        Task {
            await player.loadBundledMusic()
            player.restorePlayback()
        }
        status = player.$importing.combineLatest(player.$message).receive(on: RunLoop.main)
            .sink { [weak self] importing, message in
                self?.showStatus(importing ? "正在导入音乐…" : message, importing: importing)
            }
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        open(contexts)
    }

    func sceneWillResignActive(_ scene: UIScene) {
        player.savePlayback()
    }

    func sceneDidEnterBackground(_ scene: UIScene) {
        player.savePlayback()
    }

    private func open(_ contexts: Set<UIOpenURLContext>) {
        let files = contexts.map(\.url).filter(\.isFileURL)
        guard !files.isEmpty else { return }
        Task { await player.importFiles(files) }
    }

    private func showStatus(_ message: String?, importing: Bool) {
        clearMessage?.cancel()
        toast.removeFromSuperview()
        guard let window, let message else { return }
        toast.numberOfLines = 0
        toast.text = message
        toast.textAlignment = .center
        toast.textColor = .white
        toast.font = .systemFont(ofSize: 15)
        toast.backgroundColor = .black.withAlphaComponent(0.85)
        toast.clipsToBounds = true
        toast.layer.cornerRadius = 18
        let size = toast.sizeThatFits(CGSize(width: window.bounds.width - 88, height: 300))
        toast.frame = CGRect(x: (window.bounds.width - size.width - 36) / 2,
                             y: window.safeAreaLayoutGuide.layoutFrame.maxY - size.height - 116,
                             width: size.width + 36, height: size.height + 24)
        window.addSubview(toast)
        if !importing {
            clearMessage = Task { [weak self] in
                try? await Task.sleep(for: .seconds(message.count > 22 ? 6 : 3))
                if !Task.isCancelled { self?.player.message = nil }
            }
        }
    }
}

extension UIColor {
    static let coral = UIColor(red: 0.96, green: 0.23, blue: 0.26, alpha: 1)
}

@MainActor
func label(_ text: String, _ size: CGFloat, _ weight: UIFont.Weight = .regular, _ color: UIColor = .label) -> UILabel {
    let result = UILabel()
    result.text = text
    result.textColor = color
    result.font = .systemFont(ofSize: size, weight: weight)
    return result
}

extension UIButton {
    func symbol(_ icon: String, _ title: String, size: CGFloat = 19, color: UIColor = .label) {
        let config = UIImage.SymbolConfiguration(pointSize: size, weight: .medium)
        setImage(UIImage(systemName: icon, withConfiguration: config), for: .normal)
        tintColor = color
        accessibilityLabel = title
    }

    func onTap(_ action: @escaping () -> Void) {
        addAction(UIAction { _ in action() }, for: .touchUpInside)
    }
}

final class CoverView: UIImageView {
    var usesCoastFallback = true
    private var fallbackImage: UIImage? { usesCoastFallback ? UIImage(named: "Coast") : nil }
    private var identifier: String?
    private var loading: Task<Void, Never>?

    func clearCover() {
        loading?.cancel()
        identifier = nil
        image = fallbackImage
    }

    func show(_ song: Track, library: Library, pixelSize: Int = 160, keepPrevious: Bool = false) {
        let key = "\(library.artwork(song).path):\(pixelSize)"
        guard identifier != key else { return }
        identifier = key
        loading?.cancel()
        loading = nil
        clipsToBounds = true
        contentMode = .scaleAspectFill
        if let cached = library.cachedArtwork(song, pixels: pixelSize) {
            image = cached
            return
        }
        // Display the real thumbnail before the first frame, even on a cold launch.
        let preview = library.thumbnail(song)
        if let preview {
            image = preview
            if pixelSize == 160 { return }
        } else if !keepPrevious {
            image = nil
        }
        let coast = fallbackImage
        let needsArtwork = preview == nil
        loading = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let cover = await Task.detached(priority: .utility) { () -> UIImage? in
                if needsArtwork { _ = library.completeMetadata(for: song) }
                if let original = library.thumbnail(song, pixels: pixelSize) { return original }
                if let preview { return preview }
                guard let source = coast?.cgImage else { return coast }
                let side = CGFloat(source.height)
                let rect = CGRect(x: CGFloat(source.width) - side * 1.05, y: 0, width: side, height: side)
                guard let crop = source.cropping(to: rect) else { return coast }
                let angle = Double(Int(song.id.prefix(2), radix: 16) ?? 0) * 0.0245
                let tint = CIImage(cgImage: crop).applyingFilter("CIHueAdjust", parameters: [kCIInputAngleKey: angle])
                return UIImage(ciImage: tint)
            }.value
            guard !Task.isCancelled, let self, self.identifier == key else { return }
            self.image = cover
            self.loading = nil
            if cover == nil { self.identifier = nil }
        }
    }
}

private final class SongCell: UITableViewCell {
    static let rowHeight: CGFloat = 62
    let art = CoverView()
    let name = label("", 16, .regular)
    let detail = label("", 12, .regular, .secondaryLabel)
    private let favoriteMark = UIImageView(image: UIImage(systemName: "heart.fill"))

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        art.usesCoastFallback = false
        art.layer.cornerRadius = 3
        art.layer.cornerCurve = .continuous
        favoriteMark.tintColor = .coral
        favoriteMark.contentMode = .scaleAspectFit
        favoriteMark.accessibilityIdentifier = "songFavoriteMark"
        [art, name, favoriteMark, detail].forEach(contentView.addSubview)
    }
    required init?(coder: NSCoder) { fatalError() }

    func showFavorite(_ visible: Bool) {
        favoriteMark.isHidden = !visible
        accessibilityValue = visible ? "已喜欢" : nil
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = contentView.bounds.width
        let midY = contentView.bounds.midY
        art.frame = CGRect(x: 16, y: midY - 22, width: 44, height: 44)
        let left = art.frame.maxX + 10
        let textWidth = max(0, w - left - 16)
        name.frame = CGRect(x: left, y: midY - 20, width: textWidth, height: 22)
        favoriteMark.frame = CGRect(x: left, y: midY + 6, width: 11, height: 11)
        let inset: CGFloat = favoriteMark.isHidden ? 0 : 15
        detail.frame = CGRect(x: left + inset, y: midY + 3, width: max(0, textWidth - inset), height: 17)
    }
}

private final class FolderCell: UITableViewCell {
    static let rowHeight: CGFloat = 68
    let cover = CoverView()
    let name = label("", 15, .medium)
    let detail = label("", 12, .regular, .secondaryLabel)
    let more = UIButton(type: .system)
    let heart = UIImageView(image: UIImage(systemName: "heart.fill"))

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        cover.usesCoastFallback = false
        cover.layer.cornerRadius = 3
        heart.tintColor = .white.withAlphaComponent(0.92)
        heart.contentMode = .scaleAspectFit
        heart.layer.shadowOpacity = 0.18
        heart.layer.shadowRadius = 3
        heart.layer.shadowOffset = CGSize(width: 0, height: 1)
        more.symbol("ellipsis", "更多操作", size: 16, color: .secondaryLabel)
        more.transform = CGAffineTransform(rotationAngle: .pi / 2)
        more.showsMenuAsPrimaryAction = true
        [cover, heart, name, detail, more].forEach(contentView.addSubview)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let mid = contentView.bounds.midY
        let width = contentView.bounds.width
        cover.frame = CGRect(x: 16, y: mid - 26, width: 52, height: 52)
        heart.frame = CGRect(x: 30, y: mid - 12, width: 24, height: 24)
        name.frame = CGRect(x: 80, y: mid - 20, width: width - 142, height: 22)
        detail.frame = CGRect(x: 80, y: mid + 3, width: width - 142, height: 17)
        more.bounds.size = CGSize(width: 44, height: 44)
        more.center = CGPoint(x: width - 28, y: mid)
    }
}

final class MusicViewController: UIViewController, UITableViewDataSource, UITableViewDelegate,
                                 UIDocumentPickerDelegate, UIGestureRecognizerDelegate {
    private let player: Player
    private var subscriptions = Set<AnyCancellable>()
    private let titleBar = UIView()
    private lazy var pageBar = UINavigationBar()
    private let pageItem = UINavigationItem()
    private let search = UISearchTextField()
    private let find = UIButton(type: .system)
    private let table = UITableView()
    private let header = UIView()
    private let banner = UIImageView(image: UIImage(named: "Coast"))
    private let bannerTitle = label("本地音乐", 18, .semibold, .white)
    private let summary = label("", 13, .regular, .white.withAlphaComponent(0.88))
    private let primary = UIButton(type: .system)
    private let all = UIButton(type: .system)
    private let collections = UIButton(type: .system)
    private var tabs: [UIButton] { [all, collections] }
    private let strip = UIView()
    private let selectedFolder: String?
    private let isSearch: Bool
    private var isHome: Bool { selectedFolder == nil && !isSearch }
    private let folderGradient = CAGradientLayer()
    private let folderCover = CoverView()
    private let folderTitle = label("", 17, .semibold, .white)
    private let folderStats = label("", 13, .regular, .white.withAlphaComponent(0.8))
    private let playCount = label("", 13, .regular, .secondaryLabel)
    private let history = UIStackView()
    private lazy var scrollPositions = Array(repeating: CGFloat.zero, count: tabs.count)
    private var pageSlide: (snapshot: UIView, from: Int, to: Int, oldOffset: CGFloat)?
    private lazy var pagePan = UIPanGestureRecognizer(target: self, action: #selector(movePage))
    private var folderRows: [(key: String, songs: [Track])] = []
    private var showingFolders: Bool {
        selectedTab === collections && selectedFolder == nil && !displayedTracks.isEmpty
    }
    private let indicator = UIView()
    private let sort = UIButton(type: .system)
    private let empty = label("", 15, .regular, .secondaryLabel)
    private let guide = UIStackView()
    private let mini = MiniPlayer()
    private lazy var selectedTab = isSearch && selectedFolder == nil ? all : collections
    private var byName = false
    private var visibleSongs: [Track] = []
    private var displayedTracks: [Track] = []

    init(player: Player, folder: String? = nil, searching: Bool = false) {
        self.player = player
        selectedFolder = folder
        isSearch = searching
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        [titleBar, table, mini].forEach(view.addSubview)
        titleBar.isHidden = !isHome
        let logo = UIImageView(image: UIImage(named: "RecordLogo"))
        logo.frame = CGRect(x: 16, y: 15, width: 28, height: 28)
        logo.layer.cornerRadius = 6.5
        logo.layer.cornerCurve = .continuous
        logo.clipsToBounds = true
        titleBar.addSubview(logo)
        let title = label(YueYueApp.displayName, 19, .bold)
        title.frame = CGRect(x: logo.frame.maxX + 8, y: 7, width: 120, height: 44)
        titleBar.addSubview(title)
        titleBar.addSubview(find)
        find.symbol("magnifyingglass", "搜索")
        find.onTap { [weak self] in self?.showSearch() }
        // Keep the bar in the same moving view as the list during interactive back navigation.
        if !isHome {
            let back = UIBarButtonItem(image: UIImage(systemName: "chevron.backward"),
                primaryAction: UIAction { [weak self] _ in self?.navigationController?.popViewController(animated: true) })
            back.accessibilityLabel = "返回"
            pageItem.leftBarButtonItem = back
            pageBar.tintColor = .label
            view.addSubview(pageBar)
        }
        if isSearch {
            search.frame = CGRect(x: 0, y: 0, width: 340, height: 38)
            search.autoresizingMask = .flexibleWidth
            search.font = .systemFont(ofSize: 16)
            search.returnKeyType = .search
            search.clearButtonMode = .whileEditing
            search.addTarget(self, action: #selector(queryChanged), for: .editingChanged)
            search.addTarget(self, action: #selector(commitSearch), for: .editingDidEndOnExit)
            pageItem.titleView = search
            pageItem.rightBarButtonItem = UIBarButtonItem(title: "搜索", primaryAction: UIAction { [weak self] _ in
                self?.commitSearch()
            })
            history.axis = .vertical
            history.spacing = 8
            header.addSubview(history)
            buildHistory()
        } else if let key = selectedFolder {
            pageItem.rightBarButtonItem = UIBarButtonItem(image: UIImage(systemName: "magnifyingglass"),
                primaryAction: UIAction { [weak self] _ in self?.showSearch() })
            pageItem.rightBarButtonItem?.accessibilityLabel = "搜索合集"
            folderTitle.text = player.folderName(key)
            folderTitle.numberOfLines = 2
            folderCover.layer.cornerRadius = 12
            folderGradient.colors = [UIColor(red: 0.19, green: 0.18, blue: 0.29, alpha: 1).cgColor,
                               UIColor(red: 0.32, green: 0.29, blue: 0.39, alpha: 1).cgColor]
            folderGradient.startPoint = .zero
            folderGradient.endPoint = CGPoint(x: 1, y: 1)
            header.layer.insertSublayer(folderGradient, at: 0)
            [folderCover, folderTitle, folderStats].forEach(header.addSubview)
            strip.addSubview(primary)
            strip.addSubview(playCount)
        } else {
            pagePan.delegate = self
            table.addGestureRecognizer(pagePan)
            table.panGestureRecognizer.require(toFail: pagePan)
        }

        if !isHome { pageBar.setItems([pageItem], animated: false) }
        table.delegate = self
        table.dataSource = self
        table.rowHeight = SongCell.rowHeight
        table.separatorStyle = .none
        table.keyboardDismissMode = .onDrag
        table.contentInsetAdjustmentBehavior = .never
        table.register(SongCell.self, forCellReuseIdentifier: "song")
        table.register(FolderCell.self, forCellReuseIdentifier: "folder")
        table.sectionHeaderTopPadding = 0
        strip.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? .black : .white }
        strip.layer.shadowColor = UIColor.black.cgColor
        strip.layer.shadowOffset = CGSize(width: 0, height: 3)
        strip.layer.shadowRadius = 4
        if isHome {
            tabs.forEach(strip.addSubview)
            strip.addSubview(indicator)
            [banner, guide].forEach(header.addSubview)
        }
        if !isSearch { strip.addSubview(sort) }
        banner.contentMode = .scaleAspectFill
        banner.clipsToBounds = true
        banner.layer.cornerRadius = 23
        banner.layer.cornerCurve = .continuous
        banner.isUserInteractionEnabled = true
        if isHome { [bannerTitle, summary, primary].forEach(banner.addSubview) }
        primary.backgroundColor = .coral
        primary.layer.cornerRadius = 19
        primary.tintColor = .white
        primary.setTitleColor(.white, for: .normal)
        primary.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        primary.onTap { [weak self] in self?.playAll() }
        all.setTitle("全部歌曲", for: .normal)
        collections.setTitle("合集", for: .normal)
        for tab in tabs {
            tab.contentHorizontalAlignment = .left
            tab.onTap { [weak self, weak tab] in
                guard let self, let tab else { return }
                self.switchTab(to: tab)
            }
        }
        indicator.backgroundColor = .coral
        indicator.layer.cornerRadius = 1.5
        sort.symbol("arrow.up.arrow.down", "歌曲排序和导入", size: 16, color: .secondaryLabel)
        sort.showsMenuAsPrimaryAction = true
        empty.textAlignment = .center
        empty.numberOfLines = 0
        if isHome { configureGuide() }
        mini.open.onTap { [weak self] in self?.showPlayback() }
        mini.play.onTap { [weak self] in self?.player.toggle() }
        mini.nextButton.onTap { [weak self] in self?.player.step(1) }
        player.$tracks.combineLatest(player.$importing).dropFirst().receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, !self.waitingForFirstImport else { return }
                self.tracksChanged()
            }.store(in: &subscriptions)
        player.$currentID.combineLatest(player.$playing).receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshPlayback() }.store(in: &subscriptions)
        player.$folderInfo.dropFirst().receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if let key = self.selectedFolder {
                    self.folderStats.text = self.folderDetail(key, count: self.visibleSongs.count)
                }
                guard self.showingFolders else { return }
                for path in self.table.indexPathsForVisibleRows ?? [] {
                    guard self.folderRows.indices.contains(path.row),
                          let cell = self.table.cellForRow(at: path) as? FolderCell else { continue }
                    let row = self.folderRows[path.row]
                    cell.detail.text = self.folderDetail(row.key, count: row.songs.count)
                }
            }.store(in: &subscriptions)
        player.$position.sink { [weak self] seconds in
            guard let self, let song = self.player.current else { return }
            self.mini.setProgress(seconds / song.duration)
        }.store(in: &subscriptions)
        refresh()
    }

    private func configureGuide() {
        guide.axis = .vertical
        guide.spacing = 24
        guide.addArrangedSubview(label("从 Mac 添加音乐", 17, .semibold))
        let steps = [
            ("laptopcomputer", "在 Mac 上准备歌曲", "下载 MP3、M4A、FLAC 或 WAV 等音频文件。"),
            ("airplayaudio", "隔空投送到 iPhone", "选中歌曲，点击共享，选择“隔空投送”，再选择你的 iPhone。"),
            ("folder", "用\(YueYueApp.displayName)打开", "如果歌曲已存到“文件”，轻点上方“导入音乐”，可一次选择多首。")
        ]
        for (symbol, title, text) in steps {
            let icon = UIImageView(image: UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 21)))
            icon.tintColor = .coral
            icon.backgroundColor = .coral.withAlphaComponent(0.09)
            icon.contentMode = .center
            icon.layer.cornerRadius = 15
            icon.widthAnchor.constraint(equalToConstant: 46).isActive = true
            icon.heightAnchor.constraint(equalToConstant: 46).isActive = true
            let detail = label(text, 15, .regular, .secondaryLabel)
            detail.numberOfLines = 0
            let lines = UIStackView(arrangedSubviews: [label(title, 16, .medium), detail])
            lines.axis = .vertical
            lines.spacing = 6
            let row = UIStackView(arrangedSubviews: [icon, lines])
            row.alignment = .top
            row.spacing = 15
            guide.addArrangedSubview(row)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if let navigation = navigationController, navigation.isNavigationBarHidden {
            for gesture in [navigation.interactivePopGestureRecognizer, navigation.interactiveContentPopGestureRecognizer] {
                gesture?.delegate = self
                gesture?.isEnabled = !isHome
            }
        }
        if isSearch && (search.text ?? "").isEmpty { search.becomeFirstResponder() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.safeAreaLayoutGuide.layoutFrame
        let w = safe.width
        titleBar.frame = CGRect(x: 0, y: safe.minY, width: w, height: 58)
        find.frame = CGRect(x: w - 60, y: 7, width: 44, height: 44)
        let top: CGFloat
        if isHome {
            top = titleBar.frame.maxY
        } else {
            let height = pageBar.sizeThatFits(safe.size).height
            pageBar.frame = CGRect(x: safe.minX, y: safe.minY, width: w, height: height)
            top = pageBar.frame.maxY
        }
        mini.frame = MiniPlayer.barFrame(in: view)
        let listBottom = mini.isHidden ? safe.maxY : mini.frame.midY
        table.frame = CGRect(x: 0, y: top, width: w, height: max(0, listBottom - top))
        var height: CGFloat = 0
        if isHome {
            let h = (w - 40) / 1.92
            banner.frame = CGRect(x: 20, y: 10, width: w - 40, height: h)
            let titleY = h / 2 - (showingFolders ? 26 : 54)
            bannerTitle.frame = CGRect(x: 22, y: titleY, width: w - 84, height: 26)
            summary.frame = CGRect(x: 22, y: titleY + 32, width: w - 84, height: 19)
            primary.frame = CGRect(x: 22, y: h / 2 + 15, width: 116, height: 38)
            height = banner.frame.maxY + 14
            if !guide.isHidden {
                let size = guide.systemLayoutSizeFitting(CGSize(width: w - 46, height: 0),
                    withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel)
                guide.frame = CGRect(x: 23, y: height + 15, width: w - 46, height: size.height)
                height = guide.frame.maxY + 28
            }
            var x: CGFloat = 20
            for tab in tabs {
                let text = (tab.currentTitle ?? "") as NSString
                let width = max(44, ceil(text.size(withAttributes: [.font: UIFont.systemFont(ofSize: 16, weight: .semibold)]).width))
                tab.frame = CGRect(x: x, y: 6, width: width, height: 44)
                x += width + (w < 375 ? 16 : 22)
            }
            indicator.bounds.size = CGSize(width: 22, height: 3)
            if pageSlide == nil { indicator.center = CGPoint(x: tabCenter(selectedTab), y: 48) }
        } else if isSearch {
            if !history.isHidden {
                height = history.systemLayoutSizeFitting(CGSize(width: w - 40, height: 0),
                    withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height + 20
                history.frame = CGRect(x: 20, y: 6, width: w - 40, height: height - 20)
            }
        } else {
            height = 154
            folderCover.frame = CGRect(x: 20, y: 18, width: 116, height: 116)
            folderTitle.frame = CGRect(x: 152, y: 39, width: w - 168, height: 46)
            folderStats.frame = CGRect(x: 152, y: 85, width: w - 168, height: 20)
            primary.frame = CGRect(x: 18, y: 10, width: 113, height: 36)
            playCount.frame = CGRect(x: 142, y: 12, width: w - 212, height: 32)
        }
        sort.frame = CGRect(x: w - 60, y: 6, width: 44, height: 44)
        if header.frame.size != CGSize(width: w, height: height) {
            header.frame = CGRect(x: 0, y: 0, width: w, height: height)
            if !isHome && !isSearch { folderGradient.frame = header.bounds }
            table.tableHeaderView = height > 0 ? header : nil
        }
        updateInsets()
    }

    private func updateInsets() {
        // Short lists must be able to hold the header at the same pinned height as long lists.
        let shortfall = table.bounds.height - 56 - table.rowHeight * CGFloat(table.numberOfRows(inSection: 0))
        let keyboard = isSearch ? max(0, table.frame.maxY - view.keyboardLayoutGuide.layoutFrame.minY) : 0
        let playerInset = mini.isHidden ? 0 : mini.bounds.height / 2 + 16
        let bottom = max(playerInset, keyboard, isSearch || player.tracks.isEmpty ? 0 : shortfall)
        if table.contentInset.bottom != bottom { table.contentInset.bottom = bottom }
    }

    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        isSearch || player.tracks.isEmpty ? 0 : 56
    }

    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        isSearch || player.tracks.isEmpty ? nil : strip
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let pinned = scrollView.contentOffset.y >= header.bounds.height - 0.5
        if let key = selectedFolder, !isSearch {
            let title = pinned ? player.folderName(key) : nil
            if pageItem.title != title { pageItem.title = title }
        }
        strip.layer.shadowOpacity = pinned ? 0.07 : 0
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset target: UnsafeMutablePointer<CGPoint>) {
        let limit = header.bounds.height
        guard !isSearch, !player.tracks.isEmpty, target.pointee.y > 0, target.pointee.y < limit else { return }
        target.pointee.y = velocity.y > 0.3 || (velocity.y >= -0.3 && target.pointee.y > limit / 2) ? limit : 0
    }

    private func tabCenter(_ tab: UIButton) -> CGFloat {
        tab.frame.minX + (tab.titleLabel?.intrinsicContentSize.width ?? tab.bounds.width) / 2
    }

    private func switchTab(to target: UIButton) {
        guard pageSlide == nil, target !== selectedTab else { return }
        guard view.window != nil else {
            selectedTab = target
            refresh()
            return
        }
        beginSlide(to: target)
        finishSlide(commit: true)
    }

    // Keep the top controls and mini player stationary. Only the rows below the strip move.
    private func beginSlide(to target: UIButton) {
        guard let from = tabs.firstIndex(of: selectedTab), let to = tabs.firstIndex(of: target),
              pageSlide == nil, from != to else { return }
        let offset = max(0, table.contentOffset.y)
        scrollPositions[from] = offset
        let limit = header.bounds.height
        let top = min(table.bounds.height, max(0, limit - offset) + 56)
        let rect = CGRect(x: 0, y: table.bounds.minY + top, width: table.bounds.width, height: max(0, table.bounds.height - top))
        let snapshot = table.resizableSnapshotView(from: rect, afterScreenUpdates: false, withCapInsets: .zero) ?? UIView()
        snapshot.frame = table.convert(rect, to: view)
        snapshot.isUserInteractionEnabled = false
        view.insertSubview(snapshot, belowSubview: mini)
        pageSlide = (snapshot, from, to, offset)
        selectedTab = target
        refresh()
        view.layoutIfNeeded()
        table.layoutIfNeeded()
        let end = max(0, table.contentSize.height + table.contentInset.bottom - table.bounds.height)
        let destination = offset >= limit ? max(limit, scrollPositions[to]) : offset
        table.setContentOffset(CGPoint(x: 0, y: min(end, destination)), animated: false)
        table.layoutIfNeeded()
        setSlide(0)
    }

    private func setSlide(_ fraction: CGFloat) {
        guard let slide = pageSlide else { return }
        let shift = (slide.from < slide.to ? 1 : -1) * table.bounds.width
        let reduced = UIAccessibility.isReduceMotionEnabled
        slide.snapshot.transform = CGAffineTransform(translationX: reduced ? 0 : -shift * fraction, y: 0)
        slide.snapshot.alpha = reduced ? 1 - fraction : 1
        let offset = reduced ? 0 : shift * (1 - fraction)
        for item in (table.visibleCells as [UIView]) + [empty] {
            item.transform = CGAffineTransform(translationX: offset, y: 0)
        }
        let start = tabCenter(tabs[slide.from])
        indicator.center.x = start + (tabCenter(tabs[slide.to]) - start) * fraction
    }

    private func finishSlide(commit: Bool) {
        guard let slide = pageSlide else { return }
        let duration = UIAccessibility.isReduceMotionEnabled ? 0.15 : 0.26
        UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
            self.setSlide(commit ? 1 : 0)
        } completion: { _ in
            self.pageSlide = nil
            slide.snapshot.removeFromSuperview()
            for cell in self.table.visibleCells { cell.transform = .identity }
            self.empty.transform = .identity
            if !commit {
                self.selectedTab = self.tabs[slide.from]
                self.refresh()
                self.view.layoutIfNeeded()
                self.table.setContentOffset(CGPoint(x: 0, y: slide.oldOffset), animated: false)
            }
            self.view.setNeedsLayout()
        }
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let navigation = navigationController,
           gestureRecognizer === navigation.interactivePopGestureRecognizer ||
           gestureRecognizer === navigation.interactiveContentPopGestureRecognizer {
            guard navigation.topViewController === self, navigation.viewControllers.count > 1,
                  navigation.transitionCoordinator == nil, !table.isEditing else { return false }
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let velocity = pan.velocity(in: view)
            return velocity.x > abs(velocity.y)
        }
        guard gestureRecognizer === pagePan, !table.isEditing, pageSlide == nil,
              !player.tracks.isEmpty else { return false }
        let velocity = pagePan.velocity(in: view)
        guard abs(velocity.x) > abs(velocity.y) * 1.25 else { return false }
        let start = pagePan.location(in: view).x - pagePan.translation(in: view).x
        // A left swipe from the trailing edge remains available for row actions.
        if velocity.x < 0 && start > view.bounds.width - 64 && !showingFolders { return false }
        // Consume outward swipes too, so a drag at either end cannot select the row.
        // movePage checks the destination before starting a transition.
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        gestureRecognizer === pagePan && other is UIPanGestureRecognizer
    }

    @objc private func movePage(_ pan: UIPanGestureRecognizer) {
        if pan.state == .began, let index = tabs.firstIndex(of: selectedTab) {
            let to = index + (pan.velocity(in: view).x < 0 ? 1 : -1)
            if tabs.indices.contains(to) { beginSlide(to: tabs[to]) }
        }
        guard let slide = pageSlide else { return }
        let sign: CGFloat = slide.from < slide.to ? -1 : 1
        let fraction = min(1, max(0, sign * pan.translation(in: view).x / max(1, view.bounds.width)))
        switch pan.state {
        case .changed:
            setSlide(fraction)
        case .ended:
            let speed = sign * pan.velocity(in: view).x
            finishSlide(commit: speed > 520 || (fraction > 0.35 && speed > -320))
        case .failed, .cancelled: finishSlide(commit: false)
        default: break
        }
    }

    private func ordered(_ songs: [Track], in folder: String) -> [Track] {
        songs.sorted {
            // Older favorites and the original bundled songs retain their file order.
            if folder == Track.favoritesFolder, $0.favoriteOrder != $1.favoriteOrder {
                return ($0.favoriteOrder ?? 0) > ($1.favoriteOrder ?? 0)
            }
            guard let a = $0.source(in: folder)?.path else { return false }
            guard let b = $1.source(in: folder)?.path else { return true }
            return a.localizedStandardCompare(b) == .orderedAscending
        }
    }

    private func tracksChanged() {
        let tracks = player.tracks
        guard tracks != displayedTracks else { return }
        let favoritesOnly = tracks.count == displayedTracks.count && zip(displayedTracks, tracks).allSatisfy { old, new in
            var updated = old
            updated.favorite = new.favorite
            updated.favoriteOrder = new.favoriteOrder
            return updated == new
        }
        if favoritesOnly && !showingFolders && selectedFolder != Track.favoritesFolder {
            let songsByID = Dictionary(uniqueKeysWithValues: tracks.map { ($0.id, $0) })
            for i in visibleSongs.indices {
                guard let song = songsByID[visibleSongs[i].id], song != visibleSongs[i] else { continue }
                visibleSongs[i] = song
                let cell = table.cellForRow(at: IndexPath(row: i, section: 0)) as? SongCell
                cell?.showFavorite(song.favorite)
            }
            displayedTracks = tracks
            return
        }
        refresh(favoritesOnly: favoritesOnly)
    }

    private var rowIDs: [String] {
        showingFolders ? folderRows.map(\.key) : visibleSongs.map(\.id)
    }

    private func totalDurationText(_ seconds: Int) -> String {
        if seconds < 60 { return "\(seconds)秒" }
        let hours = seconds / 3600
        let minutes = seconds / 60 % 60
        if hours == 0 { return "\(minutes)分钟" }
        return minutes == 0 ? "\(hours)小时" : "\(hours)小时\(minutes)分钟"
    }

    private func refresh(favoritesOnly: Bool = false) {
        let oldIDs = favoritesOnly ? rowIDs : []
        let tracks = player.tracks
        displayedTracks = tracks
        let noSongs = tracks.isEmpty
        let query = (search.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let key = selectedFolder, key != Track.favoritesFolder, !tracks.contains(where: { $0.folders.contains(key) }), !player.importing,
           navigationController?.topViewController === self {
            navigationController?.popViewController(animated: true)
            return
        }
        func matches(_ song: Track) -> Bool {
            query.isEmpty || song.title.localizedCaseInsensitiveContains(query) || song.artist.localizedCaseInsensitiveContains(query)
                || (song.album?.localizedCaseInsensitiveContains(query) ?? false)
        }
        if showingFolders {
            var groups: [String: [Track]] = [:]
            for song in tracks {
                for key in song.collections { groups[key, default: []].append(song) }
            }
            if !noSongs && groups[Track.favoritesFolder] == nil { groups[Track.favoritesFolder] = [] }
            folderRows = groups.compactMap { key, songs in
                guard query.isEmpty || player.folderName(key).localizedCaseInsensitiveContains(query)
                    || songs.contains(where: matches) else { return nil }
                return (key, ordered(songs, in: key))
            }
            let latest = groups.mapValues { $0.compactMap { $0.bundled?.modified }.max() ?? .distantPast }
            folderRows.sort { lhs, rhs in
                if lhs.key == Track.favoritesFolder { return rhs.key != lhs.key }
                if rhs.key == Track.favoritesFolder { return false }
                if !byName, let a = latest[lhs.key], let b = latest[rhs.key], a != b { return a > b }
                return player.folderName(lhs.key).localizedStandardCompare(player.folderName(rhs.key)) == .orderedAscending
            }
            var seen = Set<String>()
            visibleSongs = folderRows.flatMap(\.songs).filter { seen.insert($0.id).inserted }
        } else {
            visibleSongs = tracks.filter { song in
                (selectedFolder.map { song.collections.contains($0) } ?? true) && matches(song)
            }
            if byName { visibleSongs.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending } }
            else if let key = selectedFolder { visibleSongs = ordered(visibleSongs, in: key) }
        }
        table.rowHeight = showingFolders ? FolderCell.rowHeight : SongCell.rowHeight
        if isSearch {
            search.placeholder = showingFolders ? "搜索文件夹、歌曲、歌手" : "搜索歌曲、歌手、专辑"
            history.isHidden = !query.isEmpty || history.arrangedSubviews.isEmpty
        } else if let key = selectedFolder {
            folderStats.text = folderDetail(key, count: visibleSongs.count)
            if let first = visibleSongs.first { folderCover.show(first, library: player.library, pixelSize: 360) }
            else { folderCover.clearCover() }
        }
        let scope = selectedTab === collections ? visibleSongs : tracks
        let seconds = Int(scope.reduce(0) { $0 + $1.duration })
        let time = totalDurationText(seconds)
        bannerTitle.text = showingFolders ? "音乐合集" : "本地音乐"
        summary.text = noSongs ? "导入歌曲，随时离线听" : "共 \(scope.count) 首  ·  \(time)"
        if showingFolders { summary.text = "\(folderRows.count) 个文件夹  ·  \(scope.count) 首" }
        primary.isHidden = showingFolders
        primary.isEnabled = noSongs || !scope.isEmpty
        primary.alpha = primary.isEnabled ? 1 : 0.5
        primary.setImage(UIImage(systemName: noSongs ? "plus" : "play.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14)), for: .normal)
        primary.setTitle(noSongs ? "  导入音乐" : "  播放全部", for: .normal)
        primary.accessibilityLabel = noSongs ? "导入音乐" : "播放全部"
        playCount.text = time
        guide.isHidden = !noSongs
        (tabs + [indicator, sort, find]).forEach { $0.isHidden = noSongs }
        for button in tabs {
            let selected = button === selectedTab
            button.accessibilityTraits = selected ? [.button, .selected] : .button
            button.setTitleColor(selected ? .label : .secondaryLabel, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: 16, weight: selected ? .semibold : .regular)
        }
        let nameOrder = showingFolders ? "文件夹名称" : "歌曲名称"
        let folderOrder = selectedFolder == Track.favoritesFolder ? "最近喜欢" : "文件顺序"
        let defaultOrder = selectedFolder == nil ? "最近导入" : folderOrder
        let sortOptions = UIMenu(options: .displayInline, children: [false, true].map { byTitle in
            UIAction(title: byTitle ? nameOrder : defaultOrder, state: byName == byTitle ? .on : .off) { [weak self] _ in
                self?.byName = byTitle
                self?.refresh()
            }
        })
        let importMusic = UIAction(title: "导入音乐", image: UIImage(systemName: "folder")) { [weak self] _ in
            self?.pick()
        }
        sort.menu = UIMenu(children: [sortOptions, importMusic])
        empty.isHidden = noSongs || (showingFolders ? !folderRows.isEmpty : !visibleSongs.isEmpty)
        empty.text = query.isEmpty ? "暂无歌曲" : "没有找到匹配的歌曲"
        if showingFolders {
            empty.text = query.isEmpty ? "将歌曲放入 Music 的子文件夹后，重新运行\(YueYueApp.displayName)" : "没有找到匹配的文件夹或歌曲"
        }
        empty.frame = CGRect(x: 0, y: 0, width: table.bounds.width, height: 112)
        table.tableFooterView = empty.isHidden ? nil : empty
        if favoritesOnly {
            let ids = rowIDs
            let changes = ids.difference(from: oldIDs)
            UIView.performWithoutAnimation {
                if !changes.isEmpty {
                    table.performBatchUpdates {
                        for change in changes {
                            switch change {
                            case .remove(let i, _, _): table.deleteRows(at: [IndexPath(row: i, section: 0)], with: .none)
                            case .insert(let i, _, _): table.insertRows(at: [IndexPath(row: i, section: 0)], with: .none)
                            }
                        }
                    }
                }
                if showingFolders, let i = ids.firstIndex(of: Track.favoritesFolder), oldIDs.contains(Track.favoritesFolder) {
                    table.reconfigureRows(at: [IndexPath(row: i, section: 0)])
                }
            }
        } else {
            table.reloadData()
        }
        refreshPlayback()
        view.setNeedsLayout()
    }

    // Don't cycle through every cover as the initial batch of songs is indexed.
    private var waitingForFirstImport: Bool { isHome && displayedTracks.isEmpty && player.importing }

    private func refreshPlayback() {
        guard !waitingForFirstImport else { return }
        let hideMini = player.current == nil
        if mini.isHidden != hideMini {
            mini.isHidden = hideMini
            view.setNeedsLayout()
        }
        if let track = player.current { mini.show(track, player: player) }
        else { mini.vinyl.rotate(false) }
        guard !showingFolders else { return }
        for path in table.indexPathsForVisibleRows ?? [] {
            guard visibleSongs.indices.contains(path.row),
                  let cell = table.cellForRow(at: path) as? SongCell else { continue }
            cell.name.textColor = songColor(visibleSongs[path.row])
        }
    }

    private func songColor(_ song: Track) -> UIColor {
        player.playing && player.currentID == song.id ? .coral : .label
    }

    private func playAll() {
        guard !showingFolders else { return }
        guard !player.tracks.isEmpty else { pick(); return }
        let first = player.mode == .shuffle ? visibleSongs.randomElement() : visibleSongs.first
        guard let first else { return }
        player.select(first, in: visibleSongs, folder: selectedFolder)
    }

    private func pick() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.audio], asCopy: false)
        picker.allowsMultipleSelection = true
        picker.delegate = self
        present(picker, animated: true)
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        if isHome { selectedTab = all }
        navigationController?.popToRootViewController(animated: true)
        Task { await player.importFiles(urls) }
    }

    private func showSearch() {
        let results = MusicViewController(player: player, folder: selectedFolder, searching: true)
        if selectedTab === collections { results.selectedTab = results.collections }
        navigationController?.pushViewController(results, animated: true)
    }

    @objc private func commitSearch() {
        search.resignFirstResponder()
        guard isSearch, let query = search.text?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else { return }
        let previous = UserDefaults.standard.stringArray(forKey: "musicSearchHistory") ?? []
        UserDefaults.standard.set([query] + previous.filter { $0 != query }.prefix(2), forKey: "musicSearchHistory")
        buildHistory()
    }

    private func buildHistory() {
        history.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let recent = UserDefaults.standard.stringArray(forKey: "musicSearchHistory") ?? []
        guard !recent.isEmpty else { return }
        let clear = UIButton(type: .system)
        clear.symbol("trash", "清空搜索历史", size: 15, color: .secondaryLabel)
        clear.onTap { [weak self] in
            UserDefaults.standard.removeObject(forKey: "musicSearchHistory")
            self?.buildHistory()
            self?.refresh()
        }
        let top = UIStackView(arrangedSubviews: [label("搜索历史", 17, .semibold), clear])
        top.heightAnchor.constraint(equalToConstant: 40).isActive = true
        clear.widthAnchor.constraint(equalToConstant: 44).isActive = true
        history.addArrangedSubview(top)
        let row = UIStackView()
        row.spacing = 8
        for word in recent.prefix(3) {
            let button = UIButton(type: .system)
            var config = UIButton.Configuration.gray()
            config.cornerStyle = .capsule
            config.title = word
            config.baseForegroundColor = .label
            config.titleLineBreakMode = .byTruncatingTail
            button.configuration = config
            button.onTap { [weak self] in
                self?.search.text = word
                self?.commitSearch()
                self?.refresh()
            }
            row.addArrangedSubview(button)
        }
        row.addArrangedSubview(UIView())
        history.addArrangedSubview(row)
    }

    @objc private func queryChanged() {
        refresh()
        table.setContentOffset(.zero, animated: false)
    }
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        showingFolders ? folderRows.count : visibleSongs.count
    }

    private func folderDetail(_ key: String, count: Int) -> String {
        "\(count) 首  ·  \(player.folderInfo[key]?.plays ?? 0) 次播放"
    }

    private func openFolder(_ key: String) {
        commitSearch()
        let detail = MusicViewController(player: player, folder: key)
        navigationController?.pushViewController(detail, animated: true)
    }

    private func editFolderName(_ key: String) {
        let alert = UIAlertController(title: "重命名文件夹", message: "仅修改\(YueYueApp.displayName)中显示的名称", preferredStyle: .alert)
        alert.addTextField { field in
            field.text = self.player.folderName(key)
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "保存", style: .default) { [weak self, weak alert] _ in
            guard let self, let text = alert?.textFields?.first?.text else { return }
            self.player.renameFolder(key, to: text)
            self.refresh()
        })
        present(alert, animated: true)
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if showingFolders {
            let cell = tableView.dequeueReusableCell(withIdentifier: "folder", for: indexPath) as! FolderCell
            cell.transform = .identity
            let (key, songs) = folderRows[indexPath.row]
            cell.name.text = player.folderName(key)
            cell.detail.text = folderDetail(key, count: songs.count)
            cell.heart.isHidden = key != Track.favoritesFolder
            if let first = songs.first { cell.cover.show(first, library: player.library) }
            else { cell.cover.clearCover() }
            cell.more.menu = UIMenu(children: [
                UIAction(title: "重命名", image: UIImage(systemName: "pencil")) { [weak self] _ in
                    self?.editFolderName(key)
                }
            ])
            return cell
        }
        let cell = tableView.dequeueReusableCell(withIdentifier: "song", for: indexPath) as! SongCell
        let song = visibleSongs[indexPath.row]
        cell.transform = .identity
        cell.name.text = song.title
        cell.name.textColor = songColor(song)
        cell.showFavorite(song.favorite && selectedFolder != Track.favoritesFolder)
        let info = song.artistAndAlbum
        cell.detail.text = info.isEmpty ? "未知歌手" : info
        cell.art.show(song, library: player.library)
        return cell
    }

    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !showingFolders else { return nil }
        let song = visibleSongs[indexPath.row]
        let favorite = UIContextualAction(style: .normal, title: song.favorite ? "取消喜欢" : "喜欢") { [weak self] _, _, done in
            done(true)
            self?.player.favorite(song)
        }
        favorite.image = UIImage(systemName: song.favorite ? "heart.slash" : "heart")
        favorite.backgroundColor = .systemPink
        let delete = UIContextualAction(style: .normal, title: "删除") { [weak self] _, _, done in
            done(true)
            self?.confirmDeletion(song)
        }
        delete.image = UIImage(systemName: "trash")
        delete.backgroundColor = .systemRed
        let actions = UISwipeActionsConfiguration(actions: [delete, favorite])
        actions.performsFirstActionWithFullSwipe = false
        return actions
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if showingFolders {
            openFolder(folderRows[indexPath.row].key)
            return
        }
        let song = visibleSongs[indexPath.row]
        let cover = (table.cellForRow(at: indexPath) as? SongCell)?.art.image
        commitSearch()
        player.select(song, in: visibleSongs, folder: selectedFolder)
        showPlayback(cover: cover)
    }

    private func showPlayback(cover: UIImage? = nil) {
        guard view.window != nil, presentedViewController == nil, player.current != nil else { return }
        view.endEditing(true)
        refreshPlayback()
        let controller = PlaybackViewController(player: player)
        controller.origin = mini.vinyl
        controller.initialCover = cover ?? mini.vinyl.cover.image
        controller.modalPresentationStyle = .overFullScreen
        present(controller, animated: false)
    }

    private func confirmDeletion(_ track: Track) {
        let detail = track.bundled == nil
            ? "将删除《\(track.title)》的应用内副本，原文件会保留。"
            : "将从曲库移除《\(track.title)》。项目 Music 文件夹里的原文件会保留。"
        let warning = track.folders.count > 1 ? "这首歌属于多个合集，删除后会从所有合集中移除。" : detail
        let alert = UIAlertController(title: "从\(YueYueApp.displayName)删除歌曲？", message: warning, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "取消", style: .cancel))
        alert.addAction(UIAlertAction(title: "删除", style: .destructive) { [weak self] _ in self?.player.delete(track) })
        present(alert, animated: true)
    }
}
