// SPDX-License-Identifier: GPL-3.0-only
import Foundation

@main
struct IconThemeNamesTests {
    static func main() throws {
        let settings = SystemIconThemeSurface.settings
        let controlCenter = SystemIconThemeSurface.controlCenter

        assert(settings.targets.count == 12)
        assert(controlCenter.targets.count == 9)
        for surface in SystemIconThemeSurface.allCases {
            for target in surface.targets {
                assert(surface.target(for: target.title + "@3x~iPhone.png")?.id == target.id)
            }
        }
        assert(settings.target(for: "SoundAndHaptics.png")?.title == "Sounds & Haptics")
        assert(settings.target(for: "subfolder/WLAN@2x.png")?.title == "Wi-Fi")
        assert(controlCenter.target(for: "Torch.png")?.title == "Flashlight")
        assert(controlCenter.target(for: "DND.png")?.title == "Focus")
        assert(controlCenter.target(for: "WiFiBackground.png") == nil)
        assert(settings.target(for: "WF@3x.png") == nil)

        let settingsPNG = try SystemIconThemePaths.classify("Theme/SettingsIcons/Wi-Fi.png")
        assert(settingsPNG?.surface == .settings && settingsPNG?.variant == "Theme" && settingsPNG?.kind == .png)
        let preferencesPNG = try SystemIconThemePaths.classify("PreferencesIcons/General.png")
        assert(preferencesPNG?.surface == .settings && preferencesPNG?.relative == "General.png")
        let misakaPNG = try SystemIconThemePaths.classify("Classic Settings/Overwrite/var/mobile/-/WF@3x.png")
        assert(misakaPNG?.surface == .settings && misakaPNG?.variant == "Classic Settings")
        let ignoredDirective = try SystemIconThemePaths.classify("Classic Settings/Overwrite/System/Settings.plist")
        assert(ignoredDirective == nil)
        let modulePNG = try SystemIconThemePaths.classify("Pulsar/Icon/WiFi.png")
        assert(modulePNG?.surface == .controlCenter && modulePNG?.relative == "WiFi.png" && modulePNG?.kind == .png)
        let catalog = try SystemIconThemePaths.classify("Pulsar/Assets/Flashlight.bundle/Assets.car")
        assert(catalog?.surface == .controlCenter && catalog?.kind == .catalog)
        let animation = try SystemIconThemePaths.classify("Pulsar/Assets/Timer.bundle/Timer.ca/main.caml")
        assert(animation?.kind == .animation)
        let bundleIcon = try SystemIconThemePaths.classify("Pulsar/Flashlight.bundle/Icon/Unrelated.png")
        assert(bundleIcon == nil)

        for unsafe in ["/SettingsIcons/Wi-Fi.png", "../SettingsIcons/Wi-Fi.png",
                       "SettingsIcons/./Wi-Fi.png", "SettingsIcons//Wi-Fi.png",
                       "SettingsIcons\\Wi-Fi.png", "SettingsIcons/Wi-Fi\0.png"] {
            do {
                _ = try SystemIconThemePaths.classify(unsafe)
                preconditionFailure("Accepted an unsafe path")
            } catch is SystemIconThemePaths.InvalidPath {}
        }

        let names = [
            ("com.example.app.png", 4),
            ("com.example.app@3x~iphone.png", 3),
            ("com.example.app~iPhone@2x.png", 2),
            ("com.example.app@1x.png", 1)
        ]
        for (filename, priority) in names {
            let result = CarIconFilename.bundleName(URL(fileURLWithPath: filename))
            assert(result?.0 == "com.example.app" && result?.1 == priority)
        }
        for filename in ["com.example.app@2x~ipad.png", "Display Name.png", "com..example.png"] {
            assert(CarIconFilename.bundleName(URL(fileURLWithPath: filename)) == nil)
        }
        print("PASS: bundle IDs and scale priorities, 21 icon labels, Misaka artwork classification, Control Center resources, and unsafe paths")
    }
}
