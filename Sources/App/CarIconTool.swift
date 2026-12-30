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

@MainActor
private func runCarIconWrite(_ work: @escaping () -> ToolOperationFeedback) async -> ToolOperationFeedback {
    let access = KRWAccessManager.shared
    guard access.isActive, UIApplication.shared.applicationState == .active else {
        return ToolOperationFeedback(kind: .warning, title: L("System access is paused. Return to Facet and try again."))
    }
    return await withCheckedContinuation { continuation in
        access.performWrite(work) { continuation.resume(returning: $0) }
    }
}

struct CarIconTool: View {
    @EnvironmentObject private var model: AppModel

    struct CarApp: Identifiable {
        let bundleID: String, name: String, hasCar: Bool
        var id: String { bundleID }
    }
    @State private var apps: [CarApp] = []
    @State private var appsLoaded = false
    @State private var search = ""
    @State private var showTheme = false
    @State private var confirmRestoreAll = false
    @State private var confirmRespring = false
    @State private var restoring = false
    @State private var restoreProgress = 0
    @State private var restoreTotal = 0
    @State private var feedback: ToolOperationFeedback?

    private var filteredApps: [CarApp] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        let base = q.isEmpty ? apps
            : apps.filter { $0.name.lowercased().contains(q) || $0.bundleID.lowercased().contains(q) }
        return base.sorted {
            $0.hasCar != $1.hasCar ? $0.hasCar
                : $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }

    private var restorableApps: [CarApp] {
        apps.filter { CarIconApply.hasBackup($0.bundleID) }
    }

    var body: some View {
        KRWAccessGate {
            List {
                Section {
                    Button { showTheme = true } label: {
                        Label(L("Select icon theme folder"), systemImage: "folder.badge.plus")
                    }
                    .disabled(restoring || !appsLoaded || !apps.contains(where: { $0.hasCar }))
                }
                Section {
                    Button(role: .destructive) { confirmRestoreAll = true } label: {
                        Label(L("Restore all backed-up apps"), systemImage: "arrow.uturn.backward")
                    }
                    .disabled(restorableApps.isEmpty || restoring)
                    Button { confirmRespring = true } label: {
                        Label(L("Respring"), systemImage: "arrow.clockwise")
                    }
                    .disabled(restoring)
                    if restoring {
                        ProgressView(value: Double(restoreProgress), total: Double(max(1, restoreTotal))) {
                            Text(L("Restoring original catalogs"))
                        }
                    }
                    if let feedback { ToolFeedbackRow(feedback: feedback) }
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
                            .disabled(restoring || !app.hasCar)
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
        .navigationTitle(L("App Icons"))
        .confirmationDialog(L("Restore all backed-up apps?"), isPresented: $confirmRestoreAll, titleVisibility: .visible) {
            Button(L("Restore all"), role: .destructive) { restoreAll() }
        } message: {
            Text(L("Facet will restore saved catalogs for the matching installed app versions. Review any skipped apps in the result."))
        }
        .confirmationDialog(L("Respring now?"), isPresented: $confirmRespring, titleVisibility: .visible) {
            Button(L("Respring")) { model.respring() }
        } message: {
            Text(L("SpringBoard will restart and reload the Home Screen."))
        }
    }

    private func restoreAll() {
        let items = restorableApps.map(\.bundleID)
        guard !items.isEmpty, !restoring else { return }
        restoring = true
        restoreProgress = 0
        restoreTotal = items.count
        feedback = nil
        Task { @MainActor in
            defer { restoring = false }
            var restored = 0
            var failures: [String] = []
            for bundleID in items {
                let result = await runCarIconWrite {
                    CarIconApply.restore(bundleID: bundleID)
                }
                restoreProgress += 1
                if result.kind == .success {
                    restored += 1
                } else {
                    failures.append(bundleID + " - " + result.title)
                }
            }
            feedback = ToolOperationFeedback(kind: failures.isEmpty ? .success : .warning,
                                             title: "(restored)/(items.count) " + L("catalogs restored or already original"),
                                             detail: failures.isEmpty ? nil : failures.joined(separator: "\n"))
        }
    }

    private func loadApps() async {
        guard !appsLoaded else { return }
        let list = await Task.detached(priority: .userInitiated) { () -> [CarApp] in
            FacetCarIconListApps().compactMap { d in
                guard let bid = d["bundleID"] as? String else { return nil }
                guard IconLayout.validBundleID(bid), bid != Bundle.main.bundleIdentifier else { return nil }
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

private struct CarThemeIcon: Identifiable, Codable {
    let id: String
    let name: String
    let png: Data
}

private struct CarThemeImport: Codable {
    let icons: [CarThemeIcon]
    let unmatched: Int
    let unreadable: Int

    private struct Candidate {
        let url: URL
        let priority: Int
    }

    static func read(folder: URL, apps: [CarIconTool.CarApp]) throws -> CarThemeImport {
        try IconThemeFiles.read(folder) { try Self.readCoordinated(folder: $0, apps: apps) }
    }

    private static func readCoordinated(folder: URL, apps: [CarIconTool.CarApp]) throws -> CarThemeImport {
        var installed: [String: CarIconTool.CarApp] = [:]
        for app in apps where app.hasCar {
            installed[app.bundleID.lowercased()] = app
        }
        let flat = try IconThemeFiles.directoryFiles(folder, limit: 25_000)
            .filter { $0.pathExtension.lowercased() == "png" }
        let rootIsIconBundles = folder.lastPathComponent.lowercased() == "iconbundles"
        let iconBundles = flat.filter { url in
            let parentComponents = url.deletingLastPathComponent().pathComponents.dropFirst(folder.pathComponents.count)
            return rootIsIconBundles || parentComponents.contains { $0.lowercased() == "iconbundles" }
        }

        // Prefer IconBundles. A folder of standalone icons uses only its top-level PNGs.
        let files = iconBundles.isEmpty ? flat.filter { $0.deletingLastPathComponent().path == folder.path } : iconBundles
        var groups: [String: [Candidate]] = [:]
        var unmatched = Set<String>()
        for url in files {
            guard let (name, priority) = CarIconFilename.bundleName(url) else { continue }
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
                    guard let bytes = try? IconThemeFiles.regularFile(candidate.url, limit: 4 * 1_048_576) else { return nil }
                    return try? IconThemeFiles.png(bytes, square: true)
                }
                if artwork != nil { break }
            }
            guard let png = artwork else { unreadable += 1; continue }
            totalBytes += png.count
            guard totalBytes <= 32 * 1_048_576 else {
                throw IconThemeError.invalidInput(L("Theme artwork exceeds the 32 MB import limit."))
            }
            icons.append(CarThemeIcon(id: app.bundleID, name: app.name, png: png))
        }
        icons.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return CarThemeImport(icons: icons, unmatched: unmatched.count, unreadable: unreadable)
    }
}

private struct CarIconDraft: Codable {
    static let url = IconThemeFiles.draftURL("app-icons.plist")
    let folderName: String
    let theme: CarThemeImport
    var overrides: [String: Data] = [:]
}

private struct CarIconThemeFolderView: View {
    let apps: [CarIconTool.CarApp]

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: AppModel
    @State private var picking = false
    @State private var reading = false
    @State private var busy = false
    @State private var draft: CarIconDraft?
    @State private var overriding: String?
    @State private var loaded = false
    @AppStorage("Facet.carIconDraft.selection") private var savedSelection = Data()
    @AppStorage("Facet.carIconDraft.dark") private var useDark = false
    @State private var search = ""
    @State private var failure: String?
    @State private var progress = 0
    @State private var total = 0
    @State private var currentApp = ""
    @State private var feedback: ToolOperationFeedback?
    @State private var canRefresh = false
    @State private var confirmApply = false

    private var selected: Set<String> {
        (try? PropertyListDecoder().decode(Set<String>.self, from: savedSelection)) ?? []
    }
    private var icons: [CarThemeIcon] {
        let eligible = Set(apps.filter { $0.hasCar }.map(\.bundleID))
        return (draft?.theme.icons ?? []).filter { eligible.contains($0.id) }.map {
            CarThemeIcon(id: $0.id, name: $0.name, png: draft?.overrides[$0.id] ?? $0.png)
        }
    }

    private func select(_ ids: Set<String>) {
        if let bytes = try? PropertyListEncoder().encode(ids) { savedSelection = bytes }
    }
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
                    Button {
                        overriding = nil
                        picking = true
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(draft == nil ? L("Select icon theme folder") : L("Change icon theme folder"),
                                  systemImage: "folder")
                            if let folder = draft?.folderName {
                                Text(folder).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(reading || busy || !loaded)
                    if reading { ProgressView(L("Reading theme…")) }
                    if let failure { Text(failure).foregroundStyle(.red) }
                    if let imported = draft?.theme {
                        Text("\(imported.icons.count) " + L("matched apps") + " · \(imported.unmatched) " + L("unmatched") + " · \(imported.unreadable) " + L("unreadable"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle(L("Use same artwork for dark icons"), isOn: $useDark)
                        .disabled(busy)
                } footer: {
                    Text(L("Choose square PNGs named by bundle ID or a theme containing IconBundles. Touch and hold a matched row to choose an override."))
                }
                if !icons.isEmpty {
                    Section {
                        HStack {
                            Button(L("Select all") + " (\(icons.count))") { select(Set(icons.map(\.id))) }
                                .buttonStyle(.borderless)
                                .disabled(chosen.count == icons.count)
                            Spacer()
                            Button(L("Deselect all")) { select([]) }
                                .buttonStyle(.borderless)
                                .disabled(chosen.isEmpty)
                        }
                        .disabled(busy || reading)
                        ForEach(visible) { icon in
                            Button {
                                var next = selected
                                if !next.insert(icon.id).inserted { next.remove(icon.id) }
                                select(next)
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
                            .contextMenu {
                                Button {
                                    overriding = icon.id
                                    picking = true
                                } label: {
                                    Label(L("Choose PNG override"), systemImage: "photo")
                                }
                                if draft?.overrides[icon.id] != nil {
                                    Button {
                                        guard var next = draft else { return }
                                        next.overrides.removeValue(forKey: icon.id)
                                        save(next)
                                    } label: {
                                        Label(L("Remove override"), systemImage: "arrow.uturn.backward")
                                    }
                                }
                            }
                            .disabled(busy || reading)
                        }
                    } header: {
                        Text("\(chosen.count)/\(icons.count) " + L("selected"))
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
                        Text(L("Respring to reload the Home Screen and check the rendered icons."))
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
                        .disabled(busy || reading || !loaded || chosen.isEmpty)
                }
            }
            .interactiveDismissDisabled(busy || reading)
            .task {
                guard !loaded else { return }
                defer { loaded = true }
                guard FileManager.default.fileExists(atPath: CarIconDraft.url.path) else { return }
                do {
                    draft = try await Task.detached {
                        let data = try ThemeImages.read(CarIconDraft.url, limit: 64 * 1_048_576)
                        return try PropertyListDecoder().decode(CarIconDraft.self, from: data)
                    }.value
                } catch {
                    failure = error.localizedDescription
                }
            }
            .fileImporter(isPresented: $picking, allowedContentTypes: overriding == nil ? [.folder] : [.png]) { result in
                switch result {
                case .failure(let error):
                    if (error as NSError).code != NSUserCancelledError { failure = error.localizedDescription }
                case .success(let url):
                    if let overriding { importOverride(url, bundleID: overriding) }
                    else { importFolder(url) }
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
                guard !result.icons.isEmpty else {
                    failure = L("No readable PNGs matched supported installed apps.")
                    return
                }
                if save(CarIconDraft(folderName: url.lastPathComponent, theme: result)) {
                    select(Set(result.icons.map(\.id)))
                    search = ""
                    feedback = nil
                }
            } catch {
                // Keep the previous preview on failed import.
                failure = error.localizedDescription
            }
        }
    }

    @discardableResult
    private func save(_ next: CarIconDraft) -> Bool {
        do {
            guard next.overrides.values.reduce(0, { $0 + $1.count }) <= 16 * 1_048_576 else {
                throw SystemIconThemeInventory.ImportError.tooLarge
            }
            try IconThemeFiles.save(next, to: CarIconDraft.url)
            draft = next
            failure = nil
            return true
        } catch {
            failure = error.localizedDescription
            return false
        }
    }

    private func importOverride(_ url: URL, bundleID: String) {
        reading = true
        failure = nil
        Task { @MainActor in
            defer { reading = false }
            do {
                let png = try await Task.detached(priority: .userInitiated) {
                    try IconThemeFiles.read(url) {
                        try IconThemeFiles.png(IconThemeFiles.regularFile($0, limit: 4 * 1_048_576), square: true)
                    }
                }.value
                guard var next = draft else { return }
                next.overrides[bundleID] = png
                if save(next) { select(selected.union([bundleID])) }
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private func applySelected() {
        let items = chosen
        guard !busy, !reading, loaded, !items.isEmpty else { return }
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
                let result = await runCarIconWrite {
                    autoreleasepool { () -> ToolOperationFeedback in
                        guard let ui = UIImage(data: item.png), let cg = ui.cgImage else {
                            return ToolOperationFeedback(kind: .error, title: L("Cannot read PNG"))
                        }
                        let inspected = CarIconApply.inspect(bundleID: item.id)
                        guard !inspected.icons.isEmpty else {
                            return ToolOperationFeedback(kind: .error, title: L("No supported icon renditions"))
                        }
                        let result = CarIconApply.apply(bundleID: item.id, light: cg, dark: dark ? cg : nil)
                        if result.kind == .success {
                            CarIconApply.saveApplied(item.id, light: ui, dark: dark ? ui : nil)
                        }
                        return result
                    }
                }
                guard result.kind == .success else {
                    canRefresh = progress > 0 || result.kind == .warning
                    feedback = ToolOperationFeedback(
                        kind: result.kind,
                        title: "\(progress)/\(items.count) " + L("catalog writes verified. Batch stopped."),
                        detail: item.id + " · " + result.title + (result.detail.map { " · " + $0 } ?? "")
                    )
                    return
                }
                progress += 1
                select(selected.subtracting([item.id]))
            }
            feedback = ToolOperationFeedback(kind: .success, title: "\(progress)/\(items.count) " + L("catalog writes verified"))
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
    @State private var confirmApply = false
    @State private var confirmRestore = false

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
                Button { confirmApply = true } label: {
                    Label(L("Apply icon"), systemImage: "checkmark.circle")
                }
                .disabled(busy || (lightImage == nil && darkImage == nil) || iconInfo?.isEmpty != false)
            } footer: {
                Text(L("Set a light and/or dark icon. The images are rebuilt into the app's Assets.car (a separate dark variant is synthesized even if the app ships none). A backup is saved first; use Restore to revert."))
            }

            Section {
                Button { refresh() } label: {
                    Label(L("Refresh icon cache (respring)"), systemImage: "arrow.clockwise")
                }.disabled(busy)
                Button(role: .destructive) { confirmRestore = true } label: {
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
        .navigationBarBackButtonHidden(busy)
        .confirmationDialog(L("Apply this icon?"), isPresented: $confirmApply, titleVisibility: .visible) {
            Button(L("Apply icon")) { apply() }
        } message: {
            Text(L("Facet will save the original catalog before attempting the icon change."))
        }
        .confirmationDialog(L("Restore the original icon?"), isPresented: $confirmRestore, titleVisibility: .visible) {
            Button(L("Restore original icon"), role: .destructive) { restore() }
        }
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
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    throw DesignError.image
                }
                let normalized = try await Task.detached {
                    try ThemeImages.thumbnail(data, maximumDimension: 1_024)
                }.value
                guard let img = UIImage(data: normalized) else { throw DesignError.image }
                set(img)
            } catch {
                feedback = ToolOperationFeedback(kind: .error, title: L("Choose a readable image"),
                                                 detail: error.localizedDescription)
            }
        }
    }

    private func apply() {
        busy = true; feedback = nil
        let bid = bundleID
        let lightUI = lightImage, darkUI = darkImage
        let light = lightImage?.cgImage
        let dark = darkImage?.cgImage
        Task { @MainActor in
            let result = await runCarIconWrite {
                CarIconApply.apply(bundleID: bid, light: light, dark: dark)
            }
            feedback = result
            busy = false
            if result.kind == .success {
                CarIconApply.saveApplied(bid, light: lightUI, dark: darkUI)
            }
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
            let result = await runCarIconWrite {
                CarIconApply.restore(bundleID: bid)
            }
            feedback = result
            busy = false
            if result.kind == .success {
                lightImage = nil; darkImage = nil   // slots reflect the reverted state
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

    static func hasBackup(_ bundleID: String) -> Bool {
        IconLayout.validBundleID(bundleID) && FileManager.default.fileExists(atPath: backupURL(bundleID).path)
    }

    private struct BackupIdentity: Codable, Equatable {
        let catalog: String
        let build: String
    }

    private static func backupIdentity(_ catalog: String, bundleID: String) -> BackupIdentity? {
        let plist = URL(fileURLWithPath: catalog).deletingLastPathComponent().appendingPathComponent("Info.plist")
        guard let data = FileManager.default.contents(atPath: plist.path),
              let info = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
              info["CFBundleIdentifier"] as? String == bundleID,
              let build = info["CFBundleVersion"] as? String, !build.isEmpty else { return nil }
        return BackupIdentity(catalog: catalog, build: build)
    }

    private static func identityURL(_ bundleID: String) -> URL {
        backupURL(bundleID).appendingPathExtension("plist")
    }

    private static func savedIdentity(_ bundleID: String) -> BackupIdentity? {
        guard let data = try? ThemeImages.read(identityURL(bundleID), limit: 32_768) else { return nil }
        return try? PropertyListDecoder().decode(BackupIdentity.self, from: data)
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
        guard IconLayout.validBundleID(bundleID) else { return err(L("Invalid bundle identifier"), nil) }
        guard light != nil || dark != nil else { return err(L("No icon selected"), nil) }
        var iconName: NSString?, failure: NSString?
        guard let car = FacetCarIconLocate(bundleID, &iconName, &failure) else {
            return err(L("Could not locate the app's Assets.car"), failure)
        }
        guard let identity = backupIdentity(car, bundleID: bundleID) else {
            return err(L("Could not verify the installed app version"), nil)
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
                do {
                    try IconThemeFiles.save(identity, to: identityURL(bundleID))
                } catch {
                    // This first backup was made before any catalog write.
                    try? FileManager.default.removeItem(at: originalURL)
                    throw error
                }
            } else {
                guard savedIdentity(bundleID) == identity else {
                    return err(L("Backup belongs to a different or unknown app version"), nil)
                }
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
                                     title: persisted ? L("Catalog write verified") : L("Written but not verified on disk"),
                                     detail: detail)
    }

    static func restore(bundleID: String) -> ToolOperationFeedback {
        guard hasBackup(bundleID), let data = try? Data(contentsOf: backupURL(bundleID)), !data.isEmpty else {
            return ToolOperationFeedback(kind: .warning, title: L("No backup to restore"))
        }
        var iconName: NSString?, failure: NSString?
        guard let car = FacetCarIconLocate(bundleID, &iconName, &failure) else {
            return err(L("Could not locate the app's Assets.car"), failure)
        }
        guard let identity = backupIdentity(car, bundleID: bundleID), savedIdentity(bundleID) == identity else {
            return err(L("Backup belongs to a different or unknown app version"), nil)
        }
        if diskCheck(data, at: car).contains("✓") {
            clearApplied(bundleID)
            return ToolOperationFeedback(kind: .success, title: L("Original catalog already verified"))
        }
        krw_socket_arm_hold_begin()
        let (writeErr, writeInfo) = writeBack(data, to: car)
        krw_socket_arm_hold_end()
        if let e = writeErr { return err(L("Could not write the Assets.car back"), e as NSString) }
        guard writeInfo.contains("✓") else {
            return ToolOperationFeedback(kind: .warning, title: L("Restoration could not be verified"), detail: writeInfo)
        }
        FacetCarIconInvalidateIconCache(bundleID)
        clearApplied(bundleID)
        return ToolOperationFeedback(kind: .success, title: L("Original catalog verified"), detail: writeInfo)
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

    /// Compares the reopened catalog with all intended bytes. SpringBoard
    /// still has to render the icon before the visual result can be checked.
    private static func diskCheck(_ expected: Data, at path: String) -> String {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return "verify?: reopen errno \(errno)" }
        defer { close(fd) }
        _ = fcntl(fd, F_NOCACHE, 1)
        var st = stat()
        guard fstat(fd, &st) == 0 else { return "verify?: fstat errno \(errno)" }
        let sz = Int(st.st_size)
        if sz != expected.count { return "on-disk \(sz)B≠\(expected.count)B NOT-persisted" }
        var buffer = [UInt8](repeating: 0, count: min(65_536, expected.count))
        var offset = 0
        while offset < expected.count {
            let count = min(buffer.count, expected.count - offset)
            let received = read(fd, &buffer, count)
            if received < 0 && errno == EINTR { continue }
            guard received > 0,
                  buffer.prefix(received).elementsEqual(expected[offset..<offset + received]) else {
                return "catalog bytes could not be verified"
            }
            offset += received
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
