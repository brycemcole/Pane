import SwiftUI
import WebKit

struct PageElement: Decodable, Equatable {
    let tag: String
    let selector: String
    let matches: Int
    let canSelectParent: Bool
    let canSelectChild: Bool
}

@Observable
final class PageInspector {
    let host: String
    let token = UUID().uuidString
    var element: PageElement?
    var previewing = false
    var ready = false

    init(host: String) { self.host = host }
}

@Observable
final class ElementRules {
    private static let key = "blockedPageElements"
    private let defaults = PaneDefaults.store
    private var saved: [String: [String]]
    private var ephemeral: [String: [String]] = [:]

    init() {
        saved = defaults.dictionary(forKey: Self.key) as? [String: [String]] ?? [:]
    }

    func selectors(for host: String, isPrivate: Bool) -> [String] {
        isPrivate ? ephemeral[host, default: []] : saved[host, default: []]
    }

    func set(_ selectors: [String], for host: String, isPrivate: Bool) {
        let value = selectors.isEmpty ? nil : selectors
        if isPrivate {
            ephemeral[host] = value
        } else {
            saved[host] = value
            defaults.set(saved, forKey: Self.key)
        }
    }

    func clearPrivate() { ephemeral.removeAll() }

    func reset() {
        saved.removeAll()
        clearPrivate()
        defaults.removeObject(forKey: Self.key)
    }
}

extension BrowserStore {
    func configurePageInspector(_ controller: WKUserContentController) {
        guard !controller.userScripts.contains(where: { $0.source == PageInspectorScript.source }) else { return }
        controller.add(ElementInspectorRelay(store: self), contentWorld: PageInspectorScript.world, name: "paneInspector")
        controller.addUserScript(WKUserScript(source: PageInspectorScript.source, injectionTime: .atDocumentStart,
                                             forMainFrameOnly: true, in: PageInspectorScript.world))
    }

    func setElementRules(_ selectors: [String], for host: String, isPrivate: Bool) {
        elementRules.set(selectors, for: host, isPrivate: isPrivate)
        for tab in tabs where tab.loadedWebView != nil && tab.isPrivate == isPrivate && tab.inspectionHost == host {
            tab.applyElementRules(force: true)
        }
    }
}

private final class ElementInspectorRelay: NSObject, WKScriptMessageHandler {
    weak var store: BrowserStore?

    init(store: BrowserStore) { self.store = store }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let tab = store?.activeTab,
              tab.loadedWebView === message.webView, let inspector = tab.inspector,
              inspector.host == tab.inspectionHost,
              let body = message.body as? [String: Any], body["token"] as? String == inspector.token else { return }
        let element: PageElement?
        if let raw = body["element"], let data = try? JSONSerialization.data(withJSONObject: raw, options: [.fragmentsAllowed]) {
            element = try? JSONDecoder().decode(PageElement.self, from: data)
        } else {
            element = nil
        }
        inspector.element = element
        inspector.previewing = false
    }
}

extension BrowserTab {
    var inspectionHost: String? {
        guard let url = loadedWebView?.url ?? url, url.scheme == "http" || url.scheme == "https" else { return nil }
        return url.host(percentEncoded: false)?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).lowercased()
    }

    func startInspecting() {
        guard inspector == nil, let host = inspectionHost else { return }
        webView.endEditing(true)
        webView.findInteraction?.dismissFindNavigator()
        let session = PageInspector(host: host)
        inspector = session
        runInspector("start", arguments: ["token": session.token, "host": host]) { [weak self] result in
            guard let self, inspector === session else { return }
            if case .success(let value) = result, value as? Bool == true {
                session.ready = true
            } else {
                stopInspecting()
                store?.showToast("This page couldn’t be inspected")
            }
        }
    }

    func stopInspecting() {
        guard let inspector else { return }
        self.inspector = nil
        runInspector("stop", arguments: ["token": inspector.token])
    }

    func applyElementRules(force: Bool = false) {
        guard loadedWebView != nil, let host = inspectionHost, let store else { return }
        let selectors = store.elementRules.selectors(for: host, isPrivate: isPrivate)
        guard force || !selectors.isEmpty || hasAppliedElementRules else { return }
        hasAppliedElementRules = !selectors.isEmpty
        runInspector("apply", arguments: ["host": host, "selectors": selectors])
    }

    func selectInspectorElement(parent: Bool) {
        guard let inspector else { return }
        runInspector("step", arguments: ["token": inspector.token, "parent": parent])
    }

    func toggleElementPreview() {
        guard let inspector, let element = inspector.element else { return }
        let enabled = !inspector.previewing
        runInspector("preview", arguments: ["token": inspector.token, "selector": element.selector, "enabled": enabled]) { [weak self] result in
            guard self?.inspector === inspector, inspector.element == element else { return }
            if case .success(let value) = result, value as? Bool == true {
                inspector.previewing = enabled
            }
        }
    }

    func blockInspectedElement() {
        guard let inspector, let element = inspector.element, let store, inspectionHost == inspector.host else { return }
        runInspector("confirm", arguments: ["token": inspector.token, "selector": element.selector]) { [weak self, weak store] result in
            guard let self, let store, self.inspector === inspector, inspector.host == inspectionHost,
                  inspector.element == element, case .success(let value) = result, value as? Bool == true else { return }
            var selectors = store.elementRules.selectors(for: inspector.host, isPrivate: isPrivate)
            if !selectors.contains(element.selector) { selectors.append(element.selector) }
            store.setElementRules(selectors, for: inspector.host, isPrivate: isPrivate)
            runInspector("clear", arguments: ["token": inspector.token, "selector": element.selector])
            store.showToast("Element blocked")
        }
    }

    private func runInspector(_ command: String, arguments: [String: Any],
                              completion: (@MainActor (Result<Any, any Error>) -> Void)? = nil) {
        webView.callAsyncJavaScript("return globalThis.paneInspector?.\(command)(input) ?? false",
                                    arguments: ["input": arguments], in: nil, in: PageInspectorScript.world,
                                    completionHandler: completion)
    }
}

struct PageInspectorBar: View {
    let tab: BrowserTab
    let inspector: PageInspector

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "scope")
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(inspector.element?.tag ?? "Inspect Page")
                        .font(.subheadline.weight(.semibold))
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer(minLength: 0)
                Button("Close Inspector", systemImage: "xmark") { tab.stopInspecting() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .frame(minWidth: 44, minHeight: 44)
            }

            if let element = inspector.element {
                Text(element.selector)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityLabel("CSS selector")
                    .accessibilityValue(element.selector)

                ViewThatFits(in: .horizontal) {
                    HStack { selectionButtons(element); Spacer(minLength: 4); ruleButtons }
                    VStack(alignment: .leading) { selectionButtons(element); ruleButtons }
                }
                .controlSize(.regular)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
        .sensoryFeedback(.selection, trigger: inspector.element)
        .accessibilityElement(children: .contain)
    }

    private var subtitle: String {
        guard let element = inspector.element else {
            return inspector.ready ? "Tap an ad or element to select it." : "Opening inspector…"
        }
        let count = element.matches
        let matches = count == 1 ? "1 match" : "\(count) matches"
        return inspector.previewing ? "Previewing · \(matches)" : "\(matches) on this page"
    }

    private func selectionButtons(_ element: PageElement) -> some View {
        HStack(spacing: 4) {
            Button("Select Parent Element", systemImage: "arrow.up") { tab.selectInspectorElement(parent: true) }
                .disabled(!element.canSelectParent || inspector.previewing)
            Button("Select Child Element", systemImage: "arrow.down") { tab.selectInspectorElement(parent: false) }
                .disabled(!element.canSelectChild || inspector.previewing)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.bordered)
        .buttonBorderShape(.circle)
    }

    private var ruleButtons: some View {
        HStack(spacing: 6) {
            Button(inspector.previewing ? "Show" : "Preview") { tab.toggleElementPreview() }
                .buttonStyle(.bordered)
                .accessibilityLabel(inspector.previewing ? "Show Previewed Elements" : "Preview Block")
            Button("Block") { tab.blockInspectedElement() }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("Block Element")
        }
        .buttonBorderShape(.capsule)
    }
}

struct BlockedElementsView: View {
    @Environment(BrowserStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let host: String
    let isPrivate: Bool

    var body: some View {
        let selectors = store.elementRules.selectors(for: host, isPrivate: isPrivate)
        NavigationStack {
            Group {
                if selectors.isEmpty {
                    ContentUnavailableView("No Blocked Elements", systemImage: "scope",
                                           description: Text("Use Inspect Page to block an element on \(host)."))
                } else {
                    List {
                        Section {
                            ForEach(selectors, id: \.self) { selector in
                                Text(selector)
                                    .font(.body.monospaced())
                            }
                            .onDelete { offsets in
                                var remaining = selectors
                                remaining.remove(atOffsets: offsets)
                                store.setElementRules(remaining, for: host, isPrivate: isPrivate)
                            }
                        } header: {
                            Text(host)
                        } footer: {
                            Text(isPrivate ? "These rules are cleared when you leave Private Browsing." :
                                    "Remove a rule to show its elements again.")
                        }
                    }
                }
            }
            .navigationTitle("Blocked Elements")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !selectors.isEmpty {
                    ToolbarItem(placement: .topBarLeading) { EditButton() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { dismiss() }
                }
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
    }
}
