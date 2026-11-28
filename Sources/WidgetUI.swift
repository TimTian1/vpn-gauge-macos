import AppKit
import CoreGraphics

enum ClashMiSetupAction {
    case connect, reselect

    var title: String { self == .connect ? "连接 Clash Mi" : "重选配置" }
}

struct WidgetSnapshot: Equatable {
    var status = "正在连接…"
    var upload = "—"
    var download = "—"
    var latency = "—"
    var upCapacity = "—"
    var downCapacity = "—"
    var total = "—"
    var busy = false
    var retry = false
    var canTest = true
    var setupAction: ClashMiSetupAction?
    var choosingConfig = false
    var samplingSeconds = 1
    var timestamp = ""
    var latencyDetail = "经代理到 Cloudflare 的 HTTPS 请求往返；不含握手"
    var downSamples: [TrendPoint] = []
    var upSamples: [TrendPoint] = []
}

private enum Palette {
    private static func adaptive(light: UInt32, dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                           green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
    }

    static let background = adaptive(light: 0xF7F8F7, dark: 0x171C20)
    static let foreground = adaptive(light: 0x1D262A, dark: 0xF0F4F4)
    static let muted = adaptive(light: 0x566368, dark: 0xA6B4B8)
    static let download = adaptive(light: 0x006957, dark: 0x82E1C4)
    static let upload = adaptive(light: 0x28548F, dark: 0xA0C6F7)
    static let rule = adaptive(light: 0xD5DCDA, dark: 0x394246)
    static let button = adaptive(light: 0xE1EAE7, dark: 0x31433E)
    static let pressed = adaptive(light: 0xCBDDD6, dark: 0x455F55)
}

// Noninteractive labels let a drag begin anywhere in the panel except the button.
private final class Label: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class WidgetFace: NSView {
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let outline = NSBezierPath(roundedRect: rect, xRadius: 17, yRadius: 17)
        Palette.background.setFill()
        outline.fill()
        Palette.rule.setStroke()
        outline.stroke()
        let dividers = NSBezierPath()
        for y: CGFloat in [150.5, 211.5] {
            dividers.move(to: NSPoint(x: 17, y: y))
            dividers.line(to: NSPoint(x: bounds.width - 17, y: y))
        }
        dividers.stroke()
    }
}

private final class Sparkline: NSView {
    let ink: NSColor
    var samples: [TrendPoint] = [] {
        didSet {
            if oldValue != samples &&
                (samples.contains { $0.value != nil } || oldValue.contains { $0.value != nil }) {
                needsDisplay = true
            }
        }
    }

    init(frame: NSRect, ink: NSColor, name: String) {
        self.ink = ink
        super.init(frame: frame)
        toolTip = name + " · 最近 60 秒，每个点为该次采样间隔的平均速率，按该方向峰值缩放"
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(name + "，最近 60 秒")
    }

    required init?(coder: NSCoder) { nil }
    override var mouseDownCanMoveWindow: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let area = bounds.insetBy(dx: 1, dy: 2)
        let baseline = NSBezierPath()
        baseline.move(to: NSPoint(x: area.minX, y: area.minY))
        baseline.line(to: NSPoint(x: area.maxX, y: area.minY))
        Palette.rule.withAlphaComponent(0.7).setStroke()
        baseline.lineWidth = 0.65
        baseline.stroke()

        let values = samples.compactMap(\.value).filter { $0.isFinite && $0 >= 0 }
        guard let peak = values.max() else { return }
        let scale = max(peak, 1)
        var segment: [NSPoint] = []
        func drawSegment() {
            guard let first = segment.first, let last = segment.last else { return }
            let outline = NSBezierPath()
            outline.move(to: first)
            for point in segment.dropFirst() { outline.line(to: point) }
            let areaPath = outline.copy() as! NSBezierPath
            areaPath.line(to: NSPoint(x: last.x, y: area.minY))
            areaPath.line(to: NSPoint(x: first.x, y: area.minY))
            areaPath.close()
            ink.withAlphaComponent(0.11).setFill()
            areaPath.fill()
            ink.setStroke()
            outline.lineWidth = 1.45
            outline.lineJoinStyle = .round
            outline.lineCapStyle = .round
            outline.stroke()
            if segment.count == 1 {
                ink.setFill()
                NSBezierPath(ovalIn: NSRect(x: first.x - 1, y: first.y - 1, width: 2, height: 2)).fill()
            }
            segment.removeAll(keepingCapacity: true)
        }
        for sample in samples {
            guard let value = sample.value, value.isFinite, value >= 0 else { drawSegment(); continue }
            let x = area.minX + CGFloat(1 - sample.age / 60) * area.width
            segment.append(NSPoint(x: x, y: area.minY + area.height * CGFloat(value / scale)))
        }
        drawSegment()
    }
}

private final class SpeedButton: NSButton {
    private var hover = false
    private var hoverArea: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) { hover = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hover = false; needsDisplay = true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
        let active = isEnabled && (hover || isHighlighted)
        (active ? Palette.pressed : Palette.button).setFill()
        shape.fill()
        let title = NSAttributedString(string: self.title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: isEnabled ? Palette.foreground : Palette.muted
        ])
        let size = title.size()
        title.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
    }
}

private final class DesktopPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class WidgetUI: NSResponder, NSWindowDelegate, NSMenuDelegate {
    var onSpeedTest: (() -> Void)?
    var onClashMiSetup: (() -> Void)?
    var onRefresh: (() -> Void)?
    var onShowDiagnostics: (() -> Void)?
    var onQuit: (() -> Void)?

    private static let size = NSSize(width: 408, height: 255)
    private static let originKey = "VPNGauge.widgetOrigin"
    private static let floatingKey = "VPNGauge.alwaysOnTop"
    private let panel: DesktopPanel
    private let face: WidgetFace
    private let statusItem: NSStatusItem
    private let status = Label()
    private let down = Label()
    private let up = Label()
    private let delay = Label()
    private let downCapacity = Label()
    private let upCapacity = Label()
    private let total = Label()
    private let timestamp = Label()
    private let downGraph = Sparkline(frame: NSRect(x: 18, y: 111, width: 177, height: 27),
                                      ink: Palette.download, name: "下载趋势")
    private let upGraph = Sparkline(frame: NSRect(x: 214, y: 111, width: 175, height: 27),
                                    ink: Palette.upload, name: "上传趋势")
    private let testButton = SpeedButton()
    private var previousSnapshot: WidgetSnapshot?
    private var revealTimer: Timer?
    private var initializedPosition = false

    private var alwaysOnTop: Bool {
        UserDefaults.standard.bool(forKey: Self.floatingKey)
    }

    required init?(coder: NSCoder) { fatalError("WidgetUI uses a programmatic interface") }

    override init() {
        let rect = NSRect(origin: .zero, size: Self.size)
        face = WidgetFace(frame: rect)
        panel = DesktopPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        panel.delegate = self
        panel.title = "VPN 网络监测"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        panel.contentView = face

        addLabel(Label(), "VPN 网络监测", x: 16, y: 12, width: 120, height: 21,
                 size: 15, color: Palette.foreground, weight: .semibold)
        addLabel(status, "", x: 140, y: 15, width: 251, height: 16,
                 size: 11, color: Palette.muted, alignment: .right)

        for (name, x, field, color) in [("实时下载", 16.0, down, Palette.download),
                                        ("实时上传", 212.0, up, Palette.upload)] {
            addLabel(Label(), name, x: x, y: 47, width: 180, height: 17,
                     size: 11, color: Palette.muted, weight: .medium)
            addLabel(field, "", x: x, y: 66, width: 181, height: 39,
                     size: 30, color: color, weight: .medium, digits: true)
            field.setAccessibilityLabel(name)
        }
        face.addSubview(downGraph)
        face.addSubview(upGraph)

        for (name, x, field) in [("延迟", 16.0, delay), ("下载带宽", 145.0, downCapacity),
                                 ("上传带宽", 275.0, upCapacity)] {
            addLabel(Label(), name, x: x, y: 161, width: 124, height: 15, size: 10.5, color: Palette.muted)
            addLabel(field, "", x: x, y: 179, width: 122, height: 25,
                     size: 17, color: Palette.foreground, weight: .medium, digits: true)
            field.setAccessibilityLabel(name)
        }

        addLabel(total, "", x: 16, y: 226, width: 151, height: 18, size: 11, color: Palette.muted)
        addLabel(timestamp, "", x: 166, y: 226, width: 123, height: 18, size: 11, color: Palette.muted,
                 alignment: .right)
        testButton.frame = NSRect(x: 299, y: 220, width: 91, height: 27)
        testButton.isBordered = false
        testButton.title = "测 VPN 带宽"
        testButton.setAccessibilityLabel("测试 VPN 上传和下载带宽")
        testButton.toolTip = "通过 VPN 下载和上传测试数据，估算当前可用带宽"
        testButton.target = self
        testButton.action = #selector(primaryAction)
        face.addSubview(testButton)

        if let button = statusItem.button {
            if let icon = NSImage(systemSymbolName: "arrow.up.arrow.down", accessibilityDescription: "VPN 网络监测") {
                icon.isTemplate = true
                button.image = icon
            } else {
                button.title = "↕"
            }
            button.toolTip = "VPN 网络监测"
        }
        statusItem.menu = makeMenu()
        face.menu = makeMenu()
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        render(WidgetSnapshot())
    }

    private func addLabel(_ field: Label, _ value: String, x: CGFloat, y: CGFloat, width: CGFloat,
                          height: CGFloat, size: CGFloat, color: NSColor, weight: NSFont.Weight = .regular,
                          digits: Bool = false, alignment: NSTextAlignment = .left) {
        field.frame = NSRect(x: x, y: y, width: width, height: height)
        field.font = digits ? .monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
        field.isEditable = false
        field.isSelectable = false
        field.isBordered = false
        field.drawsBackground = false
        field.alignment = alignment
        field.textColor = color
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.stringValue = value
        face.addSubview(field)
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        let items: [(String, Selector)] = [
            ("显示组件", #selector(reveal)),
            ("始终置顶", #selector(toggleAlwaysOnTop)),
            ("测试 VPN 带宽", #selector(requestTest)),
            ("刷新监测", #selector(requestRefresh)),
            ("选择 Clash Mi 配置…", #selector(requestSetup)),
            ("查看诊断日志", #selector(showDiagnostics)),
            ("退出 VPN 网络监测", #selector(requestQuit))
        ]
        for (index, pair) in items.enumerated() {
            if index == 2 || pair.1 == #selector(requestQuit) { menu.addItem(.separator()) }
            let item = NSMenuItem(title: pair.0, action: pair.1, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let snapshot = previousSnapshot
        menu.item(withTitle: "测试 VPN 带宽")?.isEnabled = snapshot?.canTest == true &&
            snapshot?.busy == false && snapshot?.choosingConfig == false
        menu.item(withTitle: "选择 Clash Mi 配置…")?.isEnabled = snapshot?.busy == false && snapshot?.choosingConfig == false
        menu.item(withTitle: "始终置顶")?.state = alwaysOnTop ? .on : .off
    }

    func show() {
        if !initializedPosition, let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            var origin = NSPoint(x: visible.maxX - Self.size.width - 22, y: visible.maxY - Self.size.height - 22)
            if let saved = UserDefaults.standard.string(forKey: Self.originKey) {
                origin = NSPointFromString(saved)
            }
            panel.setFrameOrigin(origin)
            screensChanged()
            initializedPosition = true
        }
        applyWindowLevel()
        panel.orderFrontRegardless()
    }

    @objc private func screensChanged() {
        let current = panel.frame
        // Prefer the display containing most of the widget after a display rearrangement.
        let screen = NSScreen.screens.max { a, b in
            let left = current.intersection(a.visibleFrame)
            let right = current.intersection(b.visibleFrame)
            return left.width * left.height < right.width * right.height
        }
        guard let target = (screen?.visibleFrame.intersects(current) == true ? screen : NSScreen.main) else { return }
        let bounds = target.visibleFrame
        let x = max(bounds.minX, min(current.minX, bounds.maxX - current.width))
        let y = max(bounds.minY, min(current.minY, bounds.maxY - current.height))
        if x != current.minX || y != current.minY { panel.setFrameOrigin(NSPoint(x: x, y: y)) }
    }

    func windowDidMove(_ notification: Notification) {
        if initializedPosition {
            UserDefaults.standard.set(NSStringFromPoint(panel.frame.origin), forKey: Self.originKey)
        }
    }

    private func applyWindowLevel() {
        let desktop = Int(CGWindowLevelForKey(.desktopIconWindow)) + 1
        panel.level = alwaysOnTop ? .floating : NSWindow.Level(rawValue: desktop)
    }

    @objc func reveal() {
        revealTimer?.invalidate()
        screensChanged()
        panel.level = .floating
        panel.orderFrontRegardless()
        if !alwaysOnTop {
            revealTimer = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.applyWindowLevel() }
            }
        }
    }

    @objc private func toggleAlwaysOnTop() {
        revealTimer?.invalidate()
        UserDefaults.standard.set(!alwaysOnTop, forKey: Self.floatingKey)
        applyWindowLevel()
        panel.orderFrontRegardless()
    }

    @objc private func primaryAction() {
        guard testButton.isEnabled else { return }
        if previousSnapshot?.setupAction != nil { requestSetup() }
        else { requestTest() }
    }

    @objc private func requestTest() {
        guard let snapshot = previousSnapshot, snapshot.canTest, !snapshot.busy, !snapshot.choosingConfig else { return }
        onSpeedTest?()
    }

    @objc private func requestSetup() {
        guard let snapshot = previousSnapshot, !snapshot.busy, !snapshot.choosingConfig else { return }
        onClashMiSetup?()
    }

    @objc private func requestRefresh() { onRefresh?() }
    @objc private func showDiagnostics() { onShowDiagnostics?() }
    @objc private func requestQuit() { onQuit?() }

    // The numeric part stays prominent while long units such as Mbit/s fit at a smaller size.
    private func setMetric(_ field: Label, value: String) {
        guard let font = field.font, let color = field.textColor else { return }
        let parts = value.split(whereSeparator: { $0.isWhitespace })
        guard parts.count == 2, parts[0].contains(where: { $0.isNumber }) else {
            field.stringValue = value
            field.toolTip = value
            return
        }
        let result = NSMutableAttributedString(string: String(parts[0]), attributes: [.font: font, .foregroundColor: color])
        let unitFont = NSFont.systemFont(ofSize: max(10, font.pointSize * 0.48), weight: .medium)
        result.append(NSAttributedString(string: " " + parts[1], attributes: [.font: unitFont, .foregroundColor: color]))
        field.attributedStringValue = result
        field.toolTip = value
    }

    func render(_ snapshot: WidgetSnapshot) {
        let old = previousSnapshot
        guard old != snapshot else { return }
        previousSnapshot = snapshot
        if old?.downSamples != snapshot.downSamples { downGraph.samples = snapshot.downSamples }
        if old?.upSamples != snapshot.upSamples { upGraph.samples = snapshot.upSamples }
        if old?.timestamp != snapshot.timestamp {
            timestamp.stringValue = snapshot.timestamp
            timestamp.toolTip = snapshot.timestamp
        }
        let enabled = (snapshot.setupAction != nil || snapshot.canTest) && !snapshot.busy && !snapshot.choosingConfig
        let title: String
        if snapshot.choosingConfig { title = "选择配置中…" }
        else if let setup = snapshot.setupAction { title = setup.title }
        else if snapshot.busy { title = "测速中…" }
        else { title = snapshot.retry ? "重新测速" : "测 VPN 带宽" }
        if testButton.isEnabled != enabled || testButton.title != title {
            testButton.isEnabled = enabled
            testButton.title = title
            testButton.needsDisplay = true
        }
        if old == nil || old?.canTest != snapshot.canTest || old?.setupAction != snapshot.setupAction {
            if let setup = snapshot.setupAction {
                testButton.setAccessibilityLabel(setup.title)
                testButton.toolTip = "选择 Clash Mi 的 service.json，允许组件读取连接配置"
            } else {
                testButton.setAccessibilityLabel("测试 VPN 上传和下载带宽")
                testButton.toolTip = snapshot.canTest ? "通过 VPN 下载和上传测试数据，估算当前可用带宽" : "等待可验证的 VPN 连接"
            }
        }
        if old?.status != snapshot.status { status.stringValue = snapshot.status }
        if old?.status != snapshot.status || old?.samplingSeconds != snapshot.samplingSeconds {
            let hint = "当前每 " + String(snapshot.samplingSeconds) + " 秒采样"
            status.toolTip = snapshot.status + " · " + hint
            status.setAccessibilityHelp(hint)
            statusItem.button?.toolTip = "VPN 网络监测 · " + hint
        }
        if old?.download != snapshot.download { setMetric(down, value: snapshot.download) }
        if old?.upload != snapshot.upload { setMetric(up, value: snapshot.upload) }
        if old?.latency != snapshot.latency { setMetric(delay, value: snapshot.latency) }
        if old?.latencyDetail != snapshot.latencyDetail || old?.latency != snapshot.latency {
            delay.toolTip = snapshot.latencyDetail
            delay.setAccessibilityHelp(snapshot.latencyDetail)
        }
        if old?.downCapacity != snapshot.downCapacity { setMetric(downCapacity, value: snapshot.downCapacity) }
        if old?.upCapacity != snapshot.upCapacity { setMetric(upCapacity, value: snapshot.upCapacity) }
        if old?.total != snapshot.total {
            total.stringValue = "累计流量  " + snapshot.total
            total.toolTip = total.stringValue
        }
    }
}
