// SPDX-License-Identifier: GPL-3.0-only
import Foundation

enum SystemIconThemeSurface: String, CaseIterable {
    case settings, controlCenter

    var targets: [SystemIconTarget] {
        switch self {
        case .settings:
            return [
                .init("Airplane Mode", "airplane", ["airplane", "flightmode"]),
                .init("Wi-Fi", "wifi", ["wireless", "wlan"]),
                .init("Bluetooth", "dot.radiowaves.left.and.right", []),
                .init("Cellular", "antenna.radiowaves.left.and.right", ["mobiledata", "cellulardata"]),
                .init("Notifications", "bell.badge", ["notification"]),
                .init("Sounds & Haptics", "speaker.wave.2", ["sound", "sounds", "soundandhaptics"]),
                .init("Focus", "moon", ["donotdisturb", "dnd"]),
                .init("Screen Time", "hourglass", []),
                .init("General", "gearshape", []),
                .init("Control Center", "switch.2", ["controlcentre"]),
                .init("Accessibility", "accessibility", []),
                .init("Display & Brightness", "sun.max", ["display", "brightness", "displayandbrightness"])
            ]
        case .controlCenter:
            return [
                .init("Wi-Fi", "wifi", ["wireless", "wlan"]),
                .init("Bluetooth", "dot.radiowaves.left.and.right", []),
                .init("Airplane Mode", "airplane", ["airplane", "flightmode"]),
                .init("Flashlight", "flashlight.on.fill", ["torch"]),
                .init("Calculator", "plus.forwardslash.minus", []),
                .init("Camera", "camera", []),
                .init("Timer", "timer", []),
                .init("Focus", "moon", ["donotdisturb", "dnd"]),
                .init("Screen Recording", "record.circle", ["screenrecord", "screenrecorder"])
            ]
        }
    }

    func target(for filename: String) -> SystemIconTarget? {
        var name = (filename as NSString).lastPathComponent
        name = (name as NSString).deletingPathExtension.lowercased()
        for suffix in ["~iphone", "@3x", "@2x", "@1x", "~iphone"] where name.hasSuffix(suffix) {
            name.removeLast(suffix.count)
        }
        let key = SystemIconTarget.normalized(name)
        return targets.first { $0.id == key || $0.aliases.contains(key) }
    }
}

struct SystemIconTarget: Identifiable {
    let title: String
    let symbol: String
    let aliases: [String]
    var id: String { Self.normalized(title) }

    init(_ title: String, _ symbol: String, _ aliases: [String]) {
        self.title = title
        self.symbol = symbol
        self.aliases = aliases
    }

    static func normalized(_ value: String) -> String {
        String(value.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) })
    }
}

enum SystemIconResourceKind: String, Codable {
    case png = "PNG artwork"
    case catalog = "Compiled asset catalog"
    case animation = "Animation definition"
}

enum SystemIconThemePaths {
    struct InvalidPath: LocalizedError {
        var errorDescription: String? {
            NSLocalizedString("Theme contains an unsafe archive path.", comment: "")
        }
    }

    struct AssetPath {
        let surface: SystemIconThemeSurface
        let variant: String
        let relative: String
        let kind: SystemIconResourceKind
    }

    /// The package layout is only a source-artwork identifier, never a system path.
    /// Settings files must be explicitly placed in SettingsIcons or PreferencesIcons.
    static func classify(_ path: String) throws -> AssetPath? {
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0"),
              !components.contains(".."), !components.contains("."),
              !components.contains("") else { throw InvalidPath() }
        guard !components.contains("__MACOSX"),
              let file = components.last, !file.hasPrefix(".") else { return nil }

        let ext = (file as NSString).pathExtension.lowercased()
        if ext == "png", components.count >= 5,
           components.dropLast().suffix(4).map({ $0.lowercased() }) == ["overwrite", "var", "mobile", "-"] {
            return AssetPath(surface: .settings, variant: components.dropLast(5).last ?? "Misaka",
                             relative: file, kind: .png)
        }
        if let index = components.dropLast().firstIndex(where: {
            ["settingsicons", "preferencesicons"].contains($0.lowercased())
        }), ext == "png" {
            return AssetPath(surface: .settings, variant: index > 0 ? components[index - 1] : "Settings",
                             relative: components.dropFirst(index + 1).joined(separator: "/"), kind: .png)
        }
        if let index = components.dropLast().firstIndex(where: {
            $0 == "Icon" || $0.lowercased() == "controlcentericons"
        }), ext == "png" {
            guard index == 0 || !components[index - 1].hasSuffix(".bundle") else { return nil }
            return AssetPath(surface: .controlCenter, variant: index > 0 ? components[index - 1] : "Control Center",
                             relative: components.dropFirst(index + 1).joined(separator: "/"), kind: .png)
        }
        if let index = components.dropLast().firstIndex(of: "Assets"), index + 2 < components.count {
            let resourceBundle = components[index + 1]
            guard resourceBundle.hasSuffix(".bundle") || resourceBundle.hasSuffix(".framework") else { return nil }
            let relative = components.dropFirst(index + 1).joined(separator: "/")
            let variant = index > 0 ? components[index - 1] : "Control Center"
            if file == "Assets.car" {
                return AssetPath(surface: .controlCenter, variant: variant, relative: relative, kind: .catalog)
            }
            if ext == "caml", components.dropLast().contains(where: { $0.hasSuffix(".ca") }) {
                return AssetPath(surface: .controlCenter, variant: variant, relative: relative, kind: .animation)
            }
        }
        return nil
    }
}

enum CarIconFilename {
    /// Bundle ID names, including common SnowBoard scale and iPhone suffixes.
    /// Do not guess from display names or use iPad-only artwork.
    static func bundleName(_ url: URL) -> (String, Int)? {
        var name = url.deletingPathExtension().lastPathComponent
        if name.lowercased().hasSuffix("~ipad") { return nil }
        if name.lowercased().hasSuffix("~iphone") { name.removeLast(7) }
        var priority = 2
        if name.hasSuffix("@3x") { name.removeLast(3); priority = 3 }
        else if name.hasSuffix("@2x") { name.removeLast(3); priority = 2 }
        else if name.hasSuffix("@1x") { name.removeLast(3); priority = 1 }
        else { priority = 4 }
        if name.lowercased().hasSuffix("~iphone") { name.removeLast(7) }
        guard IconLayout.validBundleID(name) else { return nil }
        return (name, priority)
    }
}
