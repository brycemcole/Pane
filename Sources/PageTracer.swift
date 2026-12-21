import UIKit
import WebKit

final class PageTracer: NSObject, WKNavigationDelegate {
    let webView: WKWebView
    private weak var store: BrowserStore?
    private var continuation: CheckedContinuation<URL?, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var finishTask: Task<Void, Never>?
    private var finished = false

    init(configuration: WKWebViewConfiguration, store: BrowserStore?) {
        self.store = store
        webView = WKWebView(frame: CGRect(x: -2000, y: 0, width: 402, height: 874), configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.alpha = 0.01
        webView.isUserInteractionEnabled = false
    }

    func stop() {
        finish(nil)
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.removeFromSuperview()
    }

    func trace(_ url: URL) async -> URL? {
        UIApplication.shared.topViewController?.view.window?.addSubview(webView)
        webView.load(URLRequest(url: url))
        let result: URL? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if self.finished {
                    continuation.resume(returning: nil)
                    return
                }
                self.continuation = continuation
                self.timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(25))
                    guard !Task.isCancelled else { return }
                    self?.finish(nil)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.stop()
            }
        }
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.removeFromSuperview()
        return result
    }

    private func finish(_ url: URL?) {
        guard !finished else { return }
        finished = true
        timeoutTask?.cancel()
        timeoutTask = nil
        finishTask?.cancel()
        finishTask = nil
        continuation?.resume(returning: url)
        continuation = nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences, decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        guard let url = navigationAction.request.url,
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme) else {
            decisionHandler(.cancel, preferences)
            return
        }
        if let store {
            store.settings.apply(to: preferences)
            if store.isJavaScriptDisabled(for: url) {
                preferences.allowsContentJavaScript = false
            }
            if scheme == "http", store.settings.httpsOnly,
               navigationAction.targetFrame?.isMainFrame ?? true,
               var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                comps.scheme = "https"
                if let upgraded = comps.url {
                    decisionHandler(.cancel, preferences)
                    webView.load(URLRequest(url: upgraded))
                    return
                }
            }
        }
        decisionHandler(.allow, preferences)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishTask?.cancel()
        finishTask = Task { [weak self] in
            for delay in [1.2, 2.5, 4.0] {
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled, !self.finished else { return }
                if let best = await self.bestMedia() {
                    self.finish(best)
                    return
                }
            }
            if let self, !Task.isCancelled { self.finish(nil) }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let ns = error as NSError
        if (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) || (ns.domain == "WebKitErrorDomain" && ns.code == 102) { return }
        finish(nil)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let ns = error as NSError
        if (ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) || (ns.domain == "WebKitErrorDomain" && ns.code == 102) { return }
        finish(nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if let url = navigationResponse.response.url, let mime = navigationResponse.response.mimeType,
           mime.hasPrefix("image/") || mime.hasPrefix("video/"), navigationResponse.isForMainFrame {
            decisionHandler(.cancel)
            finish(url)
            return
        }
        decisionHandler(.allow)
    }

    private func bestMedia() async -> URL? {
        let json = (try? await webView.callAsyncJavaScript(Self.script, contentWorld: .defaultClient)) as? String
        guard let data = json?.data(using: .utf8),
              let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
              let first = list.first?["src"] as? String else { return nil }
        return URL(string: first)
    }

    private static let script = #"""
    const abs = (u) => { try { return new URL(u, location.href).href } catch (e) { return null } };
    const pickSrcset = (set) => {
      let best = null, bestW = 0;
      for (const part of set.split(',')) {
        const [u, d] = part.trim().split(/\s+/);
        const w = d && d.endsWith('w') ? parseInt(d) : (d && d.endsWith('x') ? parseFloat(d) * 1000 : 1);
        if (u && w >= bestW) { bestW = w; best = u; }
      }
      return best;
    };
    const out = [];
    const add = (src, score, kind) => {
      const u = abs(src);
      if (!u || !/^https?:/.test(u) || /\.svg(\?|$)/i.test(u)) return;
      out.push({ src: u, score, kind });
    };
    const ogW = parseInt((document.querySelector('meta[property="og:image:width"]') || {}).content) || 0;
    const ogH = parseInt((document.querySelector('meta[property="og:image:height"]') || {}).content) || 0;
    document.querySelectorAll('meta[property="og:image"],meta[property="og:image:url"],meta[property="og:image:secure_url"],meta[name="twitter:image"],meta[name="twitter:image:src"]')
      .forEach((m) => m.content && add(m.content, ogW && ogH ? ogW * ogH : 1000 * 1000, 'og'));
    for (const img of document.images) {
      const w = img.naturalWidth, h = img.naturalHeight;
      if (w < 200 || h < 200) continue;
      let src = img.currentSrc || img.src;
      if (img.srcset) src = pickSrcset(img.srcset) || src;
      const pic = img.closest('picture');
      if (pic) for (const s of pic.querySelectorAll('source[srcset]')) { const c = pickSrcset(s.srcset); if (c) { src = c; break; } }
      const chrome = img.closest('header, nav, aside, footer') ? 0.15 : 1;
      add(src, w * h * chrome * 1.1, 'img');
    }
    document.querySelectorAll('a[href]').forEach((a) => {
      if (/\.(jpe?g|png|webp|gif|avif|heic)(\?|$)/i.test(a.href)) add(a.href, 1600 * 1600, 'link');
    });
    document.querySelectorAll('video').forEach((v) => {
      const src = v.currentSrc || v.getAttribute('src') || (v.querySelector('source') || {}).src;
      if (src && !src.startsWith('blob:') && !/\.m3u8/i.test(src)) add(src, (v.videoWidth * v.videoHeight || 640 * 360) * 2, 'video');
    });
    out.sort((a, b) => b.score - a.score);
    return JSON.stringify(out.slice(0, 5));
    """#
}

extension BrowserStore {
    func traceAndSave(_ link: URL, to destination: SaveDestination, from tab: BrowserTab) {
        let tracer = PageTracer(configuration: tab.webView.configuration, store: self)
        activeTracers.append(tracer)
        showToast("Finding full-size image…")
        Task { [weak self] in
            let media = await tracer.trace(link)
            guard let self, self.activeTracers.contains(where: { $0 === tracer }) else {
                tracer.stop()
                return
            }
            guard let media else {
                self.showToast("Couldn't find an image on that page")
                self.activeTracers.removeAll { $0 === tracer }
                return
            }
            self.saveMedia(media, to: destination, in: tracer.webView)
            try? await Task.sleep(for: .seconds(30))
            tracer.stop()
            self.activeTracers.removeAll { $0 === tracer }
        }
    }
}
