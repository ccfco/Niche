import Sparkle

/// Sparkle 后台更新回调桥接。SPUUpdaterDelegate 本身是主 actor 隔离的，
/// 这里直接以 @MainActor 收口，回调里同步更新 UpdateChecker。
@MainActor
final class NicheSparkleUpdaterDelegate: NSObject, SPUUpdaterDelegate {
    private let checker: UpdateChecker

    init(checker: UpdateChecker) {
        self.checker = checker
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        checker.noteUpdateDownloaded()
    }

    func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        checker.noteInstallerReady(
            version: item.displayVersionString,
            immediateInstallHandler: immediateInstallHandler
        )
        return true
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        checker.noteUpdateCycleFinished(error: error)
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        checker.noteUpdateCycleFinished(error: error)
    }
}
