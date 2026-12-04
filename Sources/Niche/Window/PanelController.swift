import AppKit
import SwiftUI

/// 统一面板宿主:瞬态(hover 用完即走)与常驻(Pin)是**同一个** `NichePanel` 的两种行为,
/// 不是两套窗口、也不是两套代码 —— Pin 只翻 `WindowMode`(焦点/监听策略),**frame 一字节不动**。
///
/// 替代了旧的 NotchExpansion(DNK 黑底刘海板,吞玻璃)+ PinnedPanelController(另一个 titled 窗)。
///
/// - 尺寸:用户宽高偏好与列/行数解耦；窄屏只做安全夹取，列数由真实宽度与图标大小派生。
/// - 瞬态:从刘海下方"长出来"(frame 动画)+ 鼠标离开"面板↔刘海"走廊即收。
/// - 常驻:就地变 floating、可激活、可拖动(detach);不长出、不改尺寸。
@MainActor
final class PanelController {
    /// 呼出来源只影响普通动态效果的节奏。拖着文件靠近时窗口要更快迎上,不能把来源标记
    /// 在接线层丢掉后与 hover 共用一套 300ms 动画。
    enum PresentationSource {
        case standard
        case draggingFile
    }

    /// 把无障碍与触发来源收口成可单测的动画合同,避免以后只改时长又把 Reduce Motion
    /// 退化成“更快地做完整位移动画”。
    struct AnimationPlan: Equatable {
        let duration: TimeInterval
        let animatesFrame: Bool
    }

    static func presentationAnimation(source: PresentationSource, reduceMotion: Bool) -> AnimationPlan {
        if reduceMotion { return AnimationPlan(duration: MotionTokens.reducedPresentFade, animatesFrame: false) }
        let duration = source == .draggingFile ? MotionTokens.panelPresentDragging : MotionTokens.panelPresent
        return AnimationPlan(duration: duration, animatesFrame: true)
    }

    static func dismissalAnimation(reduceMotion: Bool) -> AnimationPlan {
        AnimationPlan(
            duration: reduceMotion ? MotionTokens.reducedDismissFade : MotionTokens.panelDismiss,
            animatesFrame: !reduceMotion
        )
    }

    private(set) var panel: NichePanel?
    private let model: PanelModel
    private let motion: MotionPreferences
    private let actions: PanelActions
    private let edge = EdgeMetrics.standard
    /// 当前窗口宽度：每次瞬态呈现按触发屏 visibleFrame 解析，Pin 后保持不变。
    private var panelWidth: CGFloat
    private var panelHeight: CGFloat

    /// 瞬态下鼠标离开"面板↔刘海"走廊(宿主据此过 AutoHideCoordinator 抑制判定后收回)。
    var onMouseExitedTransient: (() -> Void)?

    nonisolated(unsafe) private var mouseMonitors: [Any] = []
    /// 面板键盘权威:本地 keyDown monitor(先于响应链收到事件)。面板可见即装,收回即卸。
    /// 取代旧的 SwiftUI 面板级 `.onKeyPress` —— 后者在「父视图聚焦 vs Table 抢焦点」两态行为不一致
    /// (列表 ↑↓ 跳行 #1、空格被 Table 吞 #2/#22)。monitor 与 SwiftUI 焦点无关,行为确定。
    nonisolated(unsafe) private var keyMonitor: Any?
    /// 重命名「点外部提交」权威:本地 leftMouseDown monitor(键盘 monitor 的鼠标镜像)。重命名进行
    /// 中点输入框之外 → 先让输入框失焦(makeFirstResponder(nil) → 提交),事件继续走选中。与 keyMonitor
    /// 同生命周期(面板可见即装,收回即卸)。只看 app 本地事件:点真正面板外由窗口 resignKey 自动提交。
    nonisolated(unsafe) private var renameClickMonitor: Any?
    /// type-ahead 键入跳选缓冲(键盘单一权威持有;吃掉可见字符,避免列表态原生 NSTableView
    /// 的 type-select 与之双权威打架)。
    private var typeAhead = TypeAheadBuffer()
    private var leaveWorkItem: DispatchWorkItem?
    /// 瞬态 keep-alive 区域基准(面板 frame ∪ 此矩形);防 hover-收-再 hover 闪烁。
    /// 贴锚(刘海/热角/边缘)时=锚的走廊矩形(连成走廊);脱离锚(unpin)时=面板自身。
    private var anchorRect: CGRect = .zero
    /// 本次呈现的锚点(触发源在哪面板从哪长出):驱动收回细条方向 + relayout 生长方向 + 玻璃钉边。
    /// unpin 后置 nil(面板已脱离边缘,收起只淡出不飞回)。
    private var lastAnchor: PanelAnchor?
    /// 淡出竞态守卫:每次显示自增;hide 淡出回调若被新一次显示抢占(代次不符)则放弃 orderOut。
    private var showGeneration = 0
    private var isHiding = false
    /// 瞬态生长动画进行中:抑制 relayoutSize,避免偏好更新与展开动画相互覆盖。
    private var isPresenting = false
    /// 窗面玻璃:**不直接当 contentView**(那样会随窗口逐帧 resize → NSGlassEffectView 自带液态
    /// morph,呼出动画又慢又横扫)。改作 clipsToBounds 容器内的顶部锚定子视图,尺寸固定、只被裁切
    /// 露出 → 玻璃 bounds 全程不变,无 morph(见 ensurePanel / snapGlass / presentTransient)。
    private var glass: NSGlassEffectView?

    init(model: PanelModel, motion: MotionPreferences, actions: PanelActions) {
        self.model = model
        self.motion = motion
        self.actions = actions
        panelWidth = model.preferredPanelWidth
        panelHeight = model.preferredPanelHeight
    }

    /// 兜底:controller 释放时若 monitor 仍在,移除避免泄漏(直接访问存储属性 + nonisolated
    /// removeMonitor,不触碰 @MainActor 方法 —— 守 CLAUDE.md deinit 红线)。
    deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let renameClickMonitor { NSEvent.removeMonitor(renameClickMonitor) }
        mouseMonitors.forEach { NSEvent.removeMonitor($0) }
    }

    var isVisible: Bool { panel?.isVisible ?? false }
    var mode: WindowMode { panel?.mode ?? .transient }
    /// “已呈现”不含收回动画中:菜单栏点按会先让面板 resignKey→进入 hide,菜单 action 随后才到;
    /// 若把 isHiding 仍算 shown,「呼出 Niche」会误判无需动作,最终继续收掉。排除后 present 可用
    /// showGeneration 正常中断旧 hide completion,把窗口叫回来。
    var isTransientShown: Bool { isVisible && mode == .transient && !isHiding }

    /// 瞬态已展开且**不在收回动画中**时的(锚点, 所在屏 frame);其余情况 nil(收回中重触发是
    /// 「把面板叫回来」,不算已展开——presentTransient 的 showGeneration 抢占本就支持中断收回)。
    /// 供宿主喂给 `PanelAnchor.shouldSwallowTrigger` 做触发去重:锚点携带值不含屏幕身份
    /// (异屏同侧/同角区分不了),必须连同呈现时的屏 frame 一起比对。anchor 为 nil = 脱锚
    /// (unpin 回瞬态后)的浮面板。
    var activeTransient: (anchor: PanelAnchor?, screenFrame: CGRect)? {
        guard isTransientShown, !isHiding else { return nil }
        return (lastAnchor, presentedScreenFrame)
    }
    private var presentedScreenFrame: CGRect = .zero

    private var gridColumns: Int {
        PanelGridGeometry.columnCount(panelWidth: panelWidth, iconSize: model.iconSize, edge: edge)
    }

    /// 偏好变化后按当前屏幕重算宽高。宽高是独立点数；列数只在真实宽度确定后派生。
    /// 贴锚瞬态重新按锚点定位；Pin/脱锚窗口保持左上角，避免用户拖动后位置漂移。
    func relayoutSize() {
        guard let panel, panel.isVisible, !isHiding, !isPresenting else { return }
        guard let screen = panel.screen ?? NSScreen.main else { return }
        let newWidth = PanelGridGeometry.panelWidth(
            preferredWidth: model.preferredPanelWidth,
            visibleWidth: screen.visibleFrame.width,
            edge: edge
        )
        let newHeight = PanelGridGeometry.panelHeight(
            preferredHeight: model.preferredPanelHeight,
            visibleHeight: screen.visibleFrame.height,
            edge: edge
        )
        let frame = panel.frame
        guard abs(frame.width - newWidth) > 1 || abs(frame.height - newHeight) > 1 else { return }
        panelWidth = newWidth
        panelHeight = newHeight
        model.columns = gridColumns
        let newFrame: NSRect
        if let lastAnchor, panel.mode == .transient {
            newFrame = lastAnchor.targetFrame(
                panelSize: CGSize(width: newWidth, height: newHeight),
                visible: screen.visibleFrame
            )
            anchorRect = lastAnchor.corridorRect(target: newFrame, screenFrame: screen.frame)
        } else {
            let visible = screen.visibleFrame
            let x = min(max(frame.minX, visible.minX), visible.maxX - newWidth)
            let y = min(max(frame.maxY - newHeight, visible.minY), visible.maxY - newHeight)
            newFrame = NSRect(x: x, y: y, width: newWidth, height: newHeight)
        }
        snapGlass(toContentHeight: newFrame.height)
        if motion.reduceMotion {
            panel.setFrame(newFrame, display: true)
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = MotionTokens.panelLayout
                ctx.timingFunction = CAMediaTimingFunction(name: MotionTokens.layoutCurve)
                panel.animator().setFrame(newFrame, display: true)
            }
        }
    }

    // MARK: - 显示 / 收起

    /// 呼出瞬态:面板从锚点(刘海/热角/边缘)处"长出来"(nonactivating 取键焦点做导航但不抢前台)
    /// + 起鼠标离开监听。锚点决定目标位置、生长细条方向与走廊(见 PanelAnchor)。
    func presentTransient(anchor: PanelAnchor, on screen: NSScreen, itemCount _: Int,
                          source: PresentationSource = .standard) {
        // 先按触发屏幕解析宽度，再创建/重排面板：异屏可见区不同时不沿用旧屏宽度。
        panelWidth = PanelGridGeometry.panelWidth(
            preferredWidth: model.preferredPanelWidth,
            visibleWidth: screen.visibleFrame.width,
            edge: edge
        )
        panelHeight = PanelGridGeometry.panelHeight(
            preferredHeight: model.preferredPanelHeight,
            visibleHeight: screen.visibleFrame.height,
            edge: edge
        )
        model.columns = gridColumns   // 在取键前就与真实网格一致，避免首个方向键按旧列数跳。
        let panel = ensurePanel()
        showGeneration += 1
        isHiding = false
        startKeyMonitor()
        panel.mode = .transient
        let size = CGSize(width: panelWidth, height: panelHeight)
        let target = anchor.targetFrame(panelSize: size, visible: screen.visibleFrame)
        // 窗口当前在别的屏:新屏建立 surface 期间画面不可见,动画若立即起跑会丢掉前半段
        // (实测约 45ms/0.16s,可见部分只剩一半)。单屏窗口 surface 已在屏上,无需等待。
        let needsScreenSwitch = panel.screen != screen
        lastAnchor = anchor
        presentedScreenFrame = screen.frame   // 触发去重要连屏幕身份一起比(见 activeTransient)
        anchorRect = anchor.corridorRect(target: target, screenFrame: screen.frame)
        // Reduce Motion 必须真正降级为淡入:直接落到目标 frame,禁止只是把完整几何伸缩加速。
        // 普通模式才从贴锚细条长出;拖拽来源沿用空间连续性,但用更短节奏迎上。
        let animation = Self.presentationAnimation(source: source, reduceMotion: motion.reduceMotion)
        if !animation.animatesFrame {
            panel.setFrame(target, display: false)
        } else {
            panel.setFrame(anchor.collapsedFrame(target: target), display: false)
        }
        snapGlass(toContentHeight: target.height)   // 玻璃先到目标尺寸,窗口长大只是裁切露出(无 morph)
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        if needsScreenSwitch {
            // 先把 collapsed 首帧真正画出来,再让动画接管;否则动画在不可见的 40ms 里空转。
            panel.displayIfNeeded()
            panel.contentView?.displayIfNeeded()
        }
        panel.makeKey()
        isPresenting = true   // 生长动画期间抑制 relayout,避免与展开动画打架(#14)
        let gen = showGeneration
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = animation.duration
            ctx.timingFunction = CAMediaTimingFunction(name: MotionTokens.presentCurve)
            if animation.animatesFrame { panel.animator().setFrame(target, display: true) }
            panel.animator().alphaValue = 1
        }, completionHandler: { [weak self] in
            // AppKit 在主线程回调动画 completion;assumeIsolated 显式声明这一前提。
            MainActor.assumeIsolated {
                // 代次守卫(与 hide completion 对称):动画中被新一轮 present 抢占时,过期 completion
                // 不得提前清掉新回合的 isPresenting,否则 relayout 会在新动画中途改 frame 打架。
                guard let self, gen == self.showGeneration else { return }
                self.isPresenting = false
            }
        })
        startMouseLeaveMonitor()
    }

    /// 复现常驻(全局快捷键再次呼出已 pin 的窗):就地 orderFront + 激活,不长出、不改尺寸/位置。
    func revealPinned() {
        let panel = ensurePanel()
        showGeneration += 1
        isHiding = false
        startKeyMonitor()
        panel.mode = .pinned
        // 离屏自救:拖到外接屏后拔屏,frame 可能整窗落在所有屏可视区外 ——"显示了"但看不见,
        // 且 pin 态不动 frame,用户无任何路径把它拽回来。回拉到鼠标所在屏(无则主屏)中央。
        if !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(panel.frame) }) {
            let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
            if let vf = screen?.visibleFrame {
                panel.setFrameOrigin(NSPoint(x: vf.midX - panel.frame.width / 2,
                                             y: vf.midY - panel.frame.height / 2))
            }
        }
        panel.alphaValue = 1
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 收起:瞬态**几何收回刘海**(与 present 长出对称)+ 淡出;常驻(脱离刘海)仅淡出。
    /// 收回时**不动玻璃**——玻璃仍是满尺寸顶部锚定,窗口缩成刘海小条只是容器从底部裁掉玻璃、向刘海口
    /// 收拢,玻璃 bounds 全程不变 → 同 present 零 morph(复用同一根治思路)。
    func hide() {
        stopMouseLeaveMonitor()
        stopKeyMonitor()
        guard let panel, panel.isVisible, !isHiding else { return }
        isHiding = true
        let gen = showGeneration
        let animation = Self.dismissalAnimation(reduceMotion: motion.reduceMotion)
        // 瞬态:收回目标 = 贴锚一侧的细条(present start 的镜像);常驻或已脱离锚(unpin 过)不收
        // (飞回边缘口反而突兀),只淡出。
        let collapse: NSRect? = (animation.animatesFrame && panel.mode == .transient)
            ? lastAnchor?.collapsedFrame(target: panel.frame)
            : nil
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = animation.duration
            ctx.timingFunction = CAMediaTimingFunction(name: MotionTokens.dismissCurve)   // 加速收进刘海
            if let collapse { panel.animator().setFrame(collapse, display: true) }
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, gen == self.showGeneration else { return }   // 被新一次显示抢占 → 不收
                panel.orderOut(nil)
                panel.alphaValue = 1                                         // 复位;下次 present 会重设 frame/glass
                self.isHiding = false
            }
        })
    }

    // MARK: - 就地 Pin / Unpin(只翻行为,绝不改 frame)

    /// Pin:停鼠标离开监听、变 .pinned(floating + 可激活 + 可拖动)、激活取键焦点。
    /// Unpin:变回 .transient、keep-alive 区改为面板自身、恢复鼠标离开监听。**两条路径都不动 frame**。
    func setPinned(_ pinned: Bool) {
        guard let panel else { return }
        panel.mode = pinned ? .pinned : .transient
        if pinned {
            stopMouseLeaveMonitor()
            lastAnchor = nil   // Pin = 脱离锚点:relayout 回顶边固定,玻璃钉边回顶部居中,方向一致
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        } else {
            anchorRect = panel.frame   // 脱离锚点:走廊塌缩为面板自身,离开面板即收
            lastAnchor = nil           // 已不贴任何边缘,收起只淡出、不飞回
            startMouseLeaveMonitor()
        }
    }

    // MARK: - 几何 / 窗口

    /// 窗口 setFrame 动画**之前**调:把玻璃快照到目标内容尺寸、按锚点钉边,并关隐式动画
    /// (CATransaction)避免玻璃自己 morph。此后放大窗口 frame,容器裁切露出玻璃;autoresize 只改
    /// 玻璃**位置**不改 bounds → 全程零 morph(根治呼出"慢 + 从右往左")。height = 目标内容高度。
    ///
    /// 钉边必须跟随锚点:从顶长出钉顶部居中(历史行为),从左边缘长出必须钉左、从底角长出必须钉
    /// 该角 —— 钉错边窗口放大时 autoresize 会平移玻璃,"高光横扫"morph 复发。
    private func snapGlass(toContentHeight height: CGFloat) {
        guard let glass, let container = panel?.contentView else { return }
        let w = panelWidth
        let cb = container.bounds
        let (hPin, vPin) = glassPin
        let x: CGFloat
        switch hPin {
        case .left: x = 0
        case .center: x = (cb.width - w) / 2
        case .right: x = cb.width - w
        }
        let y: CGFloat = vPin == .bottom ? 0 : cb.height - height
        var mask: NSView.AutoresizingMask = vPin == .bottom ? [.maxYMargin] : [.minYMargin]
        switch hPin {
        case .left: mask.insert(.maxXMargin)
        case .center: mask.formUnion([.minXMargin, .maxXMargin])
        case .right: mask.insert(.minXMargin)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glass.autoresizingMask = mask
        glass.frame = NSRect(x: x, y: y, width: w, height: height)
        CATransaction.commit()
    }

    private enum GlassHPin { case left, center, right }
    private enum GlassVPin { case top, bottom }

    /// 玻璃钉边方位(由锚点派生;无锚点 = 历史顶部居中)。
    private var glassPin: (GlassHPin, GlassVPin) {
        switch lastAnchor {
        case .none, .top:
            return (.center, .top)
        case let .corner(corner, _):
            let h: GlassHPin = (corner == .topLeft || corner == .bottomLeft) ? .left : .right
            let v: GlassVPin = (corner == .bottomLeft || corner == .bottomRight) ? .bottom : .top
            return (h, v)
        case let .side(side, _):
            switch side {
            case .top: return (.center, .top)
            case .bottom: return (.center, .bottom)
            case .left: return (.left, .top)
            case .right: return (.right, .top)
            }
        }
    }

    private func ensurePanel() -> NichePanel {
        if let panel { return panel }
        // .titled(而非 borderless)是 Clipin 干净边缘的前提:borderless 窗本身是直角矩形,
        // 玻璃在内圆到 24,四角"圆角外、窗框内"的小三角会露系统阴影 = 尖角灰线。.titled 窗有
        // 系统 frame view,可被 KVC cornerRadius 圆角,与玻璃严丝合缝 → 无三角、无灰线。
        let p = NichePanel(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight),
            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],   // 尺寸由设置滑杆控制，不开放系统 resize chrome
            backing: .buffered, defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.title = ""
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        [.closeButton, .miniaturizeButton, .zoomButton].forEach { p.standardWindowButton($0)?.isHidden = true }
        p.minSize = NSSize(width: 1, height: 1)   // 允许"从刘海长出"动画起始的窄条

        // 窗面 = macOS 26 原生整窗 Liquid Glass(NSGlassEffectView,Spotlight/访达同款)。
        // 干净圆角裁切 + 锐利系统阴影 —— 根治旧 NSVisualEffectView + masksToBounds 的"边缘发糊发灰"。
        //
        // **不把玻璃直接当 contentView**:呼出是逐帧 setFrame 把窗口从刘海小条放大到整窗,玻璃若随窗口
        // resize 会触发自带液态 morph(慢 + 高光横扫,盖掉"居中向下生长")。改为:容器(透明 + clipsToBounds)
        // 作 contentView 随窗口廉价裁切;玻璃作子视图,固定宽高、顶部居中锚定(flexibleBottom/Left/Right
        // margin),动画前由 snapGlass 快照到目标尺寸 → 窗口长大时玻璃只被"露出",bounds 全程不变,无 morph。
        let glass = NSGlassEffectView()
        glass.cornerRadius = edge.panelCornerRadius   // 外壳同心圆基准(= 底栏按钮 16 + gap 8)
        glass.autoresizingMask = [.minYMargin, .minXMargin, .maxXMargin]   // 顶部居中锚定,宽高固定
        let host = NicheGlassHostingView(rootView: ContentPanelView(
            model: model, motion: motion, actions: actions
        ))
        glass.contentView = host

        let container = NSView(frame: NSRect(x: 0, y: 0, width: panelWidth, height: panelHeight))
        container.wantsLayer = true
        container.layer?.masksToBounds = true   // 裁掉露出范围外的玻璃(生长动画的"开口"由此实现)
        glass.frame = container.bounds          // 初始铺满(稳态);呼出/relayout 前 snapGlass 会改写
        container.addSubview(glass)
        p.contentView = container
        self.glass = glass
        // .titled 窗始终有系统 frame:用 cornerRadius KVC 把 frame 圆角对齐 shell 24,否则四角
        // 露 frame 发丝弧/尖角灰线(Clipin 同款,private _cornerRadius,不手动 masksToBounds)。
        p.setValue(edge.panelCornerRadius, forKey: "cornerRadius")
        p.invalidateShadow()
        p.mode = .transient
        panel = p
        return p
    }

    // MARK: - 瞬态鼠标离开监听

    private func startMouseLeaveMonitor() {
        stopMouseLeaveMonitor()
        let global = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            self?.evaluateLeave()
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved]) { [weak self] event in
            self?.evaluateLeave()
            return event
        }
        mouseMonitors = [global, local].compactMap { $0 }
    }

    private func stopMouseLeaveMonitor() {
        mouseMonitors.forEach { NSEvent.removeMonitor($0) }
        mouseMonitors.removeAll()
        leaveWorkItem?.cancel()
        leaveWorkItem = nil
    }

    // MARK: - 键盘权威(本地 keyDown monitor)

    private func startKeyMonitor() {
        guard keyMonitor == nil else { return }
        typeAhead.reset()   // 每次呼出重新开始,不延续上次面板的输入前缀
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handlePanelKey(event)
        }
        renameClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self else { return event }
            self.commitRenameIfClickedOutsideField(event)
            // 在事件派发(Table 原生选中)前快照旧选中态,供列表慢速单击重命名判定(见 PanelModel)。
            self.model.selectionAtMouseDown = self.model.selectedIDs
            return event   // 不吞事件:提交后点击继续走,该选中谁选中谁(点另一项=提交+选中它)
        }
    }

    /// 重命名进行中、点击落在输入框之外 → 让输入框失焦(触发 RenameTextField 的 didEndEditing 提交)。
    /// 与 keyMonitor「重命名态放行所有键给字段编辑器」对称:鼠标侧的「点外部=提交」单一权威。
    private func commitRenameIfClickedOutsideField(_ event: NSEvent) {
        guard let panel, panel.isVisible,
              let responder = panel.firstResponder as? NSView, responder is NSText else { return }
        // 点击落在本 app 其它窗口(如自管设置窗)→ 必在改名框外:其坐标系与 panel 不同,不能拿
        // panel 的 frame 比(会误判),直接提交(Codex review)。
        guard event.window === panel else { panel.makeFirstResponder(nil); return }
        // field editor(NSText)是 NSTextField 内部的私有视图,其 bounds/坐标偶发错位 —— 旧实现
        // 用 editor.superview.bounds 判定,会把"框外点击"误判成"框内"→ 不失焦 → 重命名卡住、
        // 且绑在 renamingItemID 上的 .renaming auto-hide 抑制永不解除(面板永久不收)。改为顺
        // superview 链上溯到真正的 NSTextField 控件,用它在窗口坐标系的 frame 判定,几何稳定可靠。
        var control: NSView? = responder
        while let cur = control, !(cur is NSTextField) { control = cur.superview }
        guard let field = control else { panel.makeFirstResponder(nil); return }
        let frameInWindow = field.convert(field.bounds, to: nil)
        guard !frameInWindow.contains(event.locationInWindow) else { return }
        panel.makeFirstResponder(nil)
    }

    private func stopKeyMonitor() {
        if let renameClickMonitor { NSEvent.removeMonitor(renameClickMonitor); self.renameClickMonitor = nil }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor); self.keyMonitor = nil }
    }

    /// 列表方向键:Table 已是第一响应者 → 放行给原生 NSTableView(原生 ∓1 + 自动滚动 + 回写
    /// 选中 binding);否则(@FocusState 未生效:首现/QL 返回/pin 切换)兜底走 model.move(cols=1)
    /// 并吃掉事件 —— 消除「按键无响应」死区(Codex review:列表方向键不应依赖焦点成功)。
    private func listArrow(_ direction: GridSelection.Direction, extend: Bool, _ event: NSEvent) -> NSEvent? {
        if panel?.firstResponder is NSTableView { return event }   // 原生 Table:含 ⇧+方向键区间
        model.moveCursor(direction, extend: extend)
        return nil
    }

    /// 打开光标项:目录下钻、文件交系统打开(⌘↓ / ⌘O 共用,Finder 同款)。
    private func openOrEnterCursor() {
        guard let item = model.cursorItem else { return }
        if item.isDirectory { model.currentMirror?.enter(item.url); model.clearSelection() }
        else { actions.onOpen(item) }
    }

    /// 返回 nil 吃掉事件,返回 event 放行给响应链(交原生控件,如 Table 原生方向键导航)。
    private func handlePanelKey(_ event: NSEvent) -> NSEvent? {
        // Quick Look 活跃:键盘单一权威接管预览态。必须在 isKeyWindow 守卫之前 —— QL becomeKey 后
        // 本面板 resignKey,守卫会提前 return;且 accessory app + 自定义层级下 QL 自带 space-to-close
        // 不稳。空格/Esc → 关预览(原生 toggle,Esc 不再误关整个面板);方向键 → 移光标(经选中同步
        // 让 QL 跟随);其余键透传给 QL/响应链。本地 monitor 是 app 级,QL 为 key 时仍先于其拿到事件。
        if actions.isQuickLookActive() {
            // 方向键移光标后**同步**推 QL(onQuickLookSyncCursor):QL 是 key window 时,依赖
            // `.receive(on: RunLoop.main)` 的异步跟随会滞后到下次按键 → 预览落后一格(再按一次才切)。
            switch event.keyCode {
            case 49, 53: actions.onQuickLookClose(); return nil   // Space / Esc
            case 126: model.moveCursor(.up, extend: false); actions.onQuickLookSyncCursor(); return nil
            case 125: model.moveCursor(.down, extend: false); actions.onQuickLookSyncCursor(); return nil
            case 123: model.moveCursor(.left, extend: false); actions.onQuickLookSyncCursor(); return nil
            case 124: model.moveCursor(.right, extend: false); actions.onQuickLookSyncCursor(); return nil
            default: return event
            }
        }
        guard let panel, panel.isVisible, panel.isKeyWindow else { return event }
        // 重命名进行中:字段编辑器(NSText)是第一响应者 → 放行所有键给输入框(含空格/方向键/Esc)。
        // Esc 由 RenameTextField 的 cancelOperation 吃掉,不冒泡到这里关面板(#20)。
        if panel.firstResponder is NSText { return event }

        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let cmd = flags.contains(.command)
        let option = flags.contains(.option)
        let shift = flags.contains(.shift)
        let isList = model.viewMode == .list

        switch event.keyCode {
        case 126: // ↑
            if cmd { model.currentMirror?.goUp(); model.clearSelection(); return nil }
            if isList { return listArrow(.up, extend: shift, event) }
            model.moveCursor(.up, extend: shift); return nil
        case 125: // ↓
            if cmd {
                // Finder 语义:⌘↓ = 打开所选(目录下钻,文件交系统打开)。
                openOrEnterCursor(); return nil
            }
            if isList { return listArrow(.down, extend: shift, event) }
            model.moveCursor(.down, extend: shift); return nil
        case 123: // ←
            if isList { return event }   // 列表无横向语义,交 Table(默认无操作)
            model.moveCursor(.left, extend: shift); return nil
        case 124: // →
            if isList { return event }
            model.moveCursor(.right, extend: shift); return nil
        case 49: // 空格 → Quick Look(从光标项起,可在全部条目间翻页)
            if let idx = model.cursorIndex {
                actions.onQuickLook(model.sortedItems.map(\.url), idx)
            }
            return nil
        case 36, 76: // Return / Enter → 就地重命名(对齐 Finder;打开走 ⌘O / ⌘↓)
            // 翻 spec §4.7 旧取舍「Return=打开」:Finder 用户最深的肌肉记忆是「选中→Return→改名」,
            // 「Return=打开」会在想改名时误打开文件。修饰键一律走重命名 —— ⇧Return / ⌘Return 都不冒
            // 「按了改名键却打开」的意外(重命名态本身的 Return/Esc 由字段编辑器在 monitor 之前接管)。
            if let item = model.cursorItem {
                model.selectSingle(item.id)
                model.beginRename(item.url)
            }
            return nil
        case 53: // Esc → 收回(未 pin)/ 隐藏常驻
            actions.onClose(); return nil
        case 51, 117: // Delete / Forward Delete
            if cmd { actions.onTrash(model.selectionURLs); return nil }
            return event
        default:
            break
        }

        // ⌘ 字母快捷键(spec §4.5/§4.7)。
        if cmd, let ch = event.charactersIgnoringModifiers?.lowercased() {
            // ⌘1…9 切 tab(访达/浏览器惯例):多文件夹是核心体验,切 tab 不能只有鼠标一条路。
            if let n = Int(ch), (1...9).contains(n) {
                model.selectTab(n - 1)   // 越界由 selectTab 守卫,no-op
                return nil
            }
            switch ch {
            case "a": model.selectAll(); return nil
            case "g" where shift: model.beginPathInput(); return nil   // ⌘⇧G 前往(Finder 同款)
            case "c" where option: actions.onCopyPath(model.selectionURLs); return nil
            case "c": actions.onCopy(model.selectionURLs); return nil
            case "x": actions.onCut(model.selectionURLs); return nil
            case "v": actions.onPaste(); return nil
            case "z" where shift: actions.onRedo(); return nil
            case "z": actions.onUndo(); return nil
            case "n" where shift: actions.onNewFolder(); return nil
            case "o": openOrEnterCursor(); return nil   // ⌘O 打开(Return 让给重命名后的键盘打开入口,Finder 同款)
            case "w": actions.onClose(); return nil
            case ",": actions.onOpenSettings(); return nil
            default: break
            }
        }

        // type-ahead 键入跳选(Finder 同款):无 ⌘/⌃/⌥ 的可见字符拼前缀跳选。吃掉事件 ——
        // 列表态 NSTableView 自带 type-select,若放行会与此处双权威各跳各的(键盘单一权威)。
        if !cmd, !option, !flags.contains(.control),
           TypeAheadBuffer.isTypeAheadInput(event.charactersIgnoringModifiers) {
            let chars = event.charactersIgnoringModifiers ?? ""
            // `/` 是纯唤起快捷键:用户只做了“打开路径输入”这一步,输入框应为空,不把快捷键
            // 偷偷变成输入内容。`~` 则是明确的 Home 路径起手式,仅在新一轮输入(有效缓冲空)
            // 时转入路径输入条并保留首字符。两者都不进 type-ahead。
            if chars == "/" {
                model.beginPathInput()
                return nil
            }
            if chars == "~", typeAhead.activeBuffer().isEmpty {
                model.beginPathInput(initial: chars)
                return nil
            }
            let prefix = typeAhead.append(chars)
            if let idx = TypeAheadBuffer.firstMatch(prefix: prefix, in: model.sortedItems.map(\.name)) {
                model.selectSingle(model.sortedItems[idx].id)
            }
            return nil
        }
        return event
    }

    /// 抑制源(QL/菜单/重命名/拖拽)解除后由 AutoHideCoordinator 调:重新评估鼠标当前位置,
    /// 而非盲目兑现抑制期间记下的 pendingHide —— 鼠标已回走廊内就不收(关 QL 不连带收面板)。
    func reevaluateAutoHide() { evaluateLeave() }

    /// 鼠标在"面板 ∪ anchorRect"走廊内 → 取消待收;离开 → 按用户偏好延时收回(被抑制由宿主拦)。
    private func evaluateLeave() {
        guard let panel, panel.mode == .transient, panel.isVisible else { return }
        let region = panel.frame.union(anchorRect).insetBy(dx: -8, dy: -8)
        if region.contains(NSEvent.mouseLocation) {
            leaveWorkItem?.cancel()
            leaveWorkItem = nil
        } else if leaveWorkItem == nil {
            let work = DispatchWorkItem { [weak self] in
                self?.leaveWorkItem = nil
                self?.onMouseExitedTransient?()
            }
            leaveWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + model.autoHideDelay, execute: work)
        }
    }
}

/// 受 WindowMode 状态机驱动的 NSPanel:styleMask(.nonactivatingPanel)、层级、可拖动随模式变化。
/// 瞬态与常驻共用此**一个**窗口(见 PanelController)。
final class NichePanel: NSPanel {
    var mode: WindowMode = .transient {
        didSet { applyMode() }
    }

    override var canBecomeKey: Bool { mode.canBecomeKey }
    override var canBecomeMain: Bool { mode.canBecomeMain }

    private func applyMode() {
        // styleMask 恒定带 .nonactivatingPanel(init 设),不随 mode 切 —— 避免反复改 styleMask
        // 抖掉 firstResponder/键盘焦点。两模式都靠 canBecomeKey=true 成 key 收键盘;常驻另调
        // NSApp.activate 激活 app。nonactivating 只挡 main(附件 app 不需要 main),不挡 key。
        level = mode.level
        collectionBehavior = mode.collectionBehavior
        // 常驻:可拖动(背景 detach);瞬态:**整窗禁止用户拖动**。
        // isMovableByWindowBackground 只管内容背景;`.titled+.fullSizeContentView` 顶部那条仍是
        // 系统**标题栏拖动区**(tab 正铺在其上)。瞬态是 nonactivating panel、app 不激活,macOS 对
        // "非激活窗口"允许直接拖标题栏移动,这条路径绕过 view 的 mouseDownCanMoveWindow → 拖 tab 时
        // 窗口跟手移动(拖文件在下半部非标题栏区则无此问题)。isMovable=false 整窗封死用户拖动(不挡
        // 程序化 setFrame,present/hide 动画照常),根治瞬态拖 tab 打架;Pin 保留可拖动以 detach。
        isMovable = (mode == .pinned)
        isMovableByWindowBackground = (mode == .pinned)
        hidesOnDeactivate = false   // 隐藏策略统一交给 AutoHideCoordinator,不靠系统 deactivate
    }
}

/// NSGlassEffectView 内的 SwiftUI 宿主:窗面玻璃/圆角/裁切/阴影全交给 AppKit(NSGlassEffectView +
/// 窗口),内容层只需归零 safe area、清空图层、**不 mask** —— 在内容层再画边/裁切会和玻璃叠出
/// 发丝线(借鉴 Clipin ClipinPanelHostingView)。无 borderless 标题栏,故 safe area 本就该为 0。
final class NicheGlassHostingView<V: View>: NSHostingView<V> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var isOpaque: Bool { false }
    override var safeAreaInsets: NSEdgeInsets {
        NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
    }

    override func updateLayer() {
        super.updateLayer()
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.borderWidth = 0
        layer?.borderColor = nil
        layer?.masksToBounds = false
    }
}
