import UIKit
import WebKit

extension BrowserStore {
    private static let pageSchemes: Set<String> = ["http", "https"]
    private static let mediaSchemes: Set<String> = ["http", "https", "data"]
    private static let blockedLinkSchemes: Set<String> = ["javascript", "about", "data", "blob", "vbscript", "file"]

    private static func linkEntry(_ raw: String?) -> (url: URL, raw: String)? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty,
              let url = URL(string: trimmed) ?? URL(string: trimmed, encodingInvalidCharacters: true),
              let scheme = url.scheme?.lowercased(),
              !blockedLinkSchemes.contains(scheme) else { return nil }
        return (url, trimmed)
    }

    private static func downloadableMediaURL(_ raw: String?) -> URL? {
        guard let raw, let url = URL(string: raw), mediaSchemes.contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }

    func menu(for target: [String: Any], link fallback: URL?, in tab: BrowserTab) -> UIMenu? {
        if let video = target["video"] as? [String: Any] { return videoMenu(video, in: tab) }
        let image = Self.downloadableMediaURL(target["image"] as? String)
        let resolvedLink = Self.linkEntry(target["link"] as? String) ?? fallback.flatMap { Self.linkEntry($0.absoluteString) }
        if image != nil || resolvedLink != nil {
            return targetMenu(image: image, link: resolvedLink?.url, linkRaw: resolvedLink?.raw, in: tab)
        }
        return nil
    }

    func videoMenu(_ info: [String: Any], in tab: BrowserTab) -> UIMenu {
        let sources = (info["sources"] as? [String] ?? []).compactMap(URL.init(string:))
        let candidates = (info["candidates"] as? [String] ?? []).compactMap(URL.init(string:))
        let direct = sources.first { ["http", "https"].contains($0.scheme?.lowercased() ?? "") && !StreamDownloader.isPlaylist($0) }
        var seen = Set<URL>()
        let streams = (sources + candidates).filter { StreamDownloader.isPlaylist($0) && seen.insert($0).inserted }
        let fallbacks = direct == nil ? candidates.filter { !StreamDownloader.isPlaylist($0) } : []
        let streaming = direct == nil && fallbacks.isEmpty && streams.isEmpty

        var items: [UIMenuElement] = []
        if let url = direct {
            items.append(downloadAction(for: url, in: tab))
            items.append(contentsOf: [
                UIAction(title: "Share Video", image: UIImage(systemName: "square.and.arrow.up")) { [weak self, weak tab] _ in
                    guard let self, let tab else { return }
                    self.shareMedia(url, from: tab)
                },
                UIAction(title: "Open in New Tab", image: UIImage(systemName: "plus.square.on.square")) { [weak self, weak tab] _ in
                    self?.newTab(url: url, opener: tab)
                },
            ])
        }
        for url in streams.prefix(2) {
            let name = url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent
            items.append(downloadAction(for: url, in: tab, title: streams.count == 1 ? "Download Stream" : name))
        }
        for url in fallbacks.prefix(3) {
            items.append(downloadAction(for: url, in: tab, title: url.lastPathComponent.removingPercentEncoding ?? url.lastPathComponent))
        }
        items.append(UIAction(title: "Page Media", image: UIImage(systemName: "photo.on.rectangle.angled")) { [weak self] _ in self?.requestedSheet = .media })
        if streaming {
            items.insert(UIAction(title: "No saveable stream found", attributes: .disabled) { _ in }, at: 0)
        }
        return UIMenu(children: items)
    }

    func targetMenu(image: URL?, link: URL?, linkRaw: String? = nil, in tab: BrowserTab) -> UIMenu {
        var sections: [UIMenuElement] = []
        let isWebLink = link.map { Self.pageSchemes.contains($0.scheme?.lowercased() ?? "") } ?? false
        if let link, !isWebLink {
            let rawText = linkRaw ?? link.absoluteString
            sections.append(UIMenu(options: .displayInline, children: [
                UIAction(title: "Copy Link", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                    UIPasteboard.general.string = rawText
                    self?.showToast("Copied Link")
                },
                UIAction(title: "Share Link", image: UIImage(systemName: "square.and.arrow.up")) { _ in Share.present([link]) },
                UIAction(title: "Open Link", subtitle: String(rawText.prefix(80)), image: UIImage(systemName: "arrow.up.forward.app")) { [weak self] _ in
                    UIApplication.shared.open(link) { ok in
                        if !ok {
                            Task { @MainActor in self?.showToast("Couldn’t open link") }
                        }
                    }
                },
            ]))
        }
        if let image {
            sections.append(UIMenu(options: .displayInline, children: [
                UIAction(title: "Download Image", image: UIImage(systemName: "arrow.down.to.line")) { [weak self, weak tab] _ in
                    guard let self, let tab else { return }
                    self.saveMedia(image, to: .downloads, from: tab)
                },
                UIAction(title: "Share Image", image: UIImage(systemName: "square.and.arrow.up")) { [weak self, weak tab] _ in
                    guard let self, let tab else { return }
                    self.shareMedia(image, from: tab)
                },
            ]))
        }
        if let link, isWebLink {
            let bookmarked = bookmarks.isBookmarked(link)
            let quick = UIMenu(options: .displayInline, preferredElementSize: .medium, children: [
                UIAction(title: "Share", image: UIImage(systemName: "square.and.arrow.up")) { _ in Share.present([link]) },
                UIAction(title: "Copy Link", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                    UIPasteboard.general.url = link
                    self?.showToast("Copied Link")
                },
                UIAction(title: bookmarked ? "Bookmarked" : "Bookmark", image: UIImage(systemName: bookmarked ? "bookmark.fill" : "bookmark")) { [weak self] _ in
                    self?.bookmarks.toggleBookmark(title: "", url: link)
                    self?.showToast(bookmarked ? "Removed Bookmark" : "Bookmarked")
                },
            ])
            sections.append(quick)
            sections.append(UIMenu(options: .displayInline, children: [
                UIAction(title: "Open in New Tab", image: UIImage(systemName: "plus.square.on.square")) { [weak self, weak tab] _ in
                    self?.newTab(url: link, opener: tab)
                },
                UIAction(title: "Open in Background", image: UIImage(systemName: "square.on.square.dashed")) { [weak self, weak tab] _ in
                    self?.newTab(url: link, activate: false, opener: tab)
                    self?.showToast("Opened in background")
                },
                UIAction(title: "Open in Private Tab", image: UIImage(systemName: "hand.raised")) { [weak self] _ in
                    self?.openInPrivateTab(link)
                },
            ]))
            let favorite = bookmarks.isFavorite(link)
            sections.append(UIMenu(options: .displayInline, children: [
                UIAction(title: "Add to Reading List", image: UIImage(systemName: "eyeglasses")) { [weak self] _ in
                    self?.readingList.add(url: link, title: link.host() ?? link.absoluteString)
                    self?.showToast("Added to Reading List")
                },
                UIAction(title: favorite ? "Remove from Favorites" : "Add to Favorites", image: UIImage(systemName: favorite ? "star.slash" : "star")) { [weak self] _ in
                    self?.bookmarks.toggleFavorite(title: "", url: link)
                    self?.showToast(favorite ? "Removed from Favorites" : "Added to Favorites")
                },
            ]))
            var more: [UIMenuElement] = [
                UIAction(title: "Copy Clean Link", image: UIImage(systemName: "link")) { [weak self] _ in
                    UIPasteboard.general.url = link.strippedOfTrackingParameters
                    self?.showToast("Copied Clean Link")
                },
                UIAction(title: "Download Linked File", image: UIImage(systemName: "arrow.down.circle")) { [weak self, weak tab] _ in
                    guard let self, let tab else { return }
                    self.saveMedia(link, to: .downloads, from: tab)
                },
            ]
            if let image {
                more.append(UIAction(title: "Open Image in New Tab", image: UIImage(systemName: "photo.on.rectangle")) { [weak self, weak tab] _ in
                    self?.newTab(url: image, opener: tab)
                })
                more.append(UIAction(title: "Download Full-Size Image", image: UIImage(systemName: "photo.badge.arrow.down")) { [weak self, weak tab] _ in
                    guard let self, let tab else { return }
                    self.traceAndSave(link, to: .downloads, from: tab)
                })
            }
            sections.append(UIMenu(title: "More", image: UIImage(systemName: "ellipsis"), children: more))
        }
        return UIMenu(children: sections)
    }

    func downloadAction(for url: URL, in tab: BrowserTab, title: String = "Download") -> UIAction {
        UIAction(title: title, image: UIImage(systemName: "arrow.down.to.line")) { [weak self, weak tab] _ in
            guard let self, let tab else { return }
            self.saveMedia(url, to: .downloads, from: tab)
        }
    }

    func presentVideoMenu(_ info: [String: Any], in tab: BrowserTab, at point: CGPoint) {
        present(videoMenu(info, in: tab), in: tab, at: point)
    }

    func presentTargetMenu(image: URL?, link: URL?, in tab: BrowserTab, at point: CGPoint) {
        present(targetMenu(image: image, link: link, in: tab), in: tab, at: point)
    }

    func present(_ menu: UIMenu, in tab: BrowserTab, at point: CGPoint) {
        let anchor = MenuAnchorButton(frame: CGRect(x: point.x - 22, y: point.y - 22, width: 44, height: 44))
        anchor.menu = menu
        anchor.showsMenuAsPrimaryAction = true
        anchor.onEnd = { [weak anchor] in anchor?.removeFromSuperview() }
        tab.webView.addSubview(anchor)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        anchor.performPrimaryAction()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak anchor] in
            if let anchor, !anchor.menuDidDisplay { anchor.removeFromSuperview() }
        }
    }
}

final class MenuAnchorButton: UIButton {
    var onDisplay: (() -> Void)?
    var onEnd: (() -> Void)?
    private(set) var menuDidDisplay = false

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
        menuDidDisplay = true
        onDisplay?()
        super.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: animator)
    }

    override func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        if let animator {
            animator.addCompletion { [weak self] in self?.onEnd?() }
        } else {
            onEnd?()
        }
    }
}
