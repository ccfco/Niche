import FinderSync

/// 访达右键扩展:在任意目录提供「固定到 Niche」。
///
/// 只声明目录监听(`directoryURLs`),不读文件内容;选中项路径经 `niche://` URL scheme
/// 回传主 app——扩展是沙盒进程且 Niche 无 TeamID 可用共享容器(App Group)。
final class NicheFinderSyncExtension: FIFinderSync {
    override init() {
        super.init()
        // 监控整卷:菜单才会在任意位置出现。Finder 只投递选中项 URL,不需要文件读权限。
        FIFinderSyncController.default().directoryURLs = [URL(fileURLWithPath: "/")]
    }

    override func menu(for menuKind: FIMenuKind) -> NSMenu? {
        switch menuKind {
        case .contextualMenuForItems:
            // 只在选中项全是文件夹时出现——Niche 的 tab 是文件夹镜像,给文件「固定」语义会漂移。
            guard let urls = FIFinderSyncController.default().selectedItemURLs(),
                  !urls.isEmpty, urls.allSatisfy(Self.isFolder) else { return nil }
            return makeMenu(
                title: String(localized: "固定到 Niche"),
                action: #selector(pinSelectedItems(_:))
            )
        case .contextualMenuForContainer:
            // 底部路径栏的右键不投递给扩展(FIMenuKind 无此入口);空白处右键固定当前文件夹
            // 是等价且可达的入口。
            guard FIFinderSyncController.default().targetedURL() != nil else { return nil }
            return makeMenu(
                title: String(localized: "固定当前文件夹到 Niche"),
                action: #selector(pinContainer(_:))
            )
        default:
            return nil
        }
    }

    private func makeMenu(title: String, action: Selector) -> NSMenu {
        let menu = NSMenu(title: "")
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.image = Self.menuIcon()
        item.target = self
        menu.addItem(item)
        return menu
    }

    /// App 图标是满幅方形位图;菜单项不经过系统圆角遮罩,这里按 macOS 图标比例裁圆角。
    private static func menuIcon() -> NSImage? {
        guard let base = NSImage(named: "AppIcon") else { return nil }
        let side: CGFloat = 16
        let radius = side * 0.22
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).addClip()
            base.draw(in: rect)
            return true
        }
    }

    @objc private func pinSelectedItems(_ sender: AnyObject?) {
        sendPin(for: FIFinderSyncController.default().selectedItemURLs() ?? [])
    }

    @objc private func pinContainer(_ sender: AnyObject?) {
        guard let url = FIFinderSyncController.default().targetedURL() else { return }
        sendPin(for: [url])
    }

    /// 一次点击 = 一次 URL 打开:多选时用重复 query item 批量传递,主 app 一次落成多个 tab。
    private func sendPin(for urls: [URL]) {
        let folders = urls.filter(Self.isFolder)
        guard !folders.isEmpty,
              var components = URLComponents(string: "niche://pin") else { return }
        components.queryItems = folders.map { URLQueryItem(name: "path", value: $0.path) }
        guard let url = components.url else { return }
        NSWorkspace.shared.open(url)
    }

    private static func isFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
    }
}
