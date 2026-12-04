import AppKit
import Sparkle

/// AppKit 侧入口:持有依赖容器、菜单栏图标控制器、触发热区与面板控制器,并重建主菜单。
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let environment = AppEnvironment()
    private var menuBarController: MenuBarController?
    private var controller: NicheController?
    /// Sparkle 更新器(安装层)。强持有,startingUpdater:false + 手动 start,
    /// 确保 automaticallyChecksForUpdates 在 updater 真正跑起来前就已关闭(消除时序疑虑)。
    private var sparkleUpdater: SPUStandardUpdaterController?
    /// 冷启动时 URL 事件可能早于 `applicationDidFinishLaunching`,先暂存路径。
    private var pendingPinPaths: [String] = []
    private var sparkleDelegate: NicheSparkleUpdaterDelegate?
    private var sparkleAutoDownloadObservation: NSKeyValueObservation?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // LSUIElement app 默认就是 accessory;显式声明以防被其它配置改写。
        NSApp.setActivationPolicy(.accessory)
        // 不再用 SwiftUI App → 自动主菜单没了,必须显式重建:Edit 菜单是重命名输入框 / 设置页
        // 文本框 ⌘C/V/X/A/Z 的 key equivalent 路由,缺了这些快捷键会静默失效。
        NSApp.mainMenu = makeMainMenu()
        let controller = NicheController(environment: environment)
        self.controller = controller
        // App Intents(Shortcuts/Siri/Spotlight)只经这条窄桥驱动面板,不另建第二套状态。
        IntentBridge.shared.controller = controller
        // 先注入 Sparkle 安装闭包，再 start 检测层（start 5s 后才首检，顺序保险）。
        setupSparkle()
        UpdateChecker.shared.start()
        menuBarController = MenuBarController(
            onShow: { [weak controller] in controller?.show() },
            onOpenSettings: { [weak controller] in controller?.openSettings() },
            onShowOnboarding: { [weak controller] in
                guard let controller else { return }
                OnboardingWindowController.show(
                    triggerDescription: controller.onboardingTriggerDescription,
                    onOpenTriggerSettings: { controller.openTriggerSettings() },
                    panelPresented: controller.panelPresented
                )
            }
        )
        if !OnboardingState.hasSeen {
            OnboardingWindowController.show(
                triggerDescription: controller.onboardingTriggerDescription,
                onOpenTriggerSettings: { [weak controller] in controller?.openTriggerSettings() },
                panelPresented: controller.panelPresented
            )
        }
        if !pendingPinPaths.isEmpty {
            let paths = pendingPinPaths
            pendingPinPaths = []
            controller.pinFolderFromExternal(paths.map { URL(fileURLWithPath: $0) })
        }
    }

    /// 访达扩展回传:niche://pin?path=<目录>&path=<目录>。扩展是沙盒进程且 Niche 无 App Group,
    /// URL scheme 是唯一不需共享容器的回调通道;多选时重复 query item 传多项。
    func application(_ application: NSApplication, open urls: [URL]) {
        let paths = urls.flatMap(Self.pinPaths(from:))
        guard !paths.isEmpty else { return }
        if let controller {
            controller.pinFolderFromExternal(paths.map { URL(fileURLWithPath: $0) })
        } else {
            pendingPinPaths.append(contentsOf: paths)
        }
    }

    private static func pinPaths(from url: URL) -> [String] {
        guard url.scheme == "niche", url.host == "pin",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return [] }
        return (components.queryItems ?? [])
            .filter { $0.name == "path" }
            .compactMap(\.value)
            .filter { !$0.isEmpty }
    }

    /// 装配 Sparkle：检测交给 UpdateChecker（appcast.xml），Sparkle 只做安装器，
    /// 故关掉它自己的定时检查；把「触发安装」闭包注入 UpdateChecker。
    private func setupSparkle() {
        let delegate = NicheSparkleUpdaterDelegate(checker: UpdateChecker.shared)
        sparkleDelegate = delegate

        let controller = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: delegate,
            userDriverDelegate: nil
        )
        controller.updater.automaticallyChecksForUpdates = false
        controller.updater.automaticallyDownloadsUpdates = UpdateChecker.shared.autoDownloadEnabled
        do {
            try controller.updater.start()
        } catch {
            // 启动失败时不注入 installHandler：installUpdate 的 fallback 会打开 release
            // 下载页，比调用未启动的 updater 静默 no-op 更有反馈。
            Log.updates.error("Sparkle updater 启动失败: \(error.localizedDescription, privacy: .public)")
            sparkleUpdater = controller
            return
        }
        sparkleUpdater = controller

        // Sparkle 标准更新弹窗里「以后自动下载」的勾选框会写 SUAutomaticallyUpdate；
        // 观察并镜像回自有设置，避免两个真相源分叉。
        sparkleAutoDownloadObservation = controller.updater.observe(
            \.automaticallyDownloadsUpdates, options: [.new]
        ) { _, change in
            guard let enabled = change.newValue else { return }
            Task { @MainActor in
                UpdateChecker.shared.applyExternalAutoDownload(enabled)
            }
        }

        UpdateChecker.shared.installHandler = { [weak self] in
            self?.sparkleUpdater?.updater.checkForUpdates()
        }
        UpdateChecker.shared.backgroundDownloadHandler = { [weak self] in
            guard let updater = self?.sparkleUpdater?.updater, !updater.sessionInProgress else { return false }
            updater.checkForUpdatesInBackground()
            return updater.sessionInProgress
        }
        UpdateChecker.shared.onAutoDownloadChanged = { [weak self] enabled in
            self?.sparkleUpdater?.updater.automaticallyDownloadsUpdates = enabled
        }
    }

    /// 最小主菜单:App(设置/退出)+ 编辑(标准选择子,target 留空走响应链)。
    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let settings = NSMenuItem(title: String(localized: "设置…"), action: #selector(openSettingsFromMenu), keyEquivalent: ",")
        settings.target = self
        appMenu.addItem(settings)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: String(localized: "退出 Niche"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: String(localized: "编辑"))
        editMenu.addItem(withTitle: String(localized: "撤销"), action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: String(localized: "重做"), action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: String(localized: "剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: String(localized: "拷贝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: String(localized: "粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: String(localized: "全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        return main
    }

    @objc private func openSettingsFromMenu() {
        controller?.openSettings()
    }
}
