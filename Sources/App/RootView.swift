// SPDX-License-Identifier: GPL-3.0-only
//
//  RootView.swift
//  Facet tabs and first-run welcome.
//

import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("Facet.acceptedWelcome.v2") private var acceptedWelcome = false
    @State private var tab = 0

    var body: some View {
        TabView(selection: $tab) {
            NavigationStack { ToolsView() }
                .tabItem { Label(L("Home"), systemImage: "house") }
                .tag(0)
            NavigationStack {
                if #available(iOS 27.0, *) {
                    CarIconTool()
                } else {
                    List {
                        Label(L("Native app icon editing requires iOS 27 or later."), systemImage: "info.circle")
                    }
                    .navigationTitle(L("App Icons"))
                }
            }
            .tabItem { Label(L("App Icons"), systemImage: "app.dashed") }
            .tag(1)
            NavigationStack { SystemIconThemeTool(surface: .settings) }
                .tabItem { Label(L("Settings Icons"), systemImage: "gearshape") }
                .tag(2)
            NavigationStack { SystemIconThemeTool(surface: .controlCenter) }
                .tabItem { Label(L("Control Center"), systemImage: "switch.2") }
                .tag(3)
            NavigationStack {
                List {
                    NavigationLink { BackupsView() } label: {
                        Label(L("Backups"), systemImage: "clock.arrow.circlepath")
                    }
                    NavigationLink { AboutView() } label: {
                        Label(L("About"), systemImage: "info.circle")
                    }
                }
                .navigationTitle(L("More"))
            }
            .tabItem { Label(L("More"), systemImage: "ellipsis") }
            .tag(4)
        }
        .tint(.blue)
        .task { await model.bootstrap() }
        .sheet(isPresented: Binding(get: { !acceptedWelcome }, set: { _ in })) {
            WelcomeView { acceptedWelcome = true }
        }
        .fullScreenCover(isPresented: $model.isRespringing) {
            NeoSpringView()
        }
        .onAppear {
            if RespringBridge.consumePending() {
                model.respring()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .facetTriggerRespring)) { _ in
            _ = RespringBridge.consumePending()
            model.respring()
        }
    }
}

/// App icon rendered as a small rounded logo for headers.
struct BrandMark: View {
    var size: CGFloat = 44
    var body: some View {
        Image("AppMark")
            .resizable()
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
            .accessibilityHidden(true)
    }
}
