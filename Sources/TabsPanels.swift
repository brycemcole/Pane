import SwiftUI

struct TabPreviewFrames: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]

    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct TabsView: View {
    @Environment(BrowserStore.self) private var store
    @Environment(ProfileManager.self) private var profiles
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Namespace private var modeSelection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedUser: BrowserProfile?
    @State private var showingAddUser = false
    @State private var showingPasscode = false
    @State private var userName = ""
    @State private var currentPasscode = ""
    @State private var passcode = ""
    @State private var confirmation = ""
    @State private var confirmCloseAll = false
    @State private var confirmCloseOthersTab: BrowserTab?
    @State private var deletingGroup: TabGroup?
    @State private var searchQuery = ""
    @State private var showingNewGroup = false
    @State private var newGroupName = ""
    @State private var movingTabToNewGroup: BrowserTab?
    @State private var renamingGroup: TabGroup?
    @State private var renameGroupText = ""
    @FocusState private var tabSearchFocused: Bool
    var overview: CGFloat = 1
    var isOpen = true
    var presenting = false
    var dismiss: () -> Void

    private func selectWithoutSlide(_ action: () -> Void) {
        tabSearchFocused = false
        searchQuery = ""
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, action)
        dismiss()
    }

    private var titleText: String {
        let count = store.visibleTabs.count
        let noun = count == 1 ? "Tab" : "Tabs"
        if store.privateMode { return "\(count) Private \(noun)" }
        if let group = store.activeGroup { return "\(group.name) · \(count)" }
        return "\(count) \(noun)"
    }

    private func filtered(_ tabs: [BrowserTab]) -> [BrowserTab] {
        let words = searchQuery.searchWords
        guard !words.isEmpty else { return tabs }
        return tabs.filter { matchesSearch(words, in: $0.displayTitle, $0.url?.absoluteString ?? "") }
    }

    private var otherGroupMatches: [(id: UUID?, name: String, tabs: [BrowserTab])] {
        guard !store.privateMode, !searchQuery.searchWords.isEmpty else { return [] }
        let groups = [(id: UUID?.none, name: "Tabs")] + store.tabGroups.map { (id: Optional($0.id), name: $0.name) }
        return groups.compactMap { group in
            guard group.id != store.activeGroupID else { return nil }
            let matches = filtered(store.tabs(inGroup: group.id))
            return matches.isEmpty ? nil : (group.id, group.name, matches)
        }
    }

    private func grid(columns: Int, tabs: [BrowserTab], inOtherGroup: Bool = false) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: columns), spacing: 14) {
            ForEach(tabs) { tab in
                TabCard(
                    tab: tab,
                    active: tab === store.activeTab,
                    canPin: !store.privateMode,
                    canCloseOthers: !inOtherGroup && store.unpinnedVisibleTabs.count > 1,
                    trackFrames: presenting && !inOtherGroup,
                    groups: store.tabGroups,
                    select: { selectWithoutSlide { store.select(tab) } },
                    close: { withAnimation(reduceMotion ? .default : .spring(duration: 0.3, bounce: 0.08)) { _ = store.close(tab) } },
                    onPin: { store.togglePin(tab) },
                    onDuplicate: { store.duplicate(tab) },
                    onCloseOthers: { confirmCloseOthersTab = tab },
                    onMoveToGroup: { store.move(tab, toGroup: $0) },
                    onNewGroup: {
                        movingTabToNewGroup = tab
                        newGroupName = ""
                        showingNewGroup = true
                    }
                )
                .modifier(TabCardReveal(overview: tab === store.activeTab ? overview : 1))
                .id(tab.id)
            }
        }
    }

    var body: some View {
        let unpinned = filtered(store.unpinnedVisibleTabs)
        let otherGroups = otherGroupMatches
        let searchable = store.privateMode ? store.visibleTabs.count : store.tabs.count { !$0.isPrivate }
        let pinned = filtered(store.pinnedVisibleTabs)
        let single = unpinned.count == 1 && pinned.isEmpty && searchQuery.isEmpty
        let columns = single ? 1 : (horizontalSizeClass == .regular ? 3 : 2)
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if searchable > 1 || !searchQuery.isEmpty {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .foregroundStyle(.secondary)
                            TextField("Search Tabs", text: $searchQuery)
                                .focused($tabSearchFocused)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            if !searchQuery.isEmpty {
                                Button { searchQuery = "" } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Clear search")
                            }
                            if tabSearchFocused {
                                Button("Cancel") {
                                    searchQuery = ""
                                    tabSearchFocused = false
                                }
                                .font(.subheadline.weight(.medium))
                            }
                        }
                        .padding(.horizontal, 14)
                        .frame(height: 38)
                        .glassEffect(.regular, in: .capsule)
                        .padding(.horizontal, 16)
                        .padding(.top, 2)
                    }

                    if !pinned.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(pinned) { tab in
                                    PinnedTabChip(
                                        tab: tab,
                                        active: tab === store.activeTab,
                                        cachedOnly: store.privateMode,
                                        select: { selectWithoutSlide { store.select(tab) } },
                                        unpin: { store.togglePin(tab) },
                                        duplicate: { store.duplicate(tab) },
                                        close: { withAnimation(reduceMotion ? .default : .spring(duration: 0.3, bounce: 0.08)) { _ = store.close(tab) } }
                                    )
                                    .id(tab.id)
                                }
                            }
                            .padding(.horizontal, 16)
                        }
                    }

                    if !unpinned.isEmpty {
                        grid(columns: columns, tabs: unpinned)
                        .frame(maxWidth: single ? (verticalSizeClass == .compact ? 320 : 270) : (horizontalSizeClass == .regular ? 1040 : .infinity))
                        .padding(.horizontal, 16)
                        .frame(maxWidth: .infinity)
                    } else if !searchQuery.isEmpty && pinned.isEmpty && otherGroups.isEmpty {
                        ContentUnavailableView.search(text: searchQuery)
                            .padding(.top, 48)
                    }

                    ForEach(otherGroups, id: \.id) { group in
                        Text(group.name)
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                            .padding(.horizontal, 16)
                            .padding(.top, 8)
                        grid(columns: horizontalSizeClass == .regular ? 3 : 2, tabs: group.tabs, inOtherGroup: true)
                            .frame(maxWidth: horizontalSizeClass == .regular ? 1040 : .infinity)
                            .padding(.horizontal, 16)
                            .frame(maxWidth: .infinity)
                    }
                }
                .padding(.vertical, 12)
            }
            .background(Color(.systemBackground))
            .onAppear {
                guard let id = store.activeTab?.id else { return }
                proxy.scrollTo(id, anchor: .center)
            }
            .onChange(of: store.activeGroupID) { _, _ in
                if store.visibleTabs.count > 4, let id = store.activeTab?.id { proxy.scrollTo(id, anchor: .center) }
            }
            .onChange(of: store.privateMode) {
                searchQuery = ""
                if store.visibleTabs.count > 4, let id = store.activeTab?.id { proxy.scrollTo(id, anchor: .center) }
            }
            .onChange(of: presenting) { _, isPresenting in
                if !isPresenting {
                    searchQuery = ""
                    tabSearchFocused = false
                }
            }
            .onChange(of: isOpen) { _, open in
                if !open {
                    tabSearchFocused = false
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) { topBar }
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomToolbar }
        .alert("New Tab Group", isPresented: $showingNewGroup) {
            TextField("Name", text: $newGroupName)
            Button("Cancel", role: .cancel) { movingTabToNewGroup = nil }
            Button("Create") {
                _ = store.createTabGroup(name: newGroupName, moving: movingTabToNewGroup)
                movingTabToNewGroup = nil
            }
        } message: {
            Text(movingTabToNewGroup != nil ? "Move this tab into a new group." : "Organize related tabs together.")
        }
        .alert("Rename Tab Group", isPresented: Binding(get: { renamingGroup != nil }, set: { if !$0 { renamingGroup = nil } })) {
            TextField("Name", text: $renameGroupText)
            Button("Cancel", role: .cancel) { renamingGroup = nil }
            Button("Save") {
                if let group = renamingGroup { store.renameTabGroup(group, to: renameGroupText) }
                renamingGroup = nil
            }
        }
        .confirmationDialog("Delete “\(deletingGroup?.name ?? "Group")” and close its tabs?", isPresented: Binding(get: { deletingGroup != nil }, set: { if !$0 { deletingGroup = nil } }), titleVisibility: .visible) {
            Button("Delete Tab Group", role: .destructive) {
                if let group = deletingGroup { store.deleteTabGroup(group) }
                deletingGroup = nil
            }
        }
        .confirmationDialog("Close all other unpinned tabs?", isPresented: Binding(get: { confirmCloseOthersTab != nil }, set: { if !$0 { confirmCloseOthersTab = nil } }), titleVisibility: .visible) {
            Button("Close Other Tabs", role: .destructive) {
                if let tab = confirmCloseOthersTab { store.closeOtherTabs(keeping: tab) }
                confirmCloseOthersTab = nil
            }
        }
        .alert("Unlock \(selectedUser?.name ?? "User")", isPresented: Binding(get: { selectedUser != nil }, set: { if !$0 { selectedUser = nil; passcode = "" } })) {
            SecureField("Passcode", text: $passcode).keyboardType(.numberPad)
            Button("Cancel", role: .cancel) { selectedUser = nil; passcode = "" }
            Button("Unlock") {
                let entered = passcode
                passcode = ""
                if let selectedUser {
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(80))
                        _ = await profiles.select(selectedUser, passcode: entered)
                    }
                }
                selectedUser = nil
            }
        }
        .alert("Add User", isPresented: $showingAddUser) {
            TextField("Name", text: $userName)
            Button("Cancel", role: .cancel) { userName = "" }
            Button("Add") {
                let entered = userName
                userName = ""
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(80))
                    _ = await profiles.create(name: entered, passcode: nil)
                }
            }
                .disabled(userName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: { Text("Set a passcode from the user menu after creating the user.") }
        .alert("User Passcode", isPresented: $showingPasscode) {
            if profiles.current.locked {
                SecureField("Current passcode", text: $currentPasscode).keyboardType(.numberPad)
            }
            SecureField("New passcode", text: $passcode).keyboardType(.numberPad)
            SecureField("Confirm passcode", text: $confirmation).keyboardType(.numberPad)
            Button("Cancel", role: .cancel) {
                currentPasscode = ""
                passcode = ""
                confirmation = ""
            }
            Button("Save") {
                let enteredCurrent = currentPasscode
                let enteredNew = passcode
                currentPasscode = ""
                passcode = ""
                confirmation = ""
                Task { _ = await profiles.setPasscode(enteredNew, currentPasscode: profiles.current.locked ? enteredCurrent : nil) }
            }
                .disabled((profiles.current.locked && currentPasscode.isEmpty) || passcode.count < 6 || passcode != confirmation || !passcode.allSatisfy(\.isNumber))
        } message: { Text("Use at least 6 digits. If you forget it, this user cannot be unlocked.") }
        .alert("Users", isPresented: Binding(get: { presenting && profiles.error != nil }, set: { if !$0 { profiles.error = nil } })) {
            Button("OK", role: .cancel) { profiles.error = nil }
        } message: { Text(profiles.error ?? "") }
    }

    private var topBar: some View {
        let unpinnedCount = store.unpinnedVisibleTabs.count
        let hasPinned = !store.pinnedVisibleTabs.isEmpty
        let closeDialogTitle = !hasPinned
            ? "Close all \(store.visibleTabs.count) tabs?"
            : (unpinnedCount > 0 ? "Close \(unpinnedCount) unpinned tab\(unpinnedCount == 1 ? "" : "s")?" : "Close all \(store.visibleTabs.count) pinned tabs?")
        let closeConfirmLabel = (!hasPinned || unpinnedCount == 0) ? "Close All Tabs" : "Close Unpinned Tabs"
        return GlassEffectContainer(spacing: 10) {
            HStack(spacing: 8) {
                Button(role: .destructive) {
                    confirmCloseAll = true
                } label: {
                    Text("Close All")
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                        .padding(.horizontal, 14)
                        .frame(height: 44)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.red)
                .glassEffect(.regular.interactive(), in: .capsule)
                .fixedSize(horizontal: true, vertical: false)
                .confirmationDialog(
                    closeDialogTitle,
                    isPresented: $confirmCloseAll,
                    titleVisibility: .visible
                ) {
                    Button(
                        closeConfirmLabel,
                        role: .destructive
                    ) {
                        tabSearchFocused = false
                        searchQuery = ""
                        store.closeAll()
                        if !hasPinned || unpinnedCount == 0 { dismiss() }
                    }
                }

                Text(titleText)
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(maxWidth: .infinity)

                HStack(spacing: 0) {
                    profileMenu

                    Button {
                        tabSearchFocused = false
                        dismiss()
                    } label: {
                        Text("Done")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .padding(.leading, 4)
                            .padding(.trailing, 14)
                            .frame(height: 44)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
                .fixedSize(horizontal: true, vertical: false)
                .glassEffect(.regular.interactive(), in: .capsule)
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 8)
        }
    }

    private func modeButton(_ title: String, isPrivate: Bool) -> some View {
        let selected = store.privateMode == isPrivate
        return Button {
            if !selected { store.setPrivateMode(isPrivate) }
        } label: {
            Text(verbatim: title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background {
                    if selected {
                        Capsule()
                            .fill(.primary.opacity(0.14))
                            .padding(.vertical, 4)
                            .matchedGeometryEffect(id: "mode", in: modeSelection)
                    }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var bottomToolbar: some View {
        GlassEffectContainer(spacing: 10) {
            HStack {
                Menu {
                    ForEach(store.recentlyClosed.reversed()) { closed in
                        Button {
                            selectWithoutSlide { store.reopenClosedTab(closed) }
                        } label: {
                            let address = closedTabAddress(closed.tab.url)
                            Text(closed.tab.title.isEmpty ? address : closed.tab.title)
                            if !closed.tab.title.isEmpty { Text(address) }
                        }
                    }
                } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .disabled(store.recentlyClosed.isEmpty)
                .opacity(store.recentlyClosed.isEmpty ? 0.4 : 1)
                .accessibilityLabel("Recently Closed Tabs")

                Spacer(minLength: 0)

                HStack(spacing: 0) {
                    if !store.privateMode {
                        Menu {
                            Section("Tab Groups") {
                                Button {
                                    store.selectTabGroup(nil)
                                } label: {
                                    Label(
                                        "Tabs (\(store.tabs(inGroup: nil).count))",
                                        systemImage: store.activeGroupID == nil ? "checkmark" : "square.on.square"
                                    )
                                }
                                ForEach(store.tabGroups) { group in
                                    Button {
                                        store.selectTabGroup(group.id)
                                    } label: {
                                        Label(
                                            "\(group.name) (\(store.tabs(inGroup: group.id).count))",
                                            systemImage: store.activeGroupID == group.id ? "checkmark" : group.symbol
                                        )
                                    }
                                }
                            }
                            Section {
                                Button {
                                    movingTabToNewGroup = nil
                                    newGroupName = ""
                                    showingNewGroup = true
                                } label: {
                                    Label("New Tab Group…", systemImage: "plus.square.on.square")
                                }
                                if let currentGroup = store.activeGroup {
                                    Button {
                                        renameGroupText = currentGroup.name
                                        renamingGroup = currentGroup
                                    } label: {
                                        Label("Rename \"\(currentGroup.name)\"", systemImage: "pencil")
                                    }
                                    Button(role: .destructive) {
                                        deletingGroup = currentGroup
                                    } label: {
                                        Label("Delete \"\(currentGroup.name)\"", systemImage: "trash")
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Text(store.activeGroup?.name ?? "Tabs")
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 10)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background {
                                Capsule()
                                    .fill(.primary.opacity(0.14))
                                    .padding(.vertical, 4)
                                    .matchedGeometryEffect(id: "mode", in: modeSelection)
                            }
                            .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Tab Groups, \(store.activeGroup?.name ?? "Tabs")")
                    } else {
                        modeButton(store.activeGroup?.name ?? "Tabs", isPrivate: false)
                    }
                    modeButton("Private", isPrivate: true)
                }
                .padding(.horizontal, 4)
                .frame(maxWidth: 260)
                .glassEffect(.regular, in: .capsule)
                .animation(reduceMotion ? nil : .spring(duration: 0.26, bounce: 0.06), value: store.privateMode)

                Spacer(minLength: 0)

                Button { selectWithoutSlide { store.newTab() } } label: {
                    Image(systemName: "plus")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(.circle)
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("New Tab")
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 6)
        }
    }

    private var profileMenu: some View {
        Menu {
            Section("Users") {
                ForEach(profiles.profiles) { profile in
                    Button {
                        if profile.id != profiles.current.id {
                            if profile.locked { passcode = ""; selectedUser = profile }
                            else {
                                Task { @MainActor in
                                    try? await Task.sleep(for: .milliseconds(80))
                                    _ = await profiles.select(profile)
                                }
                            }
                        }
                    } label: {
                        Label(profile.name, systemImage: profile.id == profiles.current.id ? "checkmark" : profile.symbol)
                    }
                }
                Button { userName = ""; showingAddUser = true } label: {
                    Label("Add User", systemImage: "person.badge.plus")
                }
            }
            Menu {
                ForEach(ProfileGlyphs.options, id: \.symbol) { option in
                    Button { profiles.setGlyph(option.symbol) } label: {
                        Label(option.name, systemImage: option.symbol)
                    }
                }
            } label: { Label("Choose User Icon", systemImage: "face.smiling") }
            Button {
                currentPasscode = ""; passcode = ""; confirmation = ""; showingPasscode = true
            } label: {
                Label(profiles.current.locked ? "Change Passcode" : "Set Passcode", systemImage: "lock")
            }
            if profiles.current.locked {
                Button { profiles.lock() } label: { Label("Lock Now", systemImage: "lock.fill") }
            }
        } label: {
            Image(systemName: profiles.current.symbol)
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Users, current user \(profiles.current.name)")
    }

    private func closedTabAddress(_ url: URL) -> String {
        let host = url.host ?? url.absoluteString
        let path = url.path == "/" ? "" : url.path
        return host + path
    }
}

private struct TabCardReveal: ViewModifier, Animatable {
    var overview: CGFloat

    var animatableData: CGFloat {
        get { overview }
        set { overview = newValue }
    }

    func body(content: Content) -> some View {
        // Keep the thumbnail behind the live page until their frames coincide.
        content.opacity(min(1, max(0, (overview - 0.86) / 0.08)))
    }
}

private struct TabClosePan: UIGestureRecognizerRepresentable {
    let handle: (UIPanGestureRecognizer) -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator {
        Coordinator()
    }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let pan = UIPanGestureRecognizer()
        pan.delegate = context.coordinator
        pan.maximumNumberOfTouches = 1
        return pan
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        handle(recognizer)
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            // Yield to the grid before a vertical drag can be claimed by the card.
            let delta = pan.translation(in: nil)
            return abs(delta.x) > abs(delta.y) * 1.15
        }
    }
}

struct TabSnapshot: View {
    let image: UIImage

    var body: some View {
        GeometryReader { proxy in
            Image(uiImage: image).resizable().scaledToFill()
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
        }
        .clipped()
    }
}

private struct PinnedTabChip: View {
    let tab: BrowserTab
    let active: Bool
    var cachedOnly = false
    let select: () -> Void
    let unpin: () -> Void
    let duplicate: () -> Void
    let close: () -> Void

    var body: some View {
        Button(action: select) {
            HStack(spacing: 8) {
                if let url = tab.url {
                    Favicon(url: url, size: 20, cachedOnly: cachedOnly)
                } else {
                    Image(systemName: "pin.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                }
                Text(tab.displayTitle)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .frame(maxWidth: 130, alignment: .leading)
                if tab.isMuted {
                    Image(systemName: "speaker.slash.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 12)
            .frame(height: 44)
            .glassEffect(.regular.interactive(), in: .capsule)
            .overlay {
                if active {
                    Capsule().strokeBorder(Color.accentColor, lineWidth: 2)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(tab.isMuted ? "\(tab.displayTitle), Pinned, Muted" : "\(tab.displayTitle), Pinned")
        .accessibilityValue(active ? "Current Tab" : "")
        .accessibilityAddTraits(active ? .isSelected : [])
        .contextMenu {
            Button(action: unpin) { Label("Unpin Tab", systemImage: "pin.slash") }
            Button(action: duplicate) { Label("Duplicate Tab", systemImage: "plus.square.on.square") }
            if let url = tab.url {
                ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
                Button { UIPasteboard.general.url = url } label: { Label("Copy Link", systemImage: "link") }
            }
            Button(role: .destructive, action: close) { Label("Close Tab", systemImage: "xmark") }
        }
    }
}

struct TabCard: View {
    static let previewAspect: CGFloat = 0.64
    @Environment(BrowserStore.self) private var store
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let tab: BrowserTab
    let active: Bool
    var canPin = true
    var canCloseOthers = false
    var trackFrames = true
    var groups: [TabGroup] = []
    let select: () -> Void
    let close: () -> Void
    var onPin: () -> Void = {}
    var onDuplicate: () -> Void = {}
    var onCloseOthers: () -> Void = {}
    var onMoveToGroup: (UUID?) -> Void = { _ in }
    var onNewGroup: () -> Void = {}
    @State private var dragX: CGFloat = 0
    @State private var closing = false

    private func swipeToClose(_ pan: UIPanGestureRecognizer) {
        guard !closing else { return }
        let x = pan.translation(in: nil).x
        switch pan.state {
        case .began, .changed:
            dragX = x
        case .ended:
            let projected = x + pan.velocity(in: nil).x * 0.2
            let dismissX = max(480, (pan.view?.window?.bounds.width ?? 480) + 120)
            if abs(projected) > 200 || abs(x) > 130 {
                closing = true
                withAnimation(reduceMotion ? .default : .smooth(duration: 0.2)) {
                    dragX = (x == 0 ? projected : x) < 0 ? -dismissX : dismissX
                } completion: {
                    close()
                }
            } else {
                resetSwipe()
            }
        case .cancelled, .failed:
            resetSwipe()
        default:
            break
        }
    }

    private func resetSwipe() {
        withAnimation(reduceMotion ? .default : .spring(duration: 0.32, bounce: 0.14)) { dragX = 0 }
    }

    var body: some View {
        let previewAspect = (verticalSizeClass == .compact && horizontalSizeClass == .compact) ? 1.45 : Self.previewAspect
        return ZStack(alignment: .topTrailing) {
            VStack(spacing: 0) {
                Rectangle()
                    .fill(.fill.tertiary)
                    .aspectRatio(previewAspect, contentMode: .fit)
                    .overlay {
                        if let image = tab.snapshot {
                            TabSnapshot(image: image)
                        } else if let preview = tab.startPageSnapshot {
                            TabSnapshot(image: preview)
                        } else if let url = tab.url {
                            Favicon(url: url, size: 44, cachedOnly: tab.isPrivate)
                        } else {
                            Image(systemName: "globe").font(.largeTitle).foregroundStyle(.tertiary)
                        }
                    }
                    .clipped()
                    .background {
                        if trackFrames {
                            GeometryReader { proxy in
                                Color.clear.preference(key: TabPreviewFrames.self, value: [tab.id: proxy.frame(in: .global)])
                            }
                        }
                    }
            }
            .overlay(alignment: .bottom) {
                HStack(spacing: 6) {
                    if let url = tab.url {
                        Favicon(url: url, size: 16, cachedOnly: tab.isPrivate)
                    }
                    if tab.isMuted {
                        Image(systemName: "speaker.slash.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Text(tab.displayTitle).font(.caption.weight(.medium)).lineLimit(1)
                }
                .padding(.horizontal, 10)
                .frame(minHeight: 30)
                .glassEffect(.regular, in: .capsule)
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
            .clipShape(.rect(cornerRadius: 22, style: .continuous))
            .background {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(.background.secondary)
                    .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
            }
            .overlay {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(active ? Color.accentColor : Color.primary.opacity(0.08), lineWidth: active ? 2.5 : 0.5)
            }
            .contentShape(.rect(cornerRadius: 22, style: .continuous))
            .onTapGesture(perform: select)
            .accessibilityElement(children: .ignore)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(tab.isMuted ? "\(tab.displayTitle), Muted" : tab.displayTitle)
            .accessibilityValue(active ? "Current Tab" : "")

            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.primary)
                    .frame(width: 28, height: 28)
                    .glassEffect(.regular.interactive(), in: .circle)
                    .frame(width: 44, height: 44)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .padding(2)
            .accessibilityLabel("Close Tab")
        }
        .offset(x: dragX)
        .opacity(1 - min(abs(dragX) / 300, 0.75))
        .allowsHitTesting(!closing)
        .task(id: tab.previewID) {
            store.loadPreviewIfNeeded(for: tab)
        }
        .gesture(TabClosePan(handle: swipeToClose))
        .contextMenu {
            if canPin {
                Button(action: onPin) { Label("Pin Tab", systemImage: "pin") }
            }
            Button(action: onDuplicate) { Label("Duplicate Tab", systemImage: "plus.square.on.square") }
            if canPin {
                Menu {
                    if tab.groupID != nil {
                        Button { onMoveToGroup(nil) } label: { Label("Tabs", systemImage: "square.on.square") }
                    }
                    ForEach(groups.filter { $0.id != tab.groupID }) { group in
                        Button { onMoveToGroup(group.id) } label: { Label(group.name, systemImage: group.symbol) }
                    }
                    Button(action: onNewGroup) { Label("New Tab Group…", systemImage: "plus") }
                } label: {
                    Label("Move to Tab Group", systemImage: "square.stack")
                }
            }
            if let url = tab.url {
                ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
                Button { UIPasteboard.general.url = url } label: { Label("Copy Link", systemImage: "link") }
            }
            if canCloseOthers {
                Button(role: .destructive, action: onCloseOthers) { Label("Close Other Tabs", systemImage: "xmark.square") }
            }
            Button(role: .destructive, action: close) { Label("Close Tab", systemImage: "xmark") }
        }
    }
}
