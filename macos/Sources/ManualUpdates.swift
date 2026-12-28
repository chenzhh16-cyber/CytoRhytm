#if CYTO_UPDATES
import Sparkle

@MainActor
func makeManualUpdater(delegate: SPUUpdaterDelegate? = nil) -> SPUStandardUpdaterController {
    // A previous opt-in overrides Info.plist. Clear it before Sparkle can schedule a check.
    let settings = SPUUpdaterSettings(hostBundle: .main)
    if settings.automaticallyChecksForUpdates {
        settings.automaticallyChecksForUpdates = false
    }
    return SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: delegate, userDriverDelegate: nil)
}
#endif
