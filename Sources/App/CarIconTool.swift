// SPDX-License-Identifier: GPL-3.0-only
//
//  CarIconTool.swift
//  真·改应用图标：直接重编目标 app 的 Assets.car（CoreUI 写入器）+ apfs 写回 + 清缓存。
//  列表（左图标右名字）→ 选 app → 选新图（浅色/暗色）→ 应用。
//
//  写入链路按 iOS 27.2.1 CoreUI 真实 selector 实现，真机行为以 Facet 日志为准。
//  暗色（UIAppearanceDark）写入待浅色跑通后接 key 层。
//

import SwiftUI
import PhotosUI
import UIKit
import UniformTypeIdentifiers
import ImageIO

struct CarIconTool: View {
    @ObservedObject private var krwAccess = KRWAccessManager.shared

    struct CarApp: Identifiable {
        let bundleID: String, name: String, hasCar: Bool
        var id: String { bundleID }
    }
    @State private var apps: [CarApp] = []
    @State private var appsLoaded = false
    @State private var search = ""
    @State private var showTheme = false

    private var filteredApps: [CarApp] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        let base = q.isEmpty ? apps
            : apps.filter { $0.name.lowercased().contains(q) || $0.bundleID.lowercased().contains(q) }
        return base.sorted {
            $0.hasCar != $1.hasCar ? $0.hasCar
                : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    var body: some View {
        KRWAccessGate {
            List {
                Section {
                    Button { showTheme = true } label: {
                        Label(L("Import theme folder"), systemImage: "folder.badge.plus")
                    }
                    .disabled(!appsLoaded || !apps.contains(where: { $0.hasCar }))
                }
                Section {
                    if !appsLoaded {
                        HStack { ProgressView(); Text(L("Loading installed apps…")).foregroundStyle(.secondary) }
                    } else if filteredApps.isEmpty {
                        Text(L("No installed apps found.")).foregroundStyle(.secondary)
                    } else {
                        ForEach(filteredApps) { app in
                            NavigationLink {
                                CarIconDetailView(bundleID: app.bundleID, appName: app.name)
                            } label: {
                                HStack(spacing: 12) {
                                    CarAppIcon(bundleID: app.bundleID).frame(width: 44, height: 44)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(app.name.isEmpty ? app.bundleID : app.name)
                                        Text(app.bundleID).font(.caption.monospaced())
                                            .foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    if !app.hasCar {
                                        Text(L("no CAR")).font(.caption2).foregroundStyle(.tertiary)
                                    }
                                }
                            }
                            .disabled(!app.hasCar)
                        }
                    }
                } footer: {
                    Text(L("Pick an app, then replace its real icon by rebuilding its Assets.car. Apps without an Assets.car are not supported."))
                }
            }
            .searchable(text: $search, prompt: L("Search apps"))
            .task { await loadApps() }
            .sheet(isPresented: $showTheme) {
                CarIconThemeFolderView(apps: apps)
            }
        }
        .navigationTitle(L("Modify App Icon"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func loadApps() async {
        guard !appsLoaded else { return }
        let list = await Task.detached(priority: .userInitiated) { () -> [CarApp] in
            FacetCarIconListApps().compactMap { d in
                guard let bid = d["bundleID"] as? String else { return nil }
                return CarApp(bundleID: bid,
                              name: (d["name"] as? String) ?? bid,
                              hasCar: (d["hasCar"] as? NSNumber)?.boolValue ?? false)
            }
        }.value
        apps = list
        appsLoaded = true
    }
}

// MARK: - Theme folder import (real app icons)

private struct CarThemeIcon: Identifiable {
    let id: String
    let name: String
    let png: Data
}

private struct CarThemeImport {
    let icons: [CarThemeIcon]
    let unmatched: Int
    let unreadable: Int

    private struct Candidate {
        let url: URL
        let priority: Int
    }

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

    static func read(folder: URL, apps: [CarIconTool.CarApp]) throws -> CarThemeImport {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }

        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let root = try folder.resourceValues(forKeys: keys)
        guard root.isDirectory == true, root.isSymbolicLink != true else {
            throw IconThemeError.invalidInput(L("Choose a theme folder."))
        }

        // Match only installed apps whose catalog is eligible in the existing tool.
        var installed: [String: CarIconTool.CarApp] = [:]
        for app in apps where app.hasCar {
            installed[app.bundleID.lowercased()] = app
        }
        var enumerationError: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles],
            errorHandler: { _, error in enumerationError = error; return false }
        ) else {
            throw IconThemeError.invalidInput(L("Cannot read theme folder."))
        }
        var flat: [URL] = []
        var iconBundles: [URL] = []
        var scanned = 0
        let rootIsIconBundles = folder.lastPathComponent.lowercased() == "iconbundles"
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            scanned += 1
            guard scanned <= 25_000 else {
                throw IconThemeError.invalidInput(L("Theme folder contains too many files."))
            }
            let values = try url.resourceValues(forKeys: keys)
            if values.isSymbolicLink == true {
                enumerator.skipDescendants()
                continue
            }
            guard values.isRegularFile == true, url.pathExtension.lowercased() == "png" else { continue }
            flat.append(url)
            let parentComponents = url.deletingLastPathComponent().pathComponents
                .dropFirst(folder.pathComponents.count)
            if rootIsIconBundles || parentComponents.contains(where: { $0.lowercased() == "iconbundles" }) {
                iconBundles.append(url)
            }
        }
        if let enumerationError { throw enumerationError }

        // When an IconBundles directory exists, ignore unrelated PNG artwork outside it.
        let files = iconBundles.isEmpty ? flat : iconBundles
        var groups: [String: [Candidate]] = [:]
        var unmatched = Set<String>()
        for url in files {
            guard let (name, priority) = bundleName(url) else { continue }
            let key = name.lowercased()
            guard installed[key] != nil else { unmatched.insert(key); continue }
            groups[key, default: []].append(Candidate(url: url, priority: priority))
        }

        var icons: [CarThemeIcon] = []
        var unreadable = 0
        var totalBytes = 0
        for key in groups.keys.sorted() {
            try Task.checkCancellation()
            guard let app = installed[key], let candidates = groups[key] else { continue }
            // Prefer a plain name; otherwise choose the highest scale, with a
            // deterministic path tie-breaker. Try another variant if one is corrupt.
            let sorted = candidates.sorted {
                $0.priority != $1.priority ? $0.priority > $1.priority : $0.url.path < $1.url.path
            }
            var artwork: Data?
            for candidate in sorted {
                artwork = autoreleasepool {
                    let options: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: 1024,
                    ]
                    guard let source = CGImageSourceCreateWithURL(candidate.url as CFURL, nil),
                          CGImageSourceGetType(source) as String? == UTType.png.identifier,
                          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                          image.width == image.height else { return nil }
                    return UIImage(cgImage: image).pngData()
                }
                if artwork != nil { break }
            }
            guard let png = artwork else { unreadable += 1; continue }
            totalBytes += png.count
            guard totalBytes <= 128 * 1024 * 1024 else {
                throw IconThemeError.invalidInput(L("Theme artwork exceeds the 128 MB import limit."))
            }
            icons.append(CarThemeIcon(id: app.bundleID, name: app.name, png: png))
        }
        icons.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return CarThemeImport(icons: icons, unmatched: unmatched.count, unreadable: unreadable)
    }
}

private struct CarIconThemeFolderView: View {
    let apps: [CarIconTool.CarApp]

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: AppModel
    @State private var picking = false
    @State private var reading = false
    @State private var busy = false
    @State private var folderName = ""
    @State private var imported: CarThemeImport?
    @State private var selected = Set<String>()
    @State private var search = ""
    @State private var useDark = false
    @State private var failure: String?
    @State private var progress = 0
    @State private var total = 0
    @State private var currentApp = ""
    @State private var feedback: ToolOperationFeedback?
    @State private var canRefresh = false
    @State private var confirmApply = false

    private var icons: [CarThemeIcon] { imported?.icons ?? [] }
    private var chosen: [CarThemeIcon] { icons.filter { selected.contains($0.id) } }
    private var visible: [CarThemeIcon] {
        let q = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty ? icons : icons.filter {
            $0.name.localizedCaseInsensitiveContains(q) || $0.id.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { picking = true } label: {
                        Label(folderName.isEmpty ? L("Choose theme folder") : folderName,
                              systemImage: "folder")
                    }
                    .disabled(reading || busy)
                    if reading { ProgressView(L("Reading theme…")) }
                    if let failure { Text(failure).foregroundStyle(.red) }
                    if let imported {
                        Text("\(imported.icons.count) " + L("matched apps") + " · \(imported.unmatched) " + L("unmatched") + " · \(imported.unreadable) " + L("unreadable"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle(L("Use same artwork for dark icons"), isOn: $useDark)
                        .disabled(busy)
                } footer: {
                    Text(L("Choose a folder containing square PNGs named by bundle ID, or a theme with an IconBundles folder. Only installed apps supported by Modify App Icon are matched."))
                }
                if !icons.isEmpty {
                    Section {
                        HStack {
                            Button(L("Select all")) { selected = Set(icons.map(\.id)) }
                                .buttonStyle(.borderless)
                            Spacer()
                            Button(L("Deselect all")) { selected.removeAll() }
                                .buttonStyle(.borderless)
                        }
                        .disabled(busy || reading)
                        ForEach(visible) { icon in
                            Button {
                                if selected.contains(icon.id) { selected.remove(icon.id) }
                                else { selected.insert(icon.id) }
                            } label: {
                                HStack(spacing: 12) {
                                    IconThumb(data: icon.png)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(icon.name.isEmpty ? icon.id : icon.name)
                                            .foregroundStyle(.primary)
                                        Text(icon.id).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: selected.contains(icon.id) ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selected.contains(icon.id) ? Color.accentColor : Color.secondary)
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected.contains(icon.id) ? .isSelected : [])
                            .disabled(busy || reading)
                        }
                    } header: {
                        Text("\(selected.count)/\(icons.count) " + L("selected"))
                    }
                }
                if busy {
                    Section {
                        ProgressView(value: Double(progress), total: Double(max(total, 1))) {
                            Text("\(progress)/\(total) · " + currentApp)
                        }
                    }
                }
                if let feedback {
                    Section { ToolFeedbackRow(feedback: feedback) }
                }
                if canRefresh {
                    Section {
                        Button {
                            canRefresh = false
                            model.respring()
                        } label: {
                            Label(L("Refresh icon cache (respring)"), systemImage: "arrow.clockwise")
                        }
                        .disabled(busy || reading)
                    } footer: {
                        Text(L("All selected icons were applied. Respring once to refresh the Home Screen."))
                    }
                }
            }
            .navigationTitle(L("Import icon theme"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, prompt: L("Search apps"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("Done")) { dismiss() }.disabled(busy || reading)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("Apply") + " (\(chosen.count))") { confirmApply = true }
                        .disabled(busy || reading || chosen.isEmpty || canRefresh)
                }
            }
            .interactiveDismissDisabled(busy || reading)
            .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
                switch result {
                case .failure(let error):
                    if (error as NSError).code != NSUserCancelledError { failure = error.localizedDescription }
                case .success(let url):
                    importFolder(url)
                }
            }
            .confirmationDialog(L("Apply selected icons?"), isPresented: $confirmApply, titleVisibility: .visible) {
                Button(L("Apply") + " (\(chosen.count))") { applySelected() }
                Button(L("Cancel"), role: .cancel) {}
            } message: {
                Text(L("Facet will replace the selected real app icons using its existing Modify App Icon tool. Layered icons may not fully change. If an operation fails, the batch stops."))
            }
        }
    }

    private func importFolder(_ url: URL) {
        reading = true
        failure = nil
        let installed = apps
        Task { @MainActor in
            defer { reading = false }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try CarThemeImport.read(folder: url, apps: installed)
                }.value
                imported = result
                folderName = url.lastPathComponent
                selected = Set(result.icons.map(\.id))
                search = ""
                feedback = nil
                canRefresh = false
                if result.icons.isEmpty {
                    failure = L("No readable PNGs matched supported installed apps.")
                }
            } catch {
                // Keep the previous preview on failed import.
                failure = error.localizedDescription
            }
        }
    }

    private func applySelected() {
        let items = chosen
        guard !busy, !reading, !items.isEmpty else { return }
        busy = true
        canRefresh = false
        feedback = nil
        progress = 0
        total = items.count
        let dark = useDark
        Task { @MainActor in
            defer { busy = false }
            for item in items {
                currentApp = item.name
                let result = await Task.detached(priority: .userInitiated) {
                    autoreleasepool { () -> ToolOperationFeedback in
                        guard let ui = UIImage(data: item.png), let cg = ui.cgImage else {
                            return ToolOperationFeedback(kind: .error, title: L("Cannot read PNG"))
                        }
                        let inspected = CarIconApply.inspect(bundleID: item.id)
                        guard !inspected.icons.isEmpty else {
                            return ToolOperationFeedback(kind: .error, title: L("No supported icon renditions"))
                        }
                        let result = CarIconApply.apply(bundleID: item.id, light: cg, dark: dark ? cg : nil)
                        if result.kind == .success || result.kind == .warning {
                            CarIconApply.saveApplied(item.id, light: ui, dark: dark ? ui : nil)
                        }
                        return result
                    }
                }.value
                guard result.kind == .success else {
                    feedback = ToolOperationFeedback(
                        kind: result.kind,
                        title: "\(progress)/\(items.count) " + L("icons applied; batch stopped"),
                        detail: item.id + " · " + result.title + (result.detail.map { " · " + $0 } ?? "")
                    )
                    return
                }
                progress += 1
                selected.remove(item.id)
            }
            feedback = ToolOperationFeedback(kind: .success, title: "\(progress)/\(items.count) " + L("icons applied"))
            canRefresh = true
        }
    }
}

// MARK: - Detail / apply

struct CarIconDetailView: View {
    let bundleID: String
    let appName: String

    @EnvironmentObject private var model: AppModel
    @State private var lightItem: PhotosPickerItem?
    @State private var lightImage: UIImage?
    @State private var darkItem: PhotosPickerItem?
    @State private var darkImage: UIImage?
    @State private var busy = false
    @State private var feedback: ToolOperationFeedback?
    @State private var iconInfo: [[AnyHashable: Any]]?   // nil = not inspected yet
    @State private var layered = false                   // iOS 26 Liquid Glass layered icon

    var body: some View {
        List {
            Section {
                HStack(spacing: 16) {
                    CarAppIcon(bundleID: bundleID).frame(width: 60, height: 60)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appName).font(.headline)
                        Text(bundleID).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                }
            }

            if let iconInfo, iconInfo.isEmpty {
                Section {
                    Label(L("This app's icon is not inside its Assets.car (likely a loose PNG). Editing the car cannot change it."),
                          systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.orange)
                }
            } else if layered {
                Section {
                    Label(L("This app uses an iOS 26 layered (Liquid Glass) icon. Replacing it may not fully take effect — support is not guaranteed."),
                          systemImage: "square.3.layers.3d")
                        .font(.footnote).foregroundStyle(.orange)
                }
            }

            Section {
                iconSlot(title: L("Light icon"), image: lightImage, item: $lightItem)
                iconSlot(title: L("Dark icon"), image: darkImage, item: $darkItem)
                Button { apply() } label: {
                    Label(L("Apply icon"), systemImage: "checkmark.circle")
                }
                .disabled(busy || (lightImage == nil && darkImage == nil) || (iconInfo?.isEmpty ?? false))
            } footer: {
                Text(L("Set a light and/or dark icon. The images are rebuilt into the app's Assets.car (a separate dark variant is synthesized even if the app ships none). A backup is saved first; use Restore to revert."))
            }

            Section {
                Button { refresh() } label: {
                    Label(L("Refresh icon cache (respring)"), systemImage: "arrow.clockwise")
                }.disabled(busy)
                Button(role: .destructive) { restore() } label: {
                    Label(L("Restore original icon"), systemImage: "arrow.uturn.backward")
                }.disabled(busy)
            } footer: {
                Text(L("If the home screen still shows the old icon, tap Refresh to invalidate the icon cache and respring."))
            }

            if let feedback {
                Section { ToolFeedbackRow(feedback: feedback) }
            }
        }
        .navigationTitle(appName)
        .navigationBarTitleDisplayMode(.inline)
        .overlay { if busy { ProgressView().controlSize(.large) } }
        .task(id: bundleID) {
            let bid = bundleID
            // Restore previously-applied icons into the slots so the page reflects
            // what is currently on this app (persisted across launches).
            if lightImage == nil { lightImage = CarIconApply.loadApplied(bid, dark: false) }
            if darkImage == nil { darkImage = CarIconApply.loadApplied(bid, dark: true) }
            let result = await Task.detached(priority: .userInitiated) {
                CarIconApply.inspect(bundleID: bid)
            }.value
            iconInfo = result.icons
            layered = result.layered
        }
        .onChange(of: lightItem) { item in load(item) { lightImage = $0 } }
        .onChange(of: darkItem) { item in load(item) { darkImage = $0 } }
    }

    @ViewBuilder
    private func iconSlot(title: String, image: UIImage?, item: Binding<PhotosPickerItem?>) -> some View {
        PhotosPicker(selection: item, matching: .images) {
            HStack(spacing: 12) {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                } else {
                    RoundedRectangle(cornerRadius: 10).fill(Color(white: 0.92))
                        .frame(width: 44, height: 44)
                        .overlay(Image(systemName: "photo").foregroundStyle(.secondary))
                }
                Text(title)
                Spacer()
                Text(image == nil ? L("Choose") : L("Change")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func load(_ item: PhotosPickerItem?, into set: @escaping (UIImage) -> Void) {
        guard let item else { return }
        Task {
            if let data = try? await item.loadTransferable(type: Data.self),
               let img = UIImage(data: data) { set(img) }
        }
    }

    private func apply() {
        busy = true; feedback = nil
        let bid = bundleID
        let lightUI = lightImage, darkUI = darkImage
        let light = lightImage?.cgImage
        let dark = darkImage?.cgImage
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) {
                CarIconApply.apply(bundleID: bid, light: light, dark: dark)
            }.value
            feedback = result
            busy = false
            if result.kind == .success || result.kind == .warning {
                // Persist the chosen images so the slots still show them next time.
                CarIconApply.saveApplied(bid, light: lightUI, dark: darkUI)
            }
            // Chain into the SAME SpringBoard respring the home page uses (parks the
            // carrier then SIGKILLs/NeoSprings), so the icon actually reloads.
            if result.kind == .success { model.respring() }
        }
    }

    private func refresh() {
        busy = true; feedback = nil
        let bid = bundleID
        Task { @MainActor in
            await Task.detached(priority: .userInitiated) {
                FacetCarIconInvalidateIconCache(bid)
            }.value
            busy = false
            model.respring()   // same respring as the home page
        }
    }

    private func restore() {
        busy = true; feedback = nil
        let bid = bundleID
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) {
                CarIconApply.restore(bundleID: bid)
            }.value
            feedback = result
            busy = false
            if result.kind == .success {
                lightImage = nil; darkImage = nil   // slots reflect the reverted state
                model.respring()
            }
        }
    }
}

// MARK: - Apply orchestration (locate → rebuild car → apfs write-back → bust cache)

enum CarIconApply {
    private static var backupDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CarIconOriginals", isDirectory: true)
    }
    private static func backupURL(_ bundleID: String) -> URL {
        backupDir.appendingPathComponent(bundleID + ".car")
    }

    // Persisted copies of the images the user applied, so the detail page can
    // re-show them next launch (otherwise the slots look empty / unchanged).
    private static var appliedDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CarIconApplied", isDirectory: true)
    }
    private static func appliedURL(_ bundleID: String, dark: Bool) -> URL {
        appliedDir.appendingPathComponent("\(bundleID).\(dark ? "dark" : "light").png")
    }
    static func saveApplied(_ bundleID: String, light: UIImage?, dark: UIImage?) {
        try? FileManager.default.createDirectory(at: appliedDir, withIntermediateDirectories: true)
        if let light, let d = light.pngData() { try? d.write(to: appliedURL(bundleID, dark: false), options: .atomic) }
        if let dark, let d = dark.pngData() { try? d.write(to: appliedURL(bundleID, dark: true), options: .atomic) }
    }
    static func loadApplied(_ bundleID: String, dark: Bool) -> UIImage? {
        guard let d = try? Data(contentsOf: appliedURL(bundleID, dark: dark)) else { return nil }
        return UIImage(data: d)
    }
    private static func clearApplied(_ bundleID: String) {
        try? FileManager.default.removeItem(at: appliedURL(bundleID, dark: false))
        try? FileManager.default.removeItem(at: appliedURL(bundleID, dark: true))
    }

    /// Reports the app's AppIcon renditions inside its Assets.car (empty = icon is
    /// not in the car, e.g. a loose PNG, so car editing cannot change it).
    static func inspect(bundleID: String) -> (icons: [[AnyHashable: Any]], layered: Bool) {
        var iconName: NSString?, failure: NSString?
        guard let car = FacetCarIconLocate(bundleID, &iconName, &failure) else { return ([], false) }
        let icons = (FacetCarIconInspectIcons(car, nil) ?? []).map { $0 }
        return (icons, FacetCarIconHasLayeredIcon(car))
    }

    static func apply(bundleID: String, light: CGImage?, dark: CGImage?) -> ToolOperationFeedback {
        guard light != nil || dark != nil else { return err(L("No icon selected"), nil) }
        var iconName: NSString?, failure: NSString?
        guard let car = FacetCarIconLocate(bundleID, &iconName, &failure) else {
            return err(L("Could not locate the app's Assets.car"), failure)
        }
        // Do not modify a catalog unless an original backup is available.
        let originalURL = backupURL(bundleID)
        do {
            if !FileManager.default.fileExists(atPath: originalURL.path) {
                guard let data = ToolBackendRegistry.shared.readFile(at: car) ?? FileManager.default.contents(atPath: car),
                      !data.isEmpty else {
                    return err(L("Could not save original icon backup"), nil)
                }
                try FileManager.default.createDirectory(at: backupDir, withIntermediateDirectories: true)
                try data.write(to: originalURL, options: .atomic)
                guard try Data(contentsOf: originalURL) == data else {
                    try? FileManager.default.removeItem(at: originalURL)
                    return err(L("Could not verify original icon backup"), nil)
                }
            } else {
                let attributes = try FileManager.default.attributesOfItem(atPath: originalURL.path)
                guard let size = attributes[.size] as? NSNumber, size.int64Value > 0 else {
                    return err(L("Original icon backup is empty"), nil)
                }
            }
        } catch {
            return err(L("Could not save original icon backup"), error.localizedDescription as NSString)
        }
        var replaced: Int = 0, createdDark: ObjCBool = false, f2: NSString?
        // Key-preserving CoreUI re-encode of the AppIcon renditions (AssetCatalogWrapper
        // recipe): reuses each rendition's key, rebuilds its CSI from the new image,
        // compacts the car. Dark variant synthesized when the app ships none.
        guard let tempCar = FacetCarIconBuildPatched2(car, light, dark, &replaced, &createdDark, &f2) else {
            return err(L("Could not rebuild the Assets.car"), f2)
        }
        defer { try? FileManager.default.removeItem(atPath: tempCar) }
        guard let newBytes = FileManager.default.contents(atPath: tempCar) else {
            return err(L("Could not read the rebuilt Assets.car"), nil)
        }
        // The write-back (apfs chown) and cache bust are several KRW ops; hold the
        // socket carrier armed once around them so they share a single arm/park
        // (one ANE load) instead of one per op.
        krw_socket_arm_hold_begin()
        let (writeErr, writeInfo) = writeBack(newBytes, to: car)
        krw_socket_arm_hold_end()
        if let e = writeErr { return err(L("Could not write the Assets.car back"), e as NSString) }
        // Tell iconservicesagent to drop this app's rendered icon so it re-renders
        // from the changed CAR; respring alone does not invalidate the cache.
        FacetCarIconInvalidateIconCache(bundleID)
        var detail = "\(L("Replaced renditions")): \(replaced)"
        if createdDark.boolValue { detail += " · " + L("dark icon synthesized") }
        detail += " · " + writeInfo
        let persisted = writeInfo.contains("✓")
        return ToolOperationFeedback(kind: persisted ? .success : .warning,
                                     title: persisted ? L("Icon applied") : L("Written but not verified on disk"),
                                     detail: detail)
    }

    static func restore(bundleID: String) -> ToolOperationFeedback {
        guard let data = try? Data(contentsOf: backupURL(bundleID)) else {
            return ToolOperationFeedback(kind: .warning, title: L("No backup to restore"))
        }
        var iconName: NSString?, failure: NSString?
        guard let car = FacetCarIconLocate(bundleID, &iconName, &failure) else {
            return err(L("Could not locate the app's Assets.car"), failure)
        }
        krw_socket_arm_hold_begin()
        let (writeErr, writeInfo) = writeBack(data, to: car)
        krw_socket_arm_hold_end()
        if let e = writeErr { return err(L("Could not write the Assets.car back"), e as NSString) }
        FacetCarIconInvalidateIconCache(bundleID)
        clearApplied(bundleID)
        return ToolOperationFeedback(kind: .success, title: L("Original icon restored"), detail: writeInfo)
    }

    /// Writes `data` (any size) back over the root-owned car in another app's
    /// bundle. The container sandbox denies a fresh write-open on another bundle
    /// even after an apfs chown, so:
    ///   1. issue a read-write sandbox extension for this exact path (forged via
    ///      KRW, the same mechanism as activation) + apfs-chown the inode to us,
    ///      then try a real open — this is the only route that can GROW the file;
    ///   2. if that still fails (open EPERM), fall back to the FWRITE-flip writer
    ///      (writeDirectly), which sidesteps the sandbox but cannot grow a file,
    ///      so it only succeeds when the new car is <= the original size.
    /// Returns (error, info). `info` names the path taken and the verified
    /// on-disk size, surfaced in the UI so persistence can be judged without logs.
    private static func writeBack(_ data: Data, to path: String) -> (err: String?, info: String) {
        var f0: NSString?
        _ = FacetKRWIssueSandboxTokens([path], &f0)   // best-effort RW extension for this path
        var f2: NSString?
        _ = FacetKRWFileOwnPath(path, getuid(), getgid(), &f2)   // POSIX: become owner
        let fd = open(path, O_WRONLY | O_TRUNC | O_NOFOLLOW)
        if fd >= 0 {
            let ok = data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }
                var off = 0
                while off < raw.count {
                    let n = write(fd, base + off, raw.count - off)
                    if n <= 0 { return false }
                    off += n
                }
                return true
            }
            fsync(fd)
            _ = fcntl(fd, F_FULLFSYNC)   // force the blocks to the device, not just UBC
            close(fd)
            if !ok { return ("write failed", "real-open") }
            return (nil, "real-open · " + diskCheck(data, at: path))
        }
        let openErr = errno
        // Middle path: FWRITE-flip descriptor + explicit ftruncate. The fresh
        // write-open above is sandbox-blocked, but flipping FWRITE on an
        // already-open read fd sidesteps the sandbox, and because we chowned the
        // inode to ourselves ftruncate now authorizes — so this can GROW another
        // app's file (which plain writeDirectly cannot).
        let (handle, _) = KRWUnlockedDescriptor.open(path)
        if let handle {
            let gfd = handle.fd
            var ok = false
            if ftruncate(gfd, off_t(data.count)) == 0 {
                lseek(gfd, 0, SEEK_SET)
                ok = data.withUnsafeBytes { raw -> Bool in
                    guard let base = raw.baseAddress else { return true }
                    var off = 0
                    while off < raw.count {
                        let n = write(gfd, base + off, raw.count - off)
                        if n <= 0 { return false }
                        off += n
                    }
                    return true
                }
                fsync(gfd); _ = fcntl(gfd, F_FULLFSYNC)
            }
            handle.closeAll()
            if ok { return (nil, "ftruncate-grow · " + diskCheck(data, at: path)) }
        }
        // Last resort: writeDirectly (pads for <= original; cannot grow).
        let r = KRWSystemToolBackend.writeDirectly(data, to: path)
        let origSize = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int
        if !r.ok {
            if let origSize, data.count > origSize {
                return ("open EPERM(\(openErr)); new car \(data.count)B > original \(origSize)B — cannot grow another app's file. Use a simpler/smaller icon.", "")
            }
            return ("open EPERM(\(openErr)); fallback: \(r.message)", "")
        }
        return (nil, "fileglob-fallback · " + diskCheck(data, at: path))
    }

    /// Re-reads the file bypassing the buffer cache (F_NOCACHE) and compares size
    /// + head/tail samples to what we wrote — tells us whether the bytes really
    /// hit disk (vs a buffer-cache-only write that a reboot would discard).
    private static func diskCheck(_ expected: Data, at path: String) -> String {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return "verify?: reopen errno \(errno)" }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        var st = stat()
        guard fstat(fd, &st) == 0 else { return "verify?: fstat errno \(errno)" }
        let sz = Int(st.st_size)
        if sz != expected.count { return "on-disk \(sz)B≠\(expected.count)B NOT-persisted" }
        let chunk = min(65536, expected.count)
        if chunk > 0 {
            var head = [UInt8](repeating: 0, count: chunk)
            lseek(fd, 0, SEEK_SET)
            let rh = read(fd, &head, chunk)
            var tail = [UInt8](repeating: 0, count: chunk)
            lseek(fd, off_t(expected.count - chunk), SEEK_SET)
            let rt = read(fd, &tail, chunk)
            let eHead = Array(expected.prefix(chunk))
            let eTail = Array(expected.suffix(chunk))
            if rh != chunk || rt != chunk || head != eHead || tail != eTail {
                return "bytes-differ NOT-persisted"
            }
        }
        return "persisted \(ByteCountFormatter.string(fromByteCount: Int64(sz), countStyle: .file)) ✓"
    }

    private static func err(_ title: String, _ detail: NSString?) -> ToolOperationFeedback {
        ToolOperationFeedback(kind: .error, title: title, detail: detail as String?)
    }
}

// MARK: - App icon thumbnail

/// Serializes + caches app-icon lookups. The private icon API talks to
/// iconservicesagent over XPC; firing it per-row concurrently is slow and
/// hammers the daemon, so loads run one at a time through this actor and the
/// result is cached.
actor CarIconLoader {
    static let shared = CarIconLoader()
    private let cache = NSCache<NSString, UIImage>()
    func icon(_ bundleID: String) -> UIImage? {
        if let c = cache.object(forKey: bundleID as NSString) { return c }
        guard let img = FacetCarIconAppIcon(bundleID) else { return nil }
        cache.setObject(img, forKey: bundleID as NSString)
        return img
    }
}

struct CarAppIcon: View {
    let bundleID: String
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 9))
            } else {
                RoundedRectangle(cornerRadius: 9).fill(Color(white: 0.9))
                    .overlay(Image(systemName: "app.dashed").foregroundStyle(.secondary))
            }
        }
        .task(id: bundleID) {
            let img = await CarIconLoader.shared.icon(bundleID)
            if !Task.isCancelled { image = img }
        }
    }
}
