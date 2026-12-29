// SPDX-License-Identifier: GPL-3.0-only
// Import artwork as a preview and compatibility inventory. Never install archive
// contents, run package code, or copy a legacy catalog into a system bundle.
import SwiftUI
import UniformTypeIdentifiers
import ImageIO
import UIKit

extension SystemIconThemeSurface {
    var title: String {
        switch self {
        case .settings: return L("Settings Icons")
        case .controlCenter: return L("Control Center")
        }
    }
}

/// Read from Files without retaining a security-scoped URL in a saved draft.
enum IconThemeFiles {
    static func read<ResultValue>(_ url: URL, using action: @escaping (URL) throws -> ResultValue) throws -> ResultValue {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var error: NSError?
        var result: Result<ResultValue, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: .withoutChanges,
                                                        error: &error) { readable in
            result = Result { try action(readable) }
        }
        if let error { throw error }
        guard let result else { throw SystemIconThemeInventory.ImportError.invalidPath }
        return try result.get()
    }

    static func directoryFiles(_ folder: URL, limit: Int) throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let root = try folder.resourceValues(forKeys: keys)
        guard root.isDirectory == true, root.isSymbolicLink != true else {
            throw SystemIconThemeInventory.ImportError.invalidPath
        }
        var scanError: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles],
            errorHandler: { _, error in scanError = error; return false }
        ) else { throw SystemIconThemeInventory.ImportError.invalidPath }

        var files: [URL] = []
        for (index, item) in enumerator.enumerated() {
            try Task.checkCancellation()
            guard index < limit else { throw SystemIconThemeInventory.ImportError.tooLarge }
            guard let url = item as? URL else { continue }
            let values = try url.resourceValues(forKeys: keys)
            if values.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            if values.isRegularFile == true { files.append(url) }
        }
        if let scanError { throw scanError }
        return files
    }

    static func regularFile(_ url: URL, limit: Int) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw SystemIconThemeInventory.ImportError.invalidPath
        }
        return try ThemeImages.read(url, limit: limit)
    }

    static func png(_ bytes: Data, square: Bool = false) throws -> Data {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              CGImageSourceGetCount(source) == 1,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              !square || width == height else { throw DesignError.image }
        return try ThemeImages.thumbnail(bytes, maximumDimension: square ? 1_024 : 384)
    }

    static func save<Value: Encodable>(_ value: Value, to url: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(value)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    static func draftURL(_ filename: String) -> URL {
        URL.applicationSupportDirectory.appendingPathComponent("IconThemeDrafts", isDirectory: true)
            .appendingPathComponent(filename)
    }
}

struct SystemIconThemeAsset: Identifiable, Codable {
    let id: String
    let variant: String
    let name: String
    let kind: SystemIconResourceKind
    let size: UInt64
    let checksum: UInt32?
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
            case .noArtwork: return L("No supported artwork found. For encrypted Misaka packages, export the loose PNG artwork first.")
            }
        }
    }

    static func readZIP(_ bytes: Data, surface: SystemIconThemeSurface) throws -> [SystemIconThemeAsset] {
        guard bytes.count <= 16 * 1_048_576 else { throw ImportError.tooLarge }
        let zip = try Archive(data: bytes, accessMode: .read, pathEncoding: nil)
        var assets: [String: SystemIconThemeAsset] = [:]
        var decoded = 0
        var savedBytes = 0

        for (index, entry) in zip.enumerated() {
            try Task.checkCancellation()
            guard index < maxEntries else { throw ImportError.tooLarge }
            guard entry.type != .symlink else { throw ImportError.invalidPath }
            guard entry.type == .file else { continue }
            guard let match = try SystemIconThemePaths.classify(entry.path), match.surface == surface else { continue }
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
                preview = try? IconThemeFiles.png(data)
                savedBytes += preview?.count ?? 0
                guard savedBytes <= maxDecoded else { throw ImportError.tooLarge }
            }
            // Catalogs and animation definitions are metadata-only. They are never decoded,
            // executed, extracted, or interpreted as compatible with the running OS.
            assets[id] = SystemIconThemeAsset(id: id, variant: match.variant, name: match.relative,
                                              kind: match.kind, size: entry.uncompressedSize,
                                              checksum: entry.checksum, preview: preview)
        }
        return try sorted(assets)
    }

    static func readPackage(_ original: URL, surface: SystemIconThemeSurface) throws -> [SystemIconThemeAsset] {
        try IconThemeFiles.read(original) { url in
            if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                return try Self.readFolder(url, surface: surface)
            }
            return try Self.readZIP(IconThemeFiles.regularFile(url, limit: 16 * 1_048_576), surface: surface)
        }
    }

    private static func readFolder(_ folder: URL, surface: SystemIconThemeSurface) throws -> [SystemIconThemeAsset] {
        var assets: [String: SystemIconThemeAsset] = [:]
        var decoded = 0
        var savedBytes = 0
        for url in try IconThemeFiles.directoryFiles(folder, limit: maxEntries) {
            let components = [folder.lastPathComponent] + Array(url.pathComponents.dropFirst(folder.pathComponents.count))
            let match: SystemIconThemePaths.AssetPath
            if let recognized = try SystemIconThemePaths.classify(components.joined(separator: "/")) {
                guard recognized.surface == surface else { continue }
                match = recognized
            } else {
                // A flat folder of explicitly named artwork can be imported directly.
                guard components.count == 2, url.pathExtension.lowercased() == "png",
                      surface.target(for: url.lastPathComponent) != nil else { continue }
                match = SystemIconThemePaths.AssetPath(surface: surface, variant: folder.lastPathComponent, relative: url.lastPathComponent, kind: .png)
            }
            let id = match.variant + "/" + match.kind.rawValue + "/" + match.relative
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            var preview: Data?
            if match.kind == .png {
                guard size <= maxPNG, size <= maxDecoded - decoded else { throw ImportError.tooLarge }
                let data = try IconThemeFiles.regularFile(url, limit: maxPNG)
                guard data.count <= maxDecoded - decoded else { throw ImportError.tooLarge }
                decoded += data.count
                preview = try? IconThemeFiles.png(data)
                savedBytes += preview?.count ?? 0
                guard savedBytes <= maxDecoded else { throw ImportError.tooLarge }
            }
            guard assets[id] == nil else { throw ImportError.duplicate }
            assets[id] = SystemIconThemeAsset(id: id, variant: match.variant, name: match.relative,
                                              kind: match.kind, size: UInt64(size), checksum: nil, preview: preview)
        }
        return try sorted(assets)
    }

    private static func sorted(_ assets: [String: SystemIconThemeAsset]) throws -> [SystemIconThemeAsset] {
        guard !assets.isEmpty else { throw ImportError.noArtwork }
        return assets.values.sorted {
            $0.variant == $1.variant ? $0.name.localizedStandardCompare($1.name) == .orderedAscending
                : $0.variant.localizedStandardCompare($1.variant) == .orderedAscending
        }
    }
}

private struct SystemIconDraft: Codable {
    var packageName = ""
    var assets: [SystemIconThemeAsset] = []
    var variant = ""
    var selected: [String: Set<String>] = [:]
    var overrides: [String: Data] = [:]
}

struct SystemIconThemeTool: View {
    let surface: SystemIconThemeSurface

    private enum ImportRequest: Equatable {
        case package, artwork(String)

        var contentTypes: [UTType] {
            switch self {
            case .package: return [.folder, .zip, UTType(filenameExtension: "misaka") ?? .item]
            case .artwork: return [.png]
            }
        }
    }

    @State private var draft = SystemIconDraft()
    @State private var request: ImportRequest = .package
    @State private var showingPicker = false
    @State private var reading = false
    @State private var loaded = false
    @State private var confirmReset = false
    @State private var query = ""
    @State private var error: String?

    private var draftURL: URL { IconThemeFiles.draftURL(surface.rawValue + ".plist") }
    private var variants: [String] { Set(draft.assets.map(\.variant)).sorted() }
    private var current: [SystemIconThemeAsset] { draft.assets.filter { $0.variant == draft.variant } }
    private var selected: Set<String> { draft.selected[draft.variant] ?? [] }
    private var selectable: Set<String> {
        Set(current.filter { $0.preview != nil }.map(\.id))
            .union(draft.overrides.keys.map { "override/" + $0 })
    }

    private func matches(_ name: String) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return term.isEmpty || name.localizedCaseInsensitiveContains(term)
    }

    private var matchedArtwork: [String: SystemIconThemeAsset] {
        var artwork: [String: SystemIconThemeAsset] = [:]
        for asset in current where asset.preview != nil {
            guard let target = surface.target(for: asset.name), artwork[target.id] == nil else { continue }
            artwork[target.id] = asset
        }
        return artwork
    }

    private var report: String {
        let selection = current.filter { selected.contains($0.id) }.map(\.name)
        let overrides = surface.targets.filter { selected.contains("override/" + $0.id) }.map(\.title)
        return ([
            surface.title,
            "Package: \(draft.packageName)",
            "Variant: \(draft.variant)",
            "Device OS: \(UIDevice.current.systemVersion)",
            "Preview only. System replacement is unavailable.",
            "Selected artwork"
        ] + selection + overrides + ["Unverified compiled resources"] +
        current.filter { $0.kind != .png }.map(\.name)).joined(separator: "\n")
    }

    var body: some View {
        let matchesByTarget = matchedArtwork
        List {
            Section {
                Button {
                    choose(.package)
                } label: {
                    Label(L("Import theme"), systemImage: "folder.badge.plus")
                }
                if reading { ProgressView(L("Reading artwork…")) }
                if !draft.packageName.isEmpty { Text(draft.packageName).foregroundStyle(.secondary) }
                if let error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                        .font(.footnote)
                }
            } footer: {
                Text(surface == .settings
                     ? L("Import a folder, ZIP, or compatible Misaka package with loose Settings PNGs.")
                     : L("Import a folder or archive with Control Center PNGs. Compiled catalogs and animations appear in the resource inventory."))
            }

            Section {
                Label(L("Preview only"), systemImage: "eye")
                    Text(L("System replacement is unavailable. Facet matches imported files to preview labels and saves your selections locally."))
                    .font(.footnote).foregroundStyle(.secondary)
            }

            if !variants.isEmpty || !draft.overrides.isEmpty {
                selectionSection
            }

            Section(surface == .settings ? L("Settings rows") : L("Module artwork")) {
                ForEach(surface.targets.filter { matches(L($0.title)) }) { target in
                    targetRow(target, imported: matchesByTarget[target.id])
                }
            }

            if !current.isEmpty {
                Section(L("Imported resources")) {
                    ForEach(current.filter { matches($0.name) }) { asset in
                        resourceRow(asset)
                    }
                }
            }

            if !draft.assets.isEmpty || !draft.overrides.isEmpty {
                Section {
                    ShareLink(item: report) {
                        Label(L("Share compatibility report"), systemImage: "square.and.arrow.up")
                    }
                    Button(L("Clear saved preview"), role: .destructive) { confirmReset = true }
                }
            }
        }
        .navigationTitle(surface.title)
        .searchable(text: $query, prompt: L("Search artwork"))
        .disabled(reading || !loaded)
        .task {
            guard !loaded else { return }
            defer { loaded = true }
            guard FileManager.default.fileExists(atPath: draftURL.path) else { return }
            do {
                let url = draftURL
                draft = try await Task.detached {
                    let bytes = try ThemeImages.read(url, limit: 48 * 1_048_576)
                    return try PropertyListDecoder().decode(SystemIconDraft.self, from: bytes)
                }.value
            } catch {
                self.error = error.localizedDescription
            }
        }
        .fileImporter(isPresented: $showingPicker, allowedContentTypes: request.contentTypes) { result in
            switch result {
            case .failure(let failure):
                if (failure as NSError).code != NSUserCancelledError { error = failure.localizedDescription }
            case .success(let url):
                importArtwork(url, for: request)
            }
        }
        .confirmationDialog(L("Clear saved preview?"), isPresented: $confirmReset, titleVisibility: .visible) {
            Button(L("Clear preview"), role: .destructive) { save(SystemIconDraft()) }
        } message: {
            Text(L("This clears the imported artwork, overrides, and selections saved in Facet."))
        }
    }

    private var selectionSection: some View {
        Section {
            if !variants.isEmpty {
                Picker(L("Theme variant"), selection: Binding(get: { draft.variant }, set: { value in
                    var next = draft
                    next.variant = value
                    if next.selected[value] == nil {
                        next.selected[value] = Set(next.assets.filter { $0.variant == value && $0.preview != nil }.map(\.id))
                    }
                    save(next)
                })) {
                    ForEach(variants, id: \.self) { Text($0).tag($0) }
                }
            }
            HStack {
                Button(L("Select all")) { select(selectable) }
                    .buttonStyle(.borderless)
                    .disabled(selectable.isEmpty)
                Spacer()
                Button(L("Deselect all")) { select([]) }
                    .buttonStyle(.borderless)
                    .disabled(selected.isEmpty)
            }
        } header: {
            Text("\(selected.intersection(selectable).count)/\(selectable.count) " + L("selected"))
        }
    }

    private func targetRow(_ target: SystemIconTarget, imported: SystemIconThemeAsset?) -> some View {
        let override = draft.overrides[target.id]
        let id = override != nil ? "override/" + target.id : imported?.id
        return HStack(spacing: 12) {
            if let data = override ?? imported?.preview {
                IconThumb(data: data)
            } else {
                Image(systemName: target.symbol)
                    .frame(width: 44, height: 44)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading) {
                Text(L(target.title))
                Text(override != nil ? L("Custom preview") : imported?.name ?? L("No imported artwork"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let id { selectionButton(id, name: L(target.title)) }
            Menu {
                Button { choose(.artwork(target.id)) } label: {
                    Label(L("Choose PNG"), systemImage: "photo")
                }
                if override != nil {
                    Button(role: .destructive) {
                        var next = draft
                        next.overrides.removeValue(forKey: target.id)
                        let key = "override/" + target.id
                        for variant in Array(next.selected.keys) { next.selected[variant]?.remove(key) }
                        save(next)
                    } label: {
                        Label(L("Remove custom preview"), systemImage: "arrow.uturn.backward")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel(L("Artwork options") + " · " + L(target.title))
        }
    }

    private func resourceRow(_ asset: SystemIconThemeAsset) -> some View {
        HStack(spacing: 12) {
            if let preview = asset.preview {
                IconThumb(data: preview)
            } else {
                Image(systemName: asset.kind == .png ? "photo.badge.exclamationmark" : "doc")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading) {
                Text(asset.name)
                Text(asset.kind == .png && asset.preview == nil ? L("Unable to preview") : L(asset.kind.rawValue))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if asset.preview != nil {
                Spacer()
                selectionButton(asset.id, name: asset.name)
            }
        }
    }

    private func selectionButton(_ id: String, name: String) -> some View {
        let isSelected = selected.contains(id)
        return Button {
            var next = selected
            if !next.insert(id).inserted { next.remove(id) }
            select(next)
        } label: {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func choose(_ next: ImportRequest) {
        request = next
        showingPicker = true
    }

    private func select(_ ids: Set<String>) {
        var next = draft
        next.selected[draft.variant] = ids
        save(next)
    }

    private func save(_ next: SystemIconDraft) {
        do {
            try IconThemeFiles.save(next, to: draftURL)
            draft = next
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func importArtwork(_ url: URL, for request: ImportRequest) {
        reading = true
        error = nil
        let mode = surface
        Task { @MainActor in
            defer { reading = false }
            do {
                var next = draft
                switch request {
                case .package:
                    let assets = try await Task.detached(priority: .userInitiated) {
                        try SystemIconThemeInventory.readPackage(url, surface: mode)
                    }.value
                    next.assets = assets
                    next.packageName = url.lastPathComponent
                    next.variant = assets.first?.variant ?? ""
                    next.selected = [next.variant: Set(assets.filter { $0.variant == next.variant && $0.preview != nil }.map(\.id))
                        .union(next.overrides.keys.map { "override/" + $0 })]
                case .artwork(let id):
                    let png = try await Task.detached(priority: .userInitiated) {
                        try IconThemeFiles.read(url) {
                            try IconThemeFiles.png(IconThemeFiles.regularFile($0, limit: 4 * 1_048_576))
                        }
                    }.value
                    next.overrides[id] = png
                    next.selected[next.variant, default: []].insert("override/" + id)
                }
                save(next)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
