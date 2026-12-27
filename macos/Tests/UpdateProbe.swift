// Loaded only in the disposable test bundle. Probe the feed, never install.
import AppKit
import Sparkle

@MainActor
final class Probe: NSObject, SPUUpdaterDelegate {
    var validated = false
    func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
        validated = appcast.signingValidationStatus == .succeeded && appcast.items.count == 1
    }
    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        print("Sparkle found build", item.versionString)
        exit(validated && CommandLine.arguments[1] == item.versionString ? 0 : 1)
    }
    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        print("Sparkle found no newer version", error.localizedDescription)
        exit(validated && CommandLine.arguments[1] == "current" ? 0 : 1)
    }
    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        print(error)
        exit(1)
    }
}

@main
enum UpdateProbe {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let probe = Probe()
        let controller = SPUStandardUpdaterController(startingUpdater:true, updaterDelegate:probe, userDriverDelegate:nil)
        controller.updater.checkForUpdateInformation()
        withExtendedLifetime((controller,probe)) { RunLoop.main.run(until:Date(timeIntervalSinceNow:10)) }
        exit(2)
    }
}
