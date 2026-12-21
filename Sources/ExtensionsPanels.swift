import SwiftUI
import UniformTypeIdentifiers

struct ExtensionsView: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var importing = false

    var body: some View {
        @Bindable var manager = store.extensions
        NavigationStack {
            List {
                if !manager.installed.isEmpty {
                    Section("Installed") {
                        ForEach(manager.installed) { item in
                            ExtensionRow(item: item)
                        }
                    }
                }
                if let storeID = currentStoreID, !manager.installed.contains(where: { $0.id == storeID }) {
                    Section {
                        installButton(id: storeID, title: "Add This Extension", detail: "From the open Chrome Web Store page")
                    }
                }
                Section {
                    HStack {
                        TextField("Chrome Web Store link or ID", text: $input)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.go)
                            .onSubmit(install)
                        Button("Install", action: install)
                            .disabled(CRX.chromeID(from: input) == nil)
                    }
                    Button { store.newTab(url: URL(string: "https://chromewebstore.google.com/category/extensions")!); dismiss() } label: {
                        Label("Browse Chrome Web Store", systemImage: "safari")
                    }
                    Button { importing = true } label: { Label("Install from Files (.crx or .zip)", systemImage: "folder") }
                } header: {
                    Text("Add Chrome Extension")
                } footer: {
                    Text("Some Chrome extensions may not work in Pane.")
                }
                if SuggestedExtension.all.contains(where: { s in !manager.installed.contains { $0.id == s.id } }) {
                Section("Suggested") {
                    ForEach(SuggestedExtension.all) { suggestion in
                        if !manager.installed.contains(where: { $0.id == suggestion.id }) {
                            installButton(id: suggestion.id, title: suggestion.name, detail: suggestion.detail)
                        }
                    }
                }
                }
            }
            .navigationTitle("Extensions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.zip, UTType(filenameExtension: "crx") ?? .data, .data]) { result in
                if case .success(let url) = result { Task { await manager.installPackage(at: url) } }
            }
            .alert("Extensions", isPresented: Binding(get: { manager.message != nil }, set: { if !$0 { manager.message = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(manager.message ?? "") }
            .alert(manager.permissionRequest?.title ?? "", isPresented: Binding(
                get: { manager.permissionRequest != nil },
                set: { if !$0 { manager.resolvePermission(false) } }
            ), presenting: manager.permissionRequest) { _ in
                Button("Don't Allow", role: .cancel) { manager.resolvePermission(false) }
                Button("Allow") { manager.resolvePermission(true) }
            } message: { Text($0.message) }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
    }

    private var currentStoreID: String? {
        guard let url = store.activeTab?.url, url.host()?.contains("chromewebstore.google.com") == true || url.host()?.contains("chrome.google.com") == true else { return nil }
        return CRX.chromeID(from: url.path())
    }

    private func installButton(id: String, title: String, detail: String) -> some View {
        Button { Task { await store.extensions.install(chromeStoreInput: id) } } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary)
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if store.extensions.installing.contains(id) {
                    ProgressView()
                } else {
                    Image(systemName: "plus.circle.fill").font(.title3)
                }
            }
        }
        .disabled(store.extensions.installing.contains(id))
    }

    private func install() {
        let value = input
        input = ""
        Task { await store.extensions.install(chromeStoreInput: value) }
    }
}

struct ExtensionRow: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let item: InstalledExtension

    var body: some View {
        let manager = store.extensions
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Group {
                    if let icon = item.icon { Image(uiImage: icon).resizable() } else { Image(systemName: "puzzlepiece.extension").resizable().padding(6) }
                }
                .scaledToFit()
                .frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).font(.body.weight(.medium)).lineLimit(1)
                    Text(item.version).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("Enabled", isOn: Binding(get: { item.enabled }, set: { manager.setEnabled(item, $0) }))
                    .labelsHidden()
            }
            if !item.problems.isEmpty {
                Text(item.problems.joined(separator: "\n"))
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(4)
            }
        }
        .contextMenu {
            Button {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { manager.performAction(item) }
            } label: { Label("Open Popup", systemImage: "rectangle.on.rectangle") }
            if item.context?.optionsPageURL != nil {
                Button {
                    dismiss()
                    manager.openOptions(item)
                } label: { Label("Settings", systemImage: "gearshape") }
            }
            Button(role: .destructive) { manager.remove(item) } label: { Label("Remove", systemImage: "trash") }
        }
        .swipeActions {
            Button(role: .destructive) { manager.remove(item) } label: { Label("Remove", systemImage: "trash") }
        }
    }
}
