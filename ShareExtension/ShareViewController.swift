import SwiftUI
import UIKit
import UniformTypeIdentifiers

@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private let model = ShareModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        let host = UIHostingController(rootView: ShareView(
            model: model,
            cancel: { [weak self] in self?.extensionContext?.cancelRequest(withError: CocoaError(.userCancelled)) },
            send: { [weak self] in self?.send($0) },
            finish: { [weak self] in self?.finish() }
        ))
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        Task {
            await model.load(extensionContext?.inputItems.compactMap { $0 as? NSExtensionItem } ?? [])
            #if OPEN_IN_PANE
            send(.tab)
            #endif
        }
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: nil)
    }

    private func send(_ action: SharedLink.Action) {
        guard case .ready(let url, let title) = model.state else { return }
        guard PaneShared.add(SharedLink(url: url, title: title, action: action)) else {
            model.state = .failed("Couldn’t send this link to Pane.")
            return
        }
        guard action == .tab || action == .download else { return finish() }
        openPane { [weak self] opened in
            if opened { self?.finish() } else { self?.model.state = .saved }
        }
    }

    /// Share extensions have no supported way to open their app, so this asks the host application
    /// object directly. If iOS refuses, the link is still waiting in Pane's inbox.
    private func openPane(completion: @escaping (Bool) -> Void) {
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        var responder: UIResponder? = self
        while let current = responder, !(current is UIApplication) { responder = current.next }
        guard let app = responder, let method = app.method(for: selector), app.responds(to: selector) else { return completion(false) }
        typealias Open = @convention(c) (NSObject, Selector, NSURL, NSDictionary, (@convention(block) (Bool) -> Void)?) -> Void
        unsafeBitCast(method, to: Open.self)(app, selector, PaneShared.inboxURL as NSURL, [:]) { opened in
            Task { @MainActor in completion(opened) }
        }
    }
}

@Observable
final class ShareModel {
    enum State {
        case loading
        case ready(URL, title: String)
        case failed(String)
        case saved
    }

    var state = State.loading

    func load(_ items: [NSExtensionItem]) async {
        for item in items {
            let title = item.attributedTitle?.string ?? item.attributedContentText?.string ?? ""
            for provider in item.attachments ?? [] {
                if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
                   let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL, isWeb(url) {
                    state = .ready(url, title: URL(string: title) == url ? "" : title)
                    return
                }
                if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier),
                   let text = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String,
                   let url = link(in: text) {
                    state = .ready(url, title: "")
                    return
                }
            }
        }
        state = .failed("There’s no web link here to open in Pane.")
    }

    private func isWeb(_ url: URL) -> Bool { ["http", "https"].contains(url.scheme?.lowercased() ?? "") }

    private func link(in text: String) -> URL? {
        let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
        return detector?.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap(\.url).first(where: isWeb)
    }
}

struct ShareView: View {
    let model: ShareModel
    let cancel: () -> Void
    let send: (SharedLink.Action) -> Void
    let finish: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                switch model.state {
                case .loading:
                    ProgressView()
                case .ready(let url, let title):
                    #if OPEN_IN_PANE
                    ProgressView("Opening in Pane…")
                    #else
                    List {
                        Section {
                            VStack(alignment: .leading, spacing: 3) {
                                if !title.isEmpty { Text(title).font(.headline).lineLimit(2) }
                                Text(url.absoluteString).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                        Section {
                            Button { send(.tab) } label: { Label("Open in New Tab", systemImage: "plus.square.on.square") }
                            Button { send(.favorite) } label: { Label("Add to Favorites", systemImage: "star") }
                            Button { send(.bookmark) } label: { Label("Add Bookmark", systemImage: "bookmark") }
                            Button { send(.readingList) } label: { Label("Add to Reading List", systemImage: "eyeglasses") }
                            Button { send(.download) } label: { Label("Download", systemImage: "arrow.down.circle") }
                        }
                        .tint(.primary)
                    }
                    #endif
                case .failed(let message):
                    ContentUnavailableView("Can’t Share", systemImage: "link", description: Text(message))
                case .saved:
                    ContentUnavailableView("Sent to Pane", systemImage: "checkmark", description: Text("It’ll be there the next time you open Pane."))
                }
            }
            .navigationTitle("Pane")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if case .saved = model.state { Button("Done", action: finish) } else { Button("Cancel", action: cancel) }
                }
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
    }
}
