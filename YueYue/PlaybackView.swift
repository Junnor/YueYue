import UIKit
import AVKit
import Combine

func clockTime(_ seconds: Double) -> String {
    String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
}

final class MiniPlayer: UIView {
    static func barFrame(in view: UIView) -> CGRect {
        let safe = view.bounds.inset(by: view.safeAreaInsets)
        let bottom = min(safe.maxY, view.bounds.maxY - 33)
        return CGRect(x: safe.minX + 16, y: bottom - 48, width: max(0, safe.width - 32), height: 48)
    }

    let open = UIButton(type: .custom)
    let play = UIButton(type: .system)
    let nextButton = UIButton(type: .system)
    private let background = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
    let vinyl = VinylView(compact: true)
    private let title = label("", 14, .medium)
    private let ring = CAShapeLayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowRadius = 14
        layer.shadowOpacity = 0.13
        layer.shadowOffset = CGSize(width: 0, height: 4)
        background.clipsToBounds = true
        [background, open, play, nextButton].forEach(addSubview)
        vinyl.isUserInteractionEnabled = false
        [vinyl, title].forEach(open.addSubview)
        open.accessibilityIdentifier = "openPlayer"
        open.accessibilityHint = "展开播放器"
        nextButton.symbol("forward.end.fill", "下一首", size: 17)
        let circle = UIBezierPath(arcCenter: CGPoint(x: 22, y: 22), radius: 11,
                                  startAngle: -.pi / 2, endAngle: 1.5 * .pi, clockwise: true)
        for shape in [CAShapeLayer(), ring] {
            shape.path = circle.cgPath
            shape.fillColor = nil
            shape.strokeColor = (shape === ring ? UIColor.coral : UIColor.gray.withAlphaComponent(0.25)).cgColor
            shape.lineWidth = 2
            play.layer.addSublayer(shape)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let h = bounds.height
        background.frame = bounds
        background.layer.cornerRadius = h / 2
        nextButton.frame = CGRect(x: w - 56, y: bounds.midY - 22, width: 44, height: 44)
        play.frame = CGRect(x: nextButton.frame.minX - 44, y: bounds.midY - 22, width: 44, height: 44)
        open.frame = CGRect(x: 0, y: 0, width: max(0, play.frame.minX), height: h)
        vinyl.frame = CGRect(x: 0, y: 0, width: h, height: h)
        let left = vinyl.frame.maxX + 10
        title.frame = CGRect(x: left, y: 0, width: max(0, open.bounds.width - left), height: h)
    }

    func show(_ song: Track, player: Player) {
        vinyl.cover.show(song, library: player.library, keepPrevious: true)
        vinyl.rotate(player.playing)
        let text = NSMutableAttributedString(string: song.title, attributes: [
            .font: UIFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: UIColor.label
        ])
        text.append(NSAttributedString(string: " - " + song.subtitle, attributes: [
            .font: UIFont.systemFont(ofSize: 14), .foregroundColor: UIColor.secondaryLabel
        ]))
        title.attributedText = text
        open.accessibilityLabel = song.title + "，" + song.subtitle
        play.symbol(player.playing ? "pause.fill" : "play.fill", player.playing ? "暂停" : "播放", size: 11)
        setProgress(player.position / song.duration)
    }

    func setProgress(_ fraction: Double) { ring.strokeEnd = min(1, max(0, fraction)) }
}

// The thumb is visual only. Tracking uses the whole 44-point control.
private final class ProgressSlider: UIControl {
    private let rail = UIView()
    private let fill = UIView()
    private let thumb = UIView()
    private let diameter: CGFloat = 12
    var maximumValue = 1.0
    var value = 0.0 {
        didSet {
            accessibilityValue = clockTime(value)
            setNeedsLayout()
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        for part in [rail, fill, thumb] {
            part.isUserInteractionEnabled = false
            part.backgroundColor = part === rail ? .white.withAlphaComponent(0.22) : .white
            part.layer.cornerRadius = part === thumb ? diameter / 2 : 2
            addSubview(part)
        }
        isAccessibilityElement = true
        accessibilityTraits = .adjustable
        accessibilityLabel = "播放进度"
        accessibilityIdentifier = "songProgress"
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let fraction = min(1, max(0, value / maximumValue))
        let x = (bounds.width - diameter) * fraction
        rail.frame = CGRect(x: 0, y: bounds.midY - 2, width: bounds.width, height: 4)
        fill.frame = CGRect(x: 0, y: rail.frame.minY, width: x + diameter / 2, height: 4)
        thumb.frame = CGRect(x: x, y: bounds.midY - diameter / 2, width: diameter, height: diameter)
    }

    private func move(to touch: UITouch) {
        let fraction = (touch.location(in: self).x - diameter / 2) / max(1, bounds.width - diameter)
        value = maximumValue * min(1, max(0, fraction))
        sendActions(for: .valueChanged)
    }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        move(to: touch)
        return true
    }

    override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        move(to: touch)
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        if let touch { move(to: touch) }
        super.endTracking(touch, with: event)
    }

    override func accessibilityIncrement() { adjust(by: 5) }
    override func accessibilityDecrement() { adjust(by: -5) }

    private func adjust(by seconds: Double) {
        value = min(maximumValue, max(0, value + seconds))
        sendActions(for: .valueChanged)
        sendActions(for: .primaryActionTriggered)
    }
}

final class VinylView: UIView {
    private let compact: Bool
    private var playing = false
    private var rotationObserver: AnyCancellable?
    // The outer view handles expansion and dismissal independently of the spinning disc.
    private let disc = UIView()
    private let sheen = CAGradientLayer()
    private let grooves = CAShapeLayer()
    let cover = CoverView()
    private let pin = UIView()

    init(compact: Bool = false) {
        self.compact = compact
        super.init(frame: .zero)
        backgroundColor = .black
        layer.shadowOpacity = compact ? 0 : 0.5
        layer.shadowRadius = 20
        layer.shadowOffset = CGSize(width: 0, height: 14)
        addSubview(disc)
        sheen.type = .conic
        sheen.startPoint = CGPoint(x: 0.5, y: 0.5)
        sheen.endPoint = CGPoint(x: 0.5, y: 0)
        sheen.colors = [0, 0.21, 0, 0, 0.19, 0, 0].map { UIColor(white: $0, alpha: 1).cgColor }
        disc.layer.addSublayer(sheen)
        grooves.strokeColor = UIColor.white.withAlphaComponent(0.09).cgColor
        grooves.fillColor = nil
        grooves.lineWidth = 0.65
        if !compact { disc.layer.addSublayer(grooves) }
        disc.addSubview(cover)
        cover.clipsToBounds = true
        pin.backgroundColor = .black
        pin.layer.borderColor = UIColor.gray.cgColor
        pin.layer.borderWidth = 1
        if !compact { disc.addSubview(pin) }
        rotationObserver = NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .merge(with: NotificationCenter.default.publisher(for: UIAccessibility.reduceMotionStatusDidChangeNotification))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateRotation() }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.midX
        disc.bounds = bounds
        disc.center = CGPoint(x: bounds.midX, y: bounds.midY)
        sheen.frame = bounds
        sheen.cornerRadius = bounds.midX
        let radius = bounds.width * (compact ? 0.34 : 0.295)
        cover.bounds = CGRect(x: 0, y: 0, width: radius * 2, height: radius * 2)
        cover.center = CGPoint(x: bounds.midX, y: bounds.midY)
        cover.layer.cornerRadius = radius
        guard !compact else { return }
        let path = UIBezierPath()
        for i in 0..<24 {
            let inset = bounds.width * CGFloat(i) / 116
            path.append(UIBezierPath(ovalIn: bounds.insetBy(dx: inset, dy: inset)))
        }
        grooves.frame = bounds
        grooves.path = path.cgPath
        pin.frame = bounds.insetBy(dx: bounds.width * 0.4775, dy: bounds.height * 0.4775)
        pin.layer.cornerRadius = pin.bounds.midX
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateRotation()
    }

    func rotate(_ playing: Bool) {
        self.playing = playing
        updateRotation()
    }

    func matchRotation(of other: VinylView) {
        let transform = other.disc.layer.presentation()?.affineTransform() ?? other.disc.transform
        disc.layer.removeAnimation(forKey: "spin")
        UIView.performWithoutAnimation { disc.transform = transform }
        updateRotation()
    }

    private func updateRotation() {
        let layer = disc.layer
        guard playing, window != nil, !UIAccessibility.isReduceMotionEnabled else {
            guard layer.animation(forKey: "spin") != nil else { return }
            if let current = layer.presentation()?.affineTransform() {
                UIView.performWithoutAnimation { disc.transform = current }
            }
            layer.removeAnimation(forKey: "spin")
            return
        }
        guard layer.animation(forKey: "spin") == nil else { return }
        let angle = atan2(disc.transform.b, disc.transform.a)
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = angle
        spin.toValue = angle + 2 * CGFloat.pi
        spin.duration = 20
        spin.repeatCount = .infinity
        spin.timingFunction = CAMediaTimingFunction(name: .linear)
        layer.add(spin, forKey: "spin")
    }
}

final class PlaybackViewController: UIViewController, UIGestureRecognizerDelegate {
    private let player: Player
    private var subscriptions = Set<AnyCancellable>()
    weak var origin: VinylView?
    var initialCover: UIImage?
    private let sheet = UIView()
    private let scrim = UIView()
    private var expandedCenter = CGPoint.zero
    private var progress: CGFloat = 0
    private var dragStartProgress: CGFloat = 1
    private var horizontalDrag = false
    private var opened = false
    private var closing = false
    private let gradient = CAGradientLayer()
    private let heading = label("正在播放", 15, .medium, .white)
    private let collapse = UIButton(type: .system)
    private let queue = UIButton(type: .system)
    private let vinyl = VinylView()
    private let name = label("", 17, .semibold, .white)
    private let artist = label("", 14, .regular, .lightGray)
    private let heart = UIButton(type: .system)
    private let slider = ProgressSlider()
    private let elapsed = label("0:00", 12, .regular, .lightGray)
    private let total = label("", 12, .regular, .lightGray)
    private let mode = UIButton(type: .system)
    private let previous = UIButton(type: .system)
    private let playBackground = UIView()
    private let play = UIButton(type: .system)
    private let nextButton = UIButton(type: .system)
    private let route = AVRoutePickerView()
    private var seekingID: String?

    init(player: Player) {
        self.player = player
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = .clear
        scrim.backgroundColor = .black
        scrim.isUserInteractionEnabled = false
        sheet.backgroundColor = .black
        sheet.clipsToBounds = true
        sheet.layer.cornerCurve = .continuous
        sheet.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        [scrim, sheet, vinyl].forEach(view.addSubview)
        vinyl.cover.image = initialCover
        gradient.colors = [0x1c1c31, 0x3e2a38, 0x1a131f, 0x0b0a14].map {
            UIColor(red: CGFloat($0 >> 16) / 255, green: CGFloat(($0 >> 8) & 255) / 255,
                    blue: CGFloat($0 & 255) / 255, alpha: 1).cgColor
        }
        sheet.layer.addSublayer(gradient)
        [heading, collapse, queue, name, artist, heart, slider, elapsed, total,
         mode, previous, play, nextButton, route].forEach(sheet.addSubview)
        heading.textAlignment = .center
        total.textAlignment = .right
        elapsed.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        total.font = elapsed.font
        // Keep the original touch target around the smaller play button.
        playBackground.backgroundColor = .white
        playBackground.layer.cornerRadius = 28
        playBackground.isUserInteractionEnabled = false
        sheet.insertSubview(playBackground, belowSubview: play)
        route.tintColor = .white
        route.activeTintColor = .coral
        collapse.symbol("chevron.down", "收起", size: 16, color: .white)
        queue.symbol("list.bullet", "播放列表", size: 16, color: .white)
        previous.symbol("backward.end.fill", "上一首", size: 18, color: .white)
        nextButton.symbol("forward.end.fill", "下一首", size: 18, color: .white)
        collapse.onTap { [weak self] in self?.settle(open: false) }
        queue.onTap { [weak self] in self?.showQueue() }
        previous.onTap { [weak self] in self?.player.step(-1) }
        nextButton.onTap { [weak self] in self?.player.step(1) }
        play.onTap { [weak self] in self?.player.toggle() }
        heart.onTap { [weak self] in
            guard let self, let song = self.player.current else { return }
            self.player.favorite(song)
        }
        mode.showsMenuAsPrimaryAction = true
        mode.accessibilityIdentifier = "playMode"
        updateModeMenu()
        let pull = UIPanGestureRecognizer(target: self, action: #selector(dragToDismiss))
        pull.delegate = self
        view.addGestureRecognizer(pull)
        slider.addTarget(self, action: #selector(changed), for: .valueChanged)
        slider.addTarget(self, action: #selector(finishSeek), for: [.touchUpInside, .touchUpOutside, .primaryActionTriggered])
        slider.addTarget(self, action: #selector(cancelSeek), for: .touchCancel)
        player.$currentID.combineLatest(player.$playing, player.$tracks)
            .receive(on: RunLoop.main).sink { [weak self] _ in self?.refresh() }.store(in: &subscriptions)
        player.$position.sink { [weak self] time in self?.updatePosition(time) }.store(in: &subscriptions)
        refresh()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let safe = view.safeAreaLayoutGuide.layoutFrame
        let width = safe.width
        let inset: CGFloat = 26
        scrim.frame = view.bounds
        sheet.bounds = view.bounds
        sheet.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        gradient.frame = sheet.bounds
        heading.frame = CGRect(x: 76, y: safe.minY, width: width - 152, height: 44)
        collapse.frame = CGRect(x: inset, y: safe.minY, width: 44, height: 44)
        queue.frame = CGRect(x: width - inset - 44, y: safe.minY, width: 44, height: 44)
        let centerY = safe.maxY - (safe.height > 720 ? 76 : 58)
        let spacing = (width - 2 * inset - 44) / 4
        for (i, control) in [mode, previous, play, nextButton, route].enumerated() {
            let size: CGFloat = i == 2 ? 72 : 44
            control.frame = CGRect(x: inset + 22 + CGFloat(i) * spacing - size / 2, y: centerY - size / 2, width: size, height: size)
        }
        playBackground.frame = play.frame.insetBy(dx: 8, dy: 8)
        slider.frame = CGRect(x: inset, y: centerY - 124, width: width - 2 * inset, height: 44)
        elapsed.frame = CGRect(x: inset, y: slider.frame.maxY - 2, width: 100, height: 18)
        total.frame = CGRect(x: width - inset - 100, y: elapsed.frame.minY, width: 100, height: 18)
        name.frame = CGRect(x: inset, y: slider.frame.minY - 65, width: width - 110, height: 24)
        artist.frame = CGRect(x: inset, y: name.frame.maxY + 4, width: width - 110, height: 21)
        heart.frame = CGRect(x: width - inset - 44, y: name.frame.minY + 2, width: 44, height: 44)
        let space = name.frame.minY - heading.frame.maxY
        let diameter = min((width - 2 * inset) * 0.91, space * 0.85)
        vinyl.bounds.size = CGSize(width: diameter, height: diameter)
        expandedCenter = CGPoint(x: width / 2, y: heading.frame.maxY + space / 2)
        render(progress)
    }

    private func updateModeMenu() {
        mode.symbol(player.mode.icon, player.mode.rawValue, size: 17, color: .white)
        mode.menu = UIMenu(title: "播放模式", options: .singleSelection, children: PlayMode.allCases.map { option in
            UIAction(title: option.rawValue, image: UIImage(systemName: option.icon),
                     state: option == player.mode ? .on : .off) { [weak self] _ in
                self?.player.mode = option
                self?.updateModeMenu()
            }
        })
    }

    private func refresh() {
        guard let song = player.current else { return }
        if let seekingID, seekingID != song.id {
            slider.cancelTracking(with: nil)
            self.seekingID = nil
        }
        heading.text = player.queueFolder.map(player.folderName) ?? "正在播放"
        name.text = song.title
        artist.text = song.subtitle
        vinyl.cover.show(song, library: player.library, pixelSize: 700, keepPrevious: true)
        vinyl.rotate(player.playing)
        heart.symbol(song.favorite ? "heart.fill" : "heart", song.favorite ? "取消喜欢" : "喜欢",
                     size: 18, color: song.favorite ? .coral : .white)
        play.symbol(player.playing ? "pause.fill" : "play.fill", player.playing ? "暂停" : "播放", size: 19, color: .black)
        total.text = clockTime(song.duration)
        slider.maximumValue = song.duration
        updatePosition(player.position)
    }

    private func updatePosition(_ time: Double) {
        guard seekingID == nil else { return }
        slider.value = time
        elapsed.text = clockTime(time)
    }

    @objc private func changed() {
        seekingID = player.currentID
        elapsed.text = clockTime(slider.value)
    }

    @objc private func finishSeek() {
        let songID = seekingID
        seekingID = nil
        if songID == player.currentID { player.seek(slider.value) }
    }

    @objc private func cancelSeek() {
        seekingID = nil
        updatePosition(player.position)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        !slider.frame.insetBy(dx: -6, dy: -4).contains(touch.location(in: sheet))
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        guard !closing, seekingID == nil, presentedViewController == nil else { return false }
        let velocity = pan.velocity(in: view)
        let horizontal = abs(velocity.x) > abs(velocity.y)
        guard (horizontal ? velocity.x : velocity.y) > 0 else { return false }
        horizontalDrag = horizontal
        return true
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        vinyl.rotate(player.playing)
        guard !opened else { return }
        opened = true
        if let origin { vinyl.matchRotation(of: origin) }
        origin?.alpha = 0
        settle(open: true)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        vinyl.rotate(false)
        if isBeingDismissed { origin?.alpha = 1 }
    }

    // Both gestures drive the same downward transition into the mini player.
    private func render(_ amount: CGFloat) {
        progress = amount
        let distance = 1 - amount
        let reduced = UIAccessibility.isReduceMotionEnabled
        scrim.alpha = 0.46 * amount
        sheet.alpha = reduced ? amount : 1
        sheet.layer.cornerRadius = min(32, distance * 160)
        sheet.transform = CGAffineTransform(translationX: 0, y: reduced ? 0 : distance * view.bounds.height)
        let bar = MiniPlayer.barFrame(in: view)
        let source = origin.map { $0.convert($0.bounds, to: view) }
            ?? CGRect(x: bar.minX, y: bar.minY, width: bar.height, height: bar.height)
        let ratio = source.width / max(1, vinyl.bounds.width)
        let scale = reduced ? 1 : ratio + (1 - ratio) * amount
        vinyl.center = reduced ? expandedCenter : CGPoint(
            x: expandedCenter.x + distance * (source.midX - expandedCenter.x),
            y: expandedCenter.y + distance * (source.midY - expandedCenter.y))
        vinyl.transform = CGAffineTransform(scaleX: scale, y: scale)
        vinyl.alpha = reduced ? amount : 1
        if UIView.inheritedAnimationDuration == 0 {
            setHeaderOpacity(min(1, max(0, (amount - 0.65) / 0.3)))
        }
    }

    private func setHeaderOpacity(_ opacity: CGFloat) {
        [heading, collapse, queue].forEach { $0.alpha = opacity }
    }

    private func settle(open: Bool, speed: CGFloat = 0) {
        guard !closing else { return }
        closing = !open
        let remaining = open ? 1 - progress : progress
        let duration = UIAccessibility.isReduceMotionEnabled ? 0.16 :
            max(0.16, min(open ? 0.43 : 0.36, remaining * 0.34 + 0.08 - min(abs(speed) / 18000, 0.1)))
        let target: CGFloat = open ? 1 : 0
        // On the way up the disc passes through the header; reveal the text once it clears.
        let delay = open && progress < 0.6 ? duration * 0.65 : 0
        UIView.animate(withDuration: duration * 0.28, delay: delay,
                       options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.setHeaderOpacity(target)
        }
        let curve: UIView.AnimationOptions = open && progress < 0.1 ? .curveEaseInOut : .curveEaseOut
        UIView.animate(withDuration: duration, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, curve]) {
            self.render(target)
        } completion: { _ in
            if !open {
                self.origin?.matchRotation(of: self.vinyl)
                self.origin?.alpha = 1
                self.dismiss(animated: false)
            }
        }
    }

    @objc private func dragToDismiss(_ pan: UIPanGestureRecognizer) {
        let extent = max(1, horizontalDrag ? view.bounds.width : view.bounds.height)
        switch pan.state {
        case .began:
            let current = sheet.layer.presentation() ?? sheet.layer
            dragStartProgress = UIAccessibility.isReduceMotionEnabled
                ? CGFloat(current.opacity)
                : 1 - current.transform.m42 / max(1, view.bounds.height)
            [sheet, vinyl, scrim, heading, collapse, queue].forEach { $0.layer.removeAllAnimations() }
            fallthrough
        case .changed:
            let translation = pan.translation(in: view)
            let distance = horizontalDrag ? translation.x : translation.y
            render(min(1, max(0, dragStartProgress - distance / extent)))
        case .ended:
            let speed = pan.velocity(in: view)
            let velocity = horizontalDrag ? speed.x : speed.y
            let distance = (1 - progress) * extent
            let threshold = horizontalDrag ? extent * 0.3 : min(150, extent * 0.2)
            let dismiss = velocity > 750 && distance > 22 || distance > threshold && velocity > -400
            settle(open: !dismiss, speed: velocity)
        case .cancelled, .failed:
            settle(open: true)
        default: break
        }
    }

    private func showQueue() {
        let list = QueueViewController(player: player)
        let nav = UINavigationController(rootViewController: list)
        nav.overrideUserInterfaceStyle = .dark
        nav.sheetPresentationController?.detents = [.medium(), .large()]
        present(nav, animated: true)
    }
}

private final class QueueViewController: UITableViewController {
    private let player: Player
    private var tracks: [Track] = []
    private var subscriptions = Set<AnyCancellable>()

    init(player: Player) {
        self.player = player
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidLoad() {
        super.viewDidLoad()
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "完成", primaryAction: UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        })
        player.$queue.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] _ in
            guard let self else { return }
            let lookup = Dictionary(uniqueKeysWithValues: self.player.tracks.map { ($0.id, $0) })
            self.tracks = self.player.queue.compactMap { lookup[$0] }
            self.title = "播放列表 · \(self.tracks.count)"
            self.tableView.reloadData()
        }.store(in: &subscriptions)
        player.$currentID.removeDuplicates().dropFirst().receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshHighlight() }.store(in: &subscriptions)
    }

    private func refreshHighlight() {
        UIView.performWithoutAnimation {
            for path in tableView.indexPathsForVisibleRows ?? [] {
                guard tracks.indices.contains(path.row), let cell = tableView.cellForRow(at: path),
                      var config = cell.contentConfiguration as? UIListContentConfiguration else { continue }
                let color: UIColor = tracks[path.row].id == player.currentID ? .coral : .label
                guard config.textProperties.color != color else { continue }
                config.textProperties.color = color
                cell.contentConfiguration = config
            }
        }
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { tracks.count }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let track = tracks[indexPath.row]
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        var config = cell.defaultContentConfiguration()
        config.text = track.title
        config.textProperties.numberOfLines = 1
        config.textProperties.color = player.currentID == track.id ? .coral : .label
        config.image = player.library.thumbnail(track)
        config.imageProperties.maximumSize = CGSize(width: 40, height: 40)
        config.imageProperties.cornerRadius = 7
        cell.contentConfiguration = config
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        player.select(tracks[indexPath.row], in: tracks, folder: player.queueFolder)
        dismiss(animated: false)
    }
}
