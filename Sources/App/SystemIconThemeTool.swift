// SPDX-License-Identifier: GPL-3.0-only
// Import artwork as a preview and compatibility inventory. Never install archive
// contents, run package code, or copy a legacy catalog into a system bundle.
import SwiftUI
import UniformTypeIdentifiers
import ImageIO
import UIKit

enum SystemIconThemeSurface: String, CaseIterable {
    case settings, controlCenter

    var title: String {
        switch self {
        case .settings: return L("Settings Icon Themes")
        case .controlCenter: return L("Control Center Icon Themes")
        }
    }
}

struct SystemIconThemeAsset: Identifiable {
    enum Kind: String, CaseIterable {
        case png = "PNG artwork"
        case catalog = "Compiled asset catalog"
        case animation = "Animation definition"
    }
    let id: String
    let variant: String
    let name: String
    let kind: Kind
    let size: UInt64
    let checksum: UInt32
    let preview: Data?
}

enum SystemIconThemeInventory {
    private static let maxEntries = 4_096
    private static let maxPNG = 4 * 1_048_576
    private static let maxDecoded = 32 * 1_048_576

    enum ImportError: LocalizedError {
        case tooLarge, invalidPath, duplicate, noArtwork
        var errorDescription: String? {
            switch self {
            case .tooLarge: return L("Theme exceeds import limits.")
            case .invalidPath: return L("Theme contains an unsafe archive path.")
            case .duplicate: return L("Theme contains conflicting copies of an asset.")
            case .noArtwork: return L("No supported artwork found for this location.")
            }
        }
    }

    struct AssetPath {
        let surface: SystemIconThemeSurface
        let variant: String
        let relative: String
        let kind: SystemIconThemeAsset.Kind
    }

    /// The package layout is only a source-artwork identifier, never a system path.
    /// Settings files must be explicitly placed in SettingsIcons or PreferencesIcons.
    static func classify(_ path: String) throws -> AssetPath? {
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0"),
              !components.contains(".."), !components.contains("."),
              !components.contains("") else { throw ImportError.invalidPath }
        guard !components.contains("__MACOSX"),
              let file = components.last, !file.hasPrefix(".") else { return nil }

        let ext = (file as NSString).pathExtension.lowercased()
        if let index = components.dropLast().firstIndex(where: {
            ["settingsicons", "preferencesicons"].contains($0.lowercased())
        }), ext == "png" {
            return AssetPath(surface: .settings, variant: index > 0 ? components[index - 1] : "Settings",
                             relative: components.dropFirst(index + 1).joined(separator: "/"), kind: .png)
        }
        if let index = components.dropLast().firstIndex(where: {
            $0 == "Icon" || $0 == "ControlCenterIcons"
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

    static func readZIP(_ bytes: Data, surface: SystemIconThemeSurface) throws -> [SystemIconThemeAsset] {
        guard bytes.count <= 16 * 1_048_576 else { throw ImportError.tooLarge }
        let zip = try Archive(data: bytes, accessMode: .read, pathEncoding: nil)
        var assets: [String: SystemIconThemeAsset] = [:]
        var decoded = 0

        for (index, entry) in zip.enumerated() {
            try Task.checkCancellation()
            guard index < maxEntries else { throw ImportError.tooLarge }
            guard entry.type != .symlink else { throw ImportError.invalidPath }
            guard entry.type == .file,
                  let match = try classify(entry.path), match.surface == surface else { continue }
            let id = match.variant + "/" + match.kind.rawValue + "/" + match.relative
            if let earlier = assets[id] {
                guard earlier.checksum == entry.checksum, earlier.size == entry.uncompressedSize else {
                    throw ImportError.duplicate
                }
                continue // e.g. identical PlampyUIPro copies under Documents and Application Support
            }
            var preview: Data?
            if match.kind == .png {
                guard entry.uncompressedSize <= UInt64(maxPNG),
                      decoded + Int(entry.uncompressedSize) <= maxDecoded else { throw ImportError.tooLarge }
                var data = Data()
                let checksum = try zip.extract(entry) { chunk in
                    guard data.count + chunk.count <= Int(entry.uncompressedSize) else { throw ImportError.tooLarge }
                    data.append(chunk)
                }
                guard checksum == entry.checksum, data.count == Int(entry.uncompressedSize) else {
                    throw ImportError.invalidPath
                }
                decoded += data.count
                preview = try? ThemeImages.thumbnail(data)
            }
            // Catalogs and animation definitions are metadata-only. They are never decoded,
            // executed, extracted, or interpreted as compatible with the running OS.
            assets[id] = SystemIconThemeAsset(id: id, variant: match.variant, name: match.relative,
                                              kind: match.kind, size: entry.uncompressedSize,
                                              checksum: entry.checksum, preview: preview)
        }
        guard !assets.isEmpty else { throw ImportError.noArtwork }
        return assets.values.sorted {
            $0.variant == $1.variant ? $0.name.localizedStandardCompare($1.name) == .orderedAscending
                : $0.variant.localizedStandardCompare($1.variant) == .orderedAscending
        }
    }
}

struct SystemIconThemeTool: View {
    let surface: SystemIconThemeSurface
    @State private var importing = false
    @State private var reading = false
    @State private var packageName = ""
    @State private var assets: [SystemIconThemeAsset] = []
    @State private var variant = ""
    @State private var selected = Set<String>()
    @State private var query = ""
    @State private var error: String?

    private var variants: [String] { Array(Set(assets.map(\.variant))).sorted() }
    private var current: [SystemIconThemeAsset] { assets.filter { $0.variant == variant } }
    private var previewable: [SystemIconThemeAsset] { current.filter { $0.kind == .png && $0.preview != nil } }
    private var visible: [SystemIconThemeAsset] {
        query.isEmpty ? current : current.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }
    private var report: String {
        var lines = [
            surface.title,
            "Package: \(packageName)", "Variant: \(variant)",
            "Device OS: \(UIDevice.current.systemVersion)",
            "Preview only; native rendition compatibility has not been verified.",
            "\(previewable.count) readable PNGs · \(current.filter { $0.kind == .catalog }.count) catalogs · \(current.filter { $0.kind == .animation }.count) animation definitions",
            "Selected PNG artwork:"
        ]
        lines += previewable.filter { selected.contains($0.id) }.map { "- " + $0.name }
        lines += ["Unverified compiled resources:"] + current.filter { $0.kind != .png }.map { "- " + $0.name }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        List {
            Section {
                Button { importing = true } label: {
                    Label(L("Import theme ZIP"), systemImage: "folder.badge.plus")
                }
                .disabled(reading)
                if reading { ProgressView(L("Reading theme…")) }
                if !packageName.isEmpty { Text(packageName).foregroundStyle(.secondary) }
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            } footer: {
                Text(surface == .controlCenter
                     ? L("Import Plampy, Pulsar, or PlampyUIPro artwork. Only loose PNGs can be previewed; compiled catalogs and animation files are listed separately.")
                     : L("Import a ZIP with SettingsIcons or PreferencesIcons containing the Settings row PNG artwork."))
            }

            Section {
                Label(L("Preview only"), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Text(L("Settings and Control Center use system-specific assets. Native asset matching and replacement are not verified on this iOS build. No system files are changed."))
                    .font(.footnote).foregroundStyle(.secondary)
            }

            if !assets.isEmpty {
                Section {
                    Picker(L("Theme variant"), selection: $variant) {
                        ForEach(variants, id: \.self) { Text($0).tag($0) }
                    }
                    Text("\(previewable.count) " + L("readable PNGs"))
                    Text("\(current.filter { $0.kind == .catalog }.count) " + L("compiled catalogs"))
                    Text("\(current.filter { $0.kind == .animation }.count) " + L("animation definitions"))
                    HStack {
                        Button(L("Select all")) { selected = Set(previewable.map(\.id)) }
                            .buttonStyle(.borderless)
                        Spacer()
                        Button(L("Deselect all")) { selected.removeAll() }
                            .buttonStyle(.borderless)
                    }
                    .disabled(previewable.isEmpty)
                }

                Section(L("Artwork and resources")) {
                    ForEach(visible) { asset in
                        if let preview = asset.preview {
                            Button {
                                if selected.contains(asset.id) { selected.remove(asset.id) }
                                else { selected.insert(asset.id) }
                            } label: {
                                HStack(spacing: 12) {
                                    IconThumb(data: preview)
                                    VStack(alignment: .leading) {
                                        Text(asset.name).foregroundStyle(.primary)
                                        Text(L("PNG artwork")).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: selected.contains(asset.id) ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selected.contains(asset.id) ? Color.accentColor : Color.secondary)
                                }
                            }.buttonStyle(.plain)
                        } else {
                            HStack {
                                Image(systemName: asset.kind == .png ? "photo.badge.exclamationmark" : "doc")
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading) {
                                    Text(asset.name)
                                    Text(asset.kind == .png ? L("Unable to preview") : L(asset.kind.rawValue) + " · " + L("Not verified"))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                Section {
                    ShareLink(item: report) {
                        Label(L("Share compatibility report"), systemImage: "square.and.arrow.up")
                    }
                }
            }
        }
        .navigationTitle(surface.title)
        .searchable(text: $query, prompt: L("Search artwork"))
        .onChange(of: variant) { _ in selected = Set(previewable.map(\.id)) }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.zip]) { result in
            switch result {
            case .failure(let failure):
                if (failure as NSError).code != NSUserCancelledError { error = failure.localizedDescription }
            case .success(let url):
                importPackage(url)
            }
        }
    }

    private func importPackage(_ url: URL) {
        reading = true
        error = nil
        let mode = surface
        let scoped = url.startAccessingSecurityScopedResource()
        Task { @MainActor in
            defer { reading = false }
            do {
                let output = try await Task.detached(priority: .userInitiated) {
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let data = try ThemeImages.readArchive(from: url)
                    return try SystemIconThemeInventory.readZIP(data, surface: mode)
                }.value
                assets = output
                packageName = url.lastPathComponent
                variant = variants.first ?? ""
                selected = Set(previewable.map(\.id))
                query = ""
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
