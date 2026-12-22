import Foundation
import Observation
import SwiftUI
import WebKit

enum ReaderTheme: String, CaseIterable, Identifiable {
    case auto, white, sepia, gray, dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: "Auto"
        case .white: "White"
        case .sepia: "Sepia"
        case .gray: "Gray"
        case .dark: "Dark"
        }
    }

    var swatchColor: Color {
        switch self {
        case .auto: Color(.systemBackground)
        case .white: Color(red: 1.0, green: 1.0, blue: 1.0)
        case .sepia: Color(red: 0.97, green: 0.94, blue: 0.87)
        case .gray: Color(red: 0.35, green: 0.35, blue: 0.37)
        case .dark: Color(red: 0.09, green: 0.09, blue: 0.10)
        }
    }

    var swatchTextColor: Color {
        switch self {
        case .auto: .primary
        case .white, .sepia: Color(red: 0.12, green: 0.12, blue: 0.13)
        case .gray, .dark: Color(red: 0.92, green: 0.92, blue: 0.94)
        }
    }
}

enum ReaderFont: String, CaseIterable, Identifiable {
    case sans, serif, georgia, mono

    var id: String { rawValue }

    var label: String {
        switch self {
        case .sans: "San Francisco"
        case .serif: "New York"
        case .georgia: "Georgia"
        case .mono: "Monospace"
        }
    }

    var cssFamily: String {
        switch self {
        case .sans: "-apple-system, BlinkMacSystemFont, 'SF Pro Text', sans-serif"
        case .serif: "ui-serif, 'New York', Georgia, serif"
        case .georgia: "Georgia, 'Times New Roman', serif"
        case .mono: "ui-monospace, 'SF Mono', Menlo, monospace"
        }
    }
}

@Observable
final class ReaderPreferences {
    static let scales: [Double] = [0.85, 0.95, 1.0, 1.1, 1.2, 1.35, 1.5, 1.65]

    var theme: ReaderTheme { didSet { PaneDefaults.store.set(theme.rawValue, forKey: "readerTheme") } }
    var font: ReaderFont { didSet { PaneDefaults.store.set(font.rawValue, forKey: "readerFont") } }
    var scale: Double { didSet { PaneDefaults.store.set(scale, forKey: "readerScale") } }

    init() {
        let d = PaneDefaults.store
        theme = ReaderTheme(rawValue: d.string(forKey: "readerTheme") ?? "") ?? .auto
        font = ReaderFont(rawValue: d.string(forKey: "readerFont") ?? "") ?? .serif
        let saved = d.double(forKey: "readerScale")
        scale = saved > 0 ? saved : 1.0
    }

    func stepScale(_ direction: Int) {
        if direction == 0 {
            scale = 1.0
            return
        }
        if direction > 0 {
            scale = Self.scales.first { $0 > scale + 0.01 } ?? scale
        } else {
            scale = Self.scales.last { $0 < scale - 0.01 } ?? scale
        }
    }

    func reset() {
        theme = .auto
        font = .serif
        scale = 1.0
    }

    var stylePayload: [String: Any] {
        [
            "theme": theme.rawValue,
            "font": font.cssFamily,
            "scale": scale,
        ]
    }
}

enum ReaderScripts {
    static let enter = #"""
    (function(opts) {
      if (window.__paneReaderOverlay && window.__paneReaderOverlay.isConnected) {
        if (window.__paneUpdateReaderStyle) window.__paneUpdateReaderStyle(opts);
        return true;
      }

      const pickRoot = () => {
        const schemaBody = document.querySelector('[itemprop="articleBody"]');
        if (schemaBody && (schemaBody.innerText || '').trim().length > 260) return schemaBody;

        let bestArticle = null;
        let bestArticleLen = 260;
        for (const a of document.querySelectorAll('article')) {
          const len = (a.innerText || '').trim().length;
          if (len > bestArticleLen) {
            bestArticleLen = len;
            bestArticle = a;
          }
        }
        if (bestArticle) return bestArticle;

        const main = document.querySelector('main, [role="main"], #content, .post-content, .article-content, .entry-content');
        if (main && (main.innerText || '').trim().length > 260) return main;

        let best = document.body;
        let bestScore = 0;
        const candidates = document.querySelectorAll('article, main, section, div');
        for (const el of candidates) {
          if (el.closest('nav, header, footer, aside')) continue;
          const ps = el.querySelectorAll(':scope > p');
          if (ps.length < 2) continue;
          let textLen = 0;
          for (const p of ps) textLen += (p.textContent || '').trim().length;
          if (textLen > bestScore) {
            bestScore = textLen;
            best = el;
          }
        }
        return best;
      };

      const root = pickRoot();
      if (!root) return false;

      const clone = root.cloneNode(true);
      const dropSelectors = [
        'script', 'style', 'noscript', 'iframe', 'frame', 'frameset', 'object', 'embed',
        'svg', 'math', 'base', 'link', 'meta', 'template', 'nav', 'aside', 'footer',
        'header[role="banner"]', 'form', 'button', 'input', 'select', 'textarea',
        '[role="navigation"]', '[role="banner"]', '[role="complementary"]',
        '[aria-hidden="true"]', '[hidden]', '.share', '.social', '.related', '.newsletter',
        '.comments', '#comments', '.ad', '.ads', '.advertisement', '.promo'
      ];
      const origNodes = [root, ...root.querySelectorAll('*')];
      const cloneNodes = [clone, ...clone.querySelectorAll('*')];
      if (origNodes.length === cloneNodes.length) {
        for (let i = origNodes.length - 1; i >= 0; i--) {
          const orig = origNodes[i];
          const cloned = cloneNodes[i];
          if (!cloned.parentNode) continue;
          const cs = getComputedStyle(orig);
          if (cs.display === 'none' || cs.visibility === 'hidden') {
            cloned.remove();
            continue;
          }
        }
      }
      dropSelectors.forEach(sel => {
        try { clone.querySelectorAll(sel).forEach(el => el.remove()); } catch {}
      });

      const safeURL = (raw, allowDataImage) => {
        if (!raw) return null;
        try {
          const parsed = new URL(raw, location.href);
          if (parsed.protocol === 'http:' || parsed.protocol === 'https:') return parsed.href;
          if (allowDataImage && parsed.protocol === 'data:' && /^data:image\/(png|jpe?g|gif|webp|avif);base64,/i.test(parsed.href)) {
            return parsed.href;
          }
        } catch {}
        return null;
      };

      const stripUnsafeAttrs = (el) => {
        if (!el.attributes) return;
        for (const attr of Array.from(el.attributes)) {
          const name = attr.name.toLowerCase();
          if (name.startsWith('on') || name === 'style' || name === 'class' || name === 'srcdoc' || name === 'formaction' || name === 'ping') {
            el.removeAttribute(attr.name);
          }
        }
      };
      stripUnsafeAttrs(clone);
      clone.querySelectorAll('*').forEach(stripUnsafeAttrs);

      clone.querySelectorAll('img').forEach(img => {
        const lazySrc = img.getAttribute('data-src') || img.getAttribute('data-original');
        const resolved = safeURL(lazySrc || img.getAttribute('src'), true);
        if (resolved) {
          img.setAttribute('src', resolved);
        } else {
          img.removeAttribute('src');
        }
        img.removeAttribute('srcset');
        img.removeAttribute('width');
        img.removeAttribute('height');
      });

      clone.querySelectorAll('a[href]').forEach(a => {
        const resolved = safeURL(a.getAttribute('href'), false);
        if (resolved) {
          a.setAttribute('href', resolved);
        } else {
          a.removeAttribute('href');
        }
      });

      const cleanText = (clone.textContent || '').replace(/\s+/g, ' ').trim();
      if (cleanText.length < 180) return false;

      const meta = (sels) => {
        for (const s of sels) {
          const el = document.querySelector(s);
          const v = el && (el.content || el.textContent || '').trim();
          if (v) return v;
        }
        return '';
      };

      const title = meta(['meta[property="og:title"]', 'article h1', 'main h1', 'h1']) || document.title || location.hostname;
      const byline = meta(['meta[name="author"]', 'meta[property="article:author"]', '[rel="author"]', '.author', '.byline']);
      const site = meta(['meta[property="og:site_name"]']) || location.hostname.replace(/^www\./, '');

      const firstH1 = clone.querySelector('h1');
      if (firstH1 && firstH1.textContent.trim().toLowerCase() === title.trim().toLowerCase()) {
        firstH1.remove();
      }

      const words = cleanText.split(/\s+/).filter(Boolean).length;
      const mins = Math.max(1, Math.round(words / 220));
      const metaLine = [site, byline, `${mins} min read`].filter(Boolean).join(' · ');

      const overlay = document.createElement('div');
      overlay.style.cssText = 'position:fixed;inset:0;z-index:2147483647;overflow-y:auto;-webkit-overflow-scrolling:touch;margin:0;padding:0;';

      const shadow = overlay.attachShadow({ mode: 'closed' });
      const style = document.createElement('style');
      style.id = '__pane_reader_style';
      style.textContent = `
        :host {
          --bg: #ffffff;
          --fg: #1c1c1e;
          --muted: #6e6e73;
          --link: #0066cc;
          --border: rgba(128,128,128,0.22);
          --code-bg: rgba(128,128,128,0.12);
          --font: ui-serif, 'New York', Georgia, serif;
          --scale: 1;
        }
        @media (prefers-color-scheme: dark) {
          :host([data-theme="auto"]) {
            --bg: #141416;
            --fg: #ececef;
            --muted: #98989f;
            --link: #5ea3ff;
          }
        }
        :host([data-theme="white"]) { --bg: #ffffff; --fg: #1c1c1e; --muted: #6e6e73; --link: #0066cc; }
        :host([data-theme="sepia"]) { --bg: #f8f1e3; --fg: #3a2e22; --muted: #7a6855; --link: #8f4f12; }
        :host([data-theme="gray"]) { --bg: #4b4b4f; --fg: #ececef; --muted: #c2c2c8; --link: #9cc4ff; }
        :host([data-theme="dark"]) { --bg: #121214; --fg: #eaecef; --muted: #98989f; --link: #5ea3ff; }

        .page {
          min-height: 100%;
          box-sizing: border-box;
          background: var(--bg);
          color: var(--fg);
          font-family: var(--font);
          font-size: calc(18px * var(--scale));
          line-height: 1.65;
          padding: calc(env(safe-area-inset-top, 20px) + 28px) 22px calc(env(safe-area-inset-bottom, 20px) + 120px);
          transition: background-color 180ms ease, color 180ms ease;
        }
        article {
          max-width: 680px;
          margin: 0 auto;
          word-wrap: break-word;
          overflow-wrap: break-word;
        }
        .reader-header {
          margin-bottom: 24px;
          padding-bottom: 16px;
          border-bottom: 1px solid var(--border);
        }
        .reader-title {
          font-size: 1.65em;
          line-height: 1.22;
          font-weight: 700;
          letter-spacing: -0.02em;
          margin: 0 0 10px 0;
        }
        .reader-meta {
          font-family: -apple-system, BlinkMacSystemFont, sans-serif;
          font-size: 0.78em;
          color: var(--muted);
        }
        h1, h2, h3, h4, h5, h6 {
          line-height: 1.3;
          font-weight: 650;
          margin: 1.4em 0 0.55em;
        }
        p { margin: 0 0 1.05em; }
        a { color: var(--link); text-decoration: underline; text-underline-offset: 2px; }
        img, video, figure { max-width: 100%; height: auto; border-radius: 10px; margin: 16px 0; display: block; }
        figcaption { font-family: -apple-system, BlinkMacSystemFont, sans-serif; font-size: 0.8em; color: var(--muted); margin-top: 6px; }
        blockquote {
          margin: 1.2em 0;
          padding: 0.2em 0 0.2em 1em;
          border-left: 3px solid var(--border);
          color: var(--muted);
        }
        code {
          font-family: ui-monospace, 'SF Mono', Menlo, monospace;
          font-size: 0.86em;
          background: var(--code-bg);
          padding: 2px 5px;
          border-radius: 4px;
        }
        pre {
          background: var(--code-bg);
          padding: 14px;
          border-radius: 10px;
          overflow-x: auto;
          line-height: 1.45;
        }
        pre code { background: none; padding: 0; }
        ul, ol { padding-left: 1.4em; margin: 0 0 1.1em; }
        li { margin-bottom: 0.4em; }
        hr { border: none; border-top: 1px solid var(--border); margin: 1.8em 0; }
        table { width: 100%; border-collapse: collapse; margin: 1.2em 0; font-size: 0.9em; overflow-x: auto; display: block; }
        th, td { border-bottom: 1px solid var(--border); padding: 8px 10px; text-align: left; }
      `;

      const page = document.createElement('div');
      page.className = 'page';

      const article = document.createElement('article');
      const header = document.createElement('header');
      header.className = 'reader-header';

      const h1 = document.createElement('h1');
      h1.className = 'reader-title';
      h1.textContent = title;
      header.appendChild(h1);

      if (metaLine) {
        const metaEl = document.createElement('div');
        metaEl.className = 'reader-meta';
        metaEl.textContent = metaLine;
        header.appendChild(metaEl);
      }

      article.appendChild(header);
      article.appendChild(clone);
      page.appendChild(article);
      shadow.appendChild(style);
      shadow.appendChild(page);

      window.__panePrevOverflow = document.documentElement.style.overflow;
      document.documentElement.style.overflow = 'hidden';
      document.documentElement.appendChild(overlay);
      window.__paneReaderOverlay = overlay;

      window.__paneUpdateReaderStyle = (o) => {
        if (!o) return;
        overlay.setAttribute('data-theme', o.theme || 'auto');
        if (o.font) overlay.style.setProperty('--font', o.font);
        if (o.scale) overlay.style.setProperty('--scale', String(o.scale));
      };
      window.__paneUpdateReaderStyle(opts);
      return true;
    })(opts);
    """#

    static let update = #"""
    if (window.__paneUpdateReaderStyle) {
      window.__paneUpdateReaderStyle(opts);
      return true;
    }
    return false;
    """#

    static let exit = #"""
    const overlay = window.__paneReaderOverlay;
    if (overlay) {
      overlay.remove();
      document.documentElement.style.overflow = window.__panePrevOverflow || '';
      delete window.__panePrevOverflow;
      delete window.__paneUpdateReaderStyle;
      delete window.__paneReaderOverlay;
      return true;
    }
    return false;
    """#
}
