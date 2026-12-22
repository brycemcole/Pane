import SwiftUI
import WebKit

struct PerSiteSettingsView: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let tab: BrowserTab
    let host: String

    @State private var confirmClearData = false

    private var normalizedHost: String { host.lowercased() }
    private var zoomLevel: CGFloat { store.pageZoom(for: tab.url) }
    private var globalNetShieldEnabled: Bool { store.settings.blockTrackers || store.settings.blockThirdPartyCookies }

    var body: some View {
        NavigationStack {
            Form {
                Section("Display") {
                    Toggle("Request Desktop Website", isOn: Binding(
                        get: { store.desktopHosts.contains(normalizedHost) },
                        set: { store.setDesktop($0, forHost: normalizedHost, reload: tab) }
                    ))

                    Toggle("Use Reader Automatically", isOn: Binding(
                        get: { store.readerModeHosts.contains(normalizedHost) },
                        set: { enabled in
                            store.setAutoReader(enabled, forHost: normalizedHost)
                            if enabled, !tab.isReaderMode {
                                tab.enterReaderMode()
                            } else if !enabled, tab.isReaderMode {
                                tab.exitReaderMode()
                            }
                        }
                    ))

                    ViewThatFits(in: .horizontal) {
                        HStack {
                            Text("Page Zoom")
                            Spacer()
                            zoomControls
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Page Zoom")
                            zoomControls
                        }
                    }
                }

                Section {
                    Toggle("Net Shield Protection", isOn: Binding(
                        get: { globalNetShieldEnabled && !store.isNetShieldDisabled(for: normalizedHost) },
                        set: { store.setNetShieldDisabled(!$0, forHost: normalizedHost, reload: tab) }
                    ))
                    .disabled(!globalNetShieldEnabled)

                    Toggle("Allow Pop-ups", isOn: Binding(
                        get: { !store.settings.blockPopups || store.popupsAllowedHosts.contains(normalizedHost) },
                        set: { store.setPopupsAllowed($0, forHost: normalizedHost) }
                    ))
                    .disabled(!store.settings.blockPopups)

                    Toggle("Enable JavaScript", isOn: Binding(
                        get: { store.settings.javaScriptEnabled && !store.javaScriptDisabledHosts.contains(normalizedHost) },
                        set: { store.setJavaScriptDisabled(!$0, forHost: normalizedHost, reload: tab) }
                    ))
                    .disabled(!store.settings.javaScriptEnabled)
                } header: {
                    Text("Privacy & Content")
                } footer: {
                    if !globalNetShieldEnabled {
                        Text("Net Shield is off globally. Turn on Block Trackers or Block Third-Party Cookies in Settings to enable it per site.")
                    }
                }

                Section("Website Data") {
                    Button(role: .destructive) {
                        confirmClearData = true
                    } label: {
                        Label("Clear Cookies & Data for \(host)", systemImage: "trash")
                    }

                    Button("Reset Website Settings", role: .destructive) {
                        store.resetSiteSettings(forHost: normalizedHost, tab: tab)
                        store.showToast("Reset settings for \(host)")
                    }
                }
            }
            .navigationTitle(host)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .overlay(alignment: .top) {
                if let toast = store.toast {
                    Text(toast)
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 11)
                        .glassEffect(.regular, in: .capsule)
                        .padding(.top, 8)
                        .allowsHitTesting(false)
                        .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? .default : .spring(duration: 0.28, bounce: 0.05), value: store.toast)
            .onChange(of: store.toast) { _, newValue in
                if let newValue { UIAccessibility.post(notification: .announcement, argument: newValue) }
            }
            .confirmationDialog("Clear cookies and data for \(host)?", isPresented: $confirmClearData, titleVisibility: .visible) {
                Button("Clear Cookies & Data", role: .destructive) {
                    let dataStore = tab.isPrivate ? tab.webView.configuration.websiteDataStore : ProfileStorage.websiteDataStore
                    Task {
                        await store.clearWebsiteData(forHost: normalizedHost, in: dataStore)
                        tab.webView.reload()
                    }
                }
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
    }

    private var zoomControls: some View {
        HStack(spacing: 8) {
            Button {
                store.stepZoom(for: tab, direction: -1)
            } label: {
                Image(systemName: "minus")
                    .frame(minWidth: 36, minHeight: 32)
            }
            .accessibilityLabel("Zoom Out")
            .disabled(zoomLevel <= 0.51)

            Button {
                store.stepZoom(for: tab, direction: 0)
            } label: {
                Text("\(Int((zoomLevel * 100).rounded()))%")
                    .font(.subheadline.monospacedDigit().weight(.medium))
                    .frame(minWidth: 46, minHeight: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Reset Page Zoom")
            .accessibilityValue("\(Int((zoomLevel * 100).rounded())) percent")

            Button {
                store.stepZoom(for: tab, direction: 1)
            } label: {
                Image(systemName: "plus")
                    .frame(minWidth: 36, minHeight: 32)
            }
            .accessibilityLabel("Zoom In")
            .disabled(zoomLevel >= 2.99)
        }
        .buttonStyle(.bordered)
    }
}
