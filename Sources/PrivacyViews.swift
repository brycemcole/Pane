import LocalAuthentication
import SwiftUI
import UniformTypeIdentifiers

struct HistoryListContentView: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismissLibrary) private var dismissLibrary
    @State private var search = ""
    @State private var clearing = false
    let onOpen: (URL) -> Void

    private var groups: [(day: Date, entries: [HistoryEntry])] {
        let q = search.lowercased()
        let visible = store.history.visibleEntries
        let filtered = q.isEmpty ? visible : visible.filter {
            $0.title.lowercased().contains(q) || $0.url.absoluteString.lowercased().contains(q)
        }
        let calendar = Calendar.current
        var order: [Date] = []
        var buckets: [Date: [HistoryEntry]] = [:]
        for entry in filtered.prefix(1500) {
            let day = calendar.startOfDay(for: entry.date)
            if buckets[day] == nil { order.append(day) }
            buckets[day, default: []].append(entry)
        }
        return order.map { (day: $0, entries: buckets[$0] ?? []) }
    }

    var body: some View {
        List {
            ForEach(groups, id: \.day) { group in
                Section(sectionTitle(group.day)) {
                    ForEach(group.entries) { entry in
                        Button {
                            onOpen(entry.url)
                        } label: {
                            HStack(spacing: 12) {
                                Favicon(url: entry.url, size: 30, cachedOnly: store.privateMode)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.title.isEmpty ? (entry.url.host() ?? entry.url.absoluteString) : entry.title).lineLimit(1)
                                    Text(entry.url.host() ?? entry.url.absoluteString).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer(minLength: 8)
                                Text(entry.date.formatted(date: .omitted, time: .shortened)).font(.caption2).foregroundStyle(.tertiary)
                            }
                        }
                        .tint(.primary)
                        .swipeActions {
                            Button(role: .destructive) { store.history.remove(entry) } label: { Label("Delete", systemImage: "trash") }
                        }
                        .contextMenu {
                            Button {
                                store.newTab(url: entry.url)
                                dismissLibrary?()
                            } label: { Label("Open in New Tab", systemImage: "plus.square.on.square") }
                            Button {
                                store.readingList.add(url: entry.url, title: entry.title)
                                store.showToast("Added to Reading List")
                            } label: { Label("Add to Reading List", systemImage: "eyeglasses") }
                            Button { UIPasteboard.general.url = entry.url } label: { Label("Copy Link", systemImage: "doc.on.doc") }
                            Button(role: .destructive) { store.history.remove(entry) } label: { Label("Delete", systemImage: "trash") }
                        }
                    }
                }
            }
        }
        .overlay {
            if groups.isEmpty {
                if !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ContentUnavailableView.search(text: search)
                } else {
                    ContentUnavailableView("No History", systemImage: "clock", description: Text(store.settings.saveHistory ? "Pages you visit appear here." : "History is turned off in Privacy & Settings."))
                }
            }
        }
        .searchable(text: $search, prompt: "Search History")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Clear", role: .destructive) { clearing = true }
                    .disabled(store.history.visibleEntries.isEmpty)
            }
        }
        .sheet(isPresented: $clearing) { ClearDataSheet().environment(store) }
    }

    private func sectionTitle(_ day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return "Today" }
        if Calendar.current.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).month().day())
    }
}

struct ClearDataSheet: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var range: ClearRange = .day
    @State private var includeWebsiteData = true

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Timeframe", selection: $range) {
                        ForEach(ClearRange.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    Text("Timeframe")
                }
                Section {
                    Toggle("Cookies & Website Data", isOn: $includeWebsiteData)
                } footer: {
                    Text("Clearing website data signs you out of sites and removes cached files from the selected timeframe.")
                }
                Section {
                    Button("Clear History", role: .destructive) {
                        let since = range.since
                        let data = includeWebsiteData
                        dismiss()
                        Task { await store.clearHistory(since: since, includeWebsiteData: data) }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .navigationTitle("Clear History")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .presentationDetents([.medium, .large])
    }
}

struct SettingsView: View {
    @State private var netShieldSummary = NetShield.summary
    @State private var updatingNetShield = false
    @State private var netShieldError: String?
    @State private var appLockUnavailable = false
    @Environment(BrowserStore.self) private var store
    @Environment(ProfileManager.self) private var profiles
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var clearing = false
    @State private var resetting = false
    @State private var importingSafari = false
    @State private var importAlertMessage: String?
    let open: (BrowserSheet) -> Void

    var body: some View {
        @Bindable var settings = store.settings
        NavigationStack {
            Form {
                Section {
                    NavigationLink { ChatGPTAccountView() } label: { Label("ChatGPT", systemImage: "person.badge.key") }
                    NavigationLink { ProfilesView() } label: { Label("Users", systemImage: "person.2") }
                }
                Section {
                    Button {
                        Task { await profiles.cloud.sync(profiles) }
                    } label: {
                        Label("Sync Now", systemImage: "icloud")
                    }
                    .disabled(profiles.cloud.syncing)
                } header: {
                    Text("iCloud Sync")
                } footer: {
                    if profiles.cloud.syncing {
                        Text("Syncing with iCloud…")
                    } else if let message = profiles.cloud.message {
                        Text(message)
                    } else if let date = profiles.cloud.lastSync {
                        Text("Last synced \(date.formatted(date: .abbreviated, time: .shortened))")
                    } else {
                        Text("Downloads, users, bookmarks, and favorites sync to your private iCloud account.")
                    }
                }
                Section("Search") {
                    Picker("Search Engine", selection: $settings.searchEngine) {
                        ForEach(SearchEngine.allCases) { Text($0.name).tag($0) }
                    }
                    Toggle("Search Suggestions", isOn: $settings.searchSuggestions)
                }

                Section {
                    Picker(selection: $settings.tabBarStyle) {
                        ForEach(TabBarStyle.allCases) { Text($0.title).tag($0) }
                    } label: {
                        Label("Tab Bar Layout", systemImage: settings.tabBarStyle.systemImage)
                    }
                    Picker(selection: $settings.autoCloseTabs) {
                        ForEach(AutoCloseTabs.allCases) { Text($0.title).tag($0) }
                    } label: {
                        Label("Close Tabs", systemImage: "clock.badge.xmark")
                    }
                    Picker(selection: $settings.startupPage) {
                        ForEach(StartupPage.allCases) { Text($0.title).tag($0) }
                    } label: {
                        Label("On Launch, Open", systemImage: "power")
                    }
                } header: {
                    Text("Tabs")
                } footer: {
                    Text("Pinned tabs are never closed automatically. Compact keeps navigation in a single bar; Bottom Bar and Top Address Bar add dedicated buttons for Share, Library, and Tabs.")
                }

                Section {
                    Toggle(isOn: $settings.fileSharing) { Label("Show Downloads in Files", systemImage: "folder") }
                } footer: {
                    Text(settings.fileSharingError ?? "Turning this off hides downloads from every Pane user in Files. Turning it on shares downloads for the current user.")
                }

                Section {
                    Picker(selection: $settings.summaryModel) {
                        ForEach(SummaryModel.allCases) { Text($0.title).tag($0) }
                    } label: {
                        Label("Summarize Pages With", systemImage: "text.append")
                    }
                } footer: {
                    Text("On Device keeps page text on this iPhone and handles shorter pages. Private Cloud uses Apple’s Private Cloud Compute for a larger model and longer pages; the text is processed without being stored or shared with Apple.")
                }

                Section {
                    Picker(selection: $settings.videoExport) {
                        ForEach(VideoExport.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    } label: {
                        Label("Compress Downloads", systemImage: "rectangle.compress.vertical")
                    }
                } footer: {
                    Text("Smaller File saves space and limits video to 1080p. Original keeps files unchanged. You can still choose a size from the download menu.")
                }

                Section {
                    Toggle(isOn: $settings.swipeNavigation) { Label("Swipe to Go Back & Forward", systemImage: "hand.draw") }
                    Picker(selection: $settings.newTabLinksInSameTab) {
                        Text("New Tab").tag(false)
                        Text("Same Tab").tag(true)
                    } label: {
                        Label("Links That Open New Tabs", systemImage: "arrow.up.forward.square")
                    }
                } header: {
                    Text("Navigation")
                } footer: {
                    Text("When a site opens a link in a new tab, swiping back from the left edge on its first page closes it and returns you to the page that opened it.")
                }

                Section {
                    Toggle(isOn: Binding(get: { store.privateMode }, set: { store.setPrivateMode($0) })) {
                        Label("Private Browsing", systemImage: "hand.raised")
                    }
                    Toggle(isOn: $settings.blockTrackers) { Label("Net Shield: Trackers & Ads", systemImage: "eye.slash") }
                    if settings.blockTrackers {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Blocklist").font(.body)
                                Text(netShieldError ?? netShieldSummary)
                                    .font(.caption)
                                    .foregroundStyle(netShieldError == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                            }
                            Spacer()
                            if updatingNetShield { ProgressView() } else {
                                Button("Update") {
                                    updatingNetShield = true
                                    netShieldError = nil
                                    Task {
                                        let ok = await NetShieldUpdater.shared.update(force: true)
                                        if ok {
                                            await store.applyContentRules()
                                            netShieldSummary = NetShield.summary
                                        } else {
                                            netShieldError = "Couldn’t update blocklist. Check your connection."
                                        }
                                        updatingNetShield = false
                                    }
                                }
                            }
                        }
                    }
                    Toggle(isOn: $settings.blockThirdPartyCookies) { Label("Block Third‑Party Cookies", systemImage: "circle.slash") }
                    Toggle(isOn: $settings.blockPopups) { Label("Block Pop‑ups", systemImage: "macwindow.badge.plus") }
                    Toggle(isOn: $settings.saveHistory) { Label("Save History", systemImage: "clock") }
                } header: {
                    Text("Privacy")
                } footer: {
                    Text("Private tabs keep no history, cookies, or cache once closed. Net Shield blocks known tracker and ad domains as you browse and refreshes its list while the app is open. Tracker blocking also sends Global Privacy Control where supported.")
                }

                Section {
                    Toggle(isOn: $settings.httpsOnly) { Label("HTTPS‑Only Mode", systemImage: "lock") }
                    if BrowserSettings.supportsSecurityModes {
                        Toggle(isOn: $settings.enhancedSecurity) { Label("Enhanced Security", systemImage: "shield.lefthalf.filled") }
                            .disabled(settings.lockdown)
                        Toggle(isOn: $settings.lockdown) { Label("Lockdown Mode", systemImage: "lock.shield") }
                    }
                    Toggle(isOn: $settings.javaScriptEnabled) {
                        Label("Enable JavaScript", systemImage: "curlybraces")
                    }
                    Toggle(isOn: $settings.appLock) { Label("Require Face ID", systemImage: "faceid") }
                } header: {
                    Text("Security")
                } footer: {
                    Text(BrowserSettings.supportsSecurityModes
                        ? "HTTPS‑Only warns before loading insecure pages. Enhanced Security adds extra protection against web attacks while keeping most sites working. Lockdown Mode disables risky web features and may break some sites. Changes apply as pages load."
                        : "HTTPS‑Only warns before loading insecure pages. Changes apply as pages load.")
                }

                Section {
                    NavigationLink { WebsiteDataView() } label: { Label("Website Data", systemImage: "globe") }
                    Button { importingSafari = true } label: { Label("Import from Safari…", systemImage: "square.and.arrow.down") }
                        .tint(.primary)
                    Button {
                        if let file = SafariImportExport.exportBookmarksHTML(from: store.bookmarks) {
                            Share.present([file])
                        } else {
                            store.showToast("Couldn’t export bookmarks")
                        }
                    } label: { Label("Export Bookmarks…", systemImage: "square.and.arrow.up") }
                        .tint(.primary)
                    Button { clearing = true } label: { Label("Clear History & Website Data…", systemImage: "trash") }
                        .tint(.red)
                    Toggle(isOn: $settings.clearOnExit) { Label("Clear Everything When Closed", systemImage: "xmark.bin") }
                    Button(role: .destructive) { resetting = true } label: { Label("Clear Everything & Reset…", systemImage: "arrow.counterclockwise") }
                        .tint(.red)
                } header: {
                    Text("Data")
                } footer: {
                    Text("Import accepts a Safari Bookmarks.html file or Safari’s exported browsing data ZIP. When Clear Everything When Closed is enabled, history, cookies, and private tabs are wiped every time Pane goes to the background.")
                }

                Section {
                    Button { open(.extensions) } label: { Label("Extensions", systemImage: "puzzlepiece.extension") }
                    Button { open(.readingList) } label: { Label("Reading List", systemImage: "eyeglasses") }
                    Button { open(.history) } label: { Label("History", systemImage: "clock") }
                    Button { open(.downloads) } label: { Label("Downloads", systemImage: "arrow.down.circle") }
                }
                .tint(.primary)
            }
            .navigationTitle("Privacy & Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onChange(of: settings.blockTrackers) { Task { await store.applyContentRules() } }
            .onChange(of: settings.blockThirdPartyCookies) { Task { await store.applyContentRules() } }
            .onChange(of: settings.swipeNavigation) { store.applySwipeSetting() }
            .onChange(of: settings.fileSharing) { store.downloads.refresh() }
            .onChange(of: settings.appLock) { _, on in if on { Task { await verifyAppLock() } } }
            .onAppear { netShieldSummary = NetShield.summary }
            .alert("Passcode Required", isPresented: $appLockUnavailable) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Set a Face ID, Touch ID, or device passcode in iOS Settings before locking Pane.")
            }
            .sheet(isPresented: $clearing) { ClearDataSheet().environment(store) }
            .fileImporter(isPresented: $importingSafari, allowedContentTypes: [.html, .zip]) { result in
                switch result {
                case .success(let url):
                    Task {
                        do {
                            let summary = try await SafariImportExport.importFile(at: url, into: store)
                            importAlertMessage = summary.message
                        } catch {
                            importAlertMessage = "Couldn’t import: \(error.localizedDescription)"
                        }
                    }
                case .failure(let error):
                    if (error as NSError).code != NSUserCancelledError {
                        importAlertMessage = error.localizedDescription
                    }
                }
            }
            .alert("Import from Safari", isPresented: Binding(
                get: { importAlertMessage != nil },
                set: { if !$0 { importAlertMessage = nil } }
            )) {
                Button("OK", role: .cancel) { importAlertMessage = nil }
            } message: {
                Text(importAlertMessage ?? "")
            }
            .confirmationDialog("Clear everything and reset Pane?", isPresented: $resetting, titleVisibility: .visible) {
                Button("Clear Everything", role: .destructive) {
                    dismiss()
                    Task { await store.resetEverything() }
                }
            } message: {
                Text("This deletes all tabs, tab groups, history, reading list, blocked elements, cookies and website data, downloads, extensions, and settings. Bookmarks return to Apple, Wikipedia, and Hacker News. Synced downloads and bookmarks are also removed from iCloud. This can't be undone.")
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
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
    }

    private func verifyAppLock() async {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            store.settings.appLock = false
            appLockUnavailable = true
            return
        }
        let ok = (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Turn on Pane Lock")) == true
        if !ok {
            store.settings.appLock = false
        }
    }
}
