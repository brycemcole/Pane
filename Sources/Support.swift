import OSLog
import Photos
import UIKit
import UniformTypeIdentifiers

nonisolated enum Paths {
    static let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    static var baseSupport: URL { directory(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "Pane", directoryHint: .isDirectory)) }
    static var support: URL { support(for: ProfileStorage.activeID) }
    static func support(for id: UUID?) -> URL {
        guard let id else { return baseSupport }
        return directory(baseSupport.appending(path: "Profiles/\(id.uuidString)", directoryHint: .isDirectory))
    }
    private static let downloadSharingKey = PaneDefaults.Key.downloadSharingOwner
    private static var sharedUsers: URL { documents.appending(path: "Pane Users", directoryHint: .isDirectory) }

    private static func sharedDownloads(for id: UUID?) -> URL {
        guard let id else { return documents.appending(path: "Downloads", directoryHint: .isDirectory) }
        return documents.appending(path: "Pane Users/\(id.uuidString)/Downloads", directoryHint: .isDirectory)
    }
    private static func privateDownloads(for id: UUID?) -> URL { support(for: id).appending(path: "Downloads", directoryHint: .isDirectory) }
    private static var ephemeralPrivateDownloads: URL { support.appending(path: "PrivateDownloads", directoryHint: .isDirectory) }

    static var isSharingDownloads: Bool { !(UserDefaults.standard.string(forKey: downloadSharingKey) ?? "").isEmpty }
    static var sharesCurrentDownloads: Bool { sharesDownloads(for: ProfileStorage.activeID) }

    private static func sharesDownloads(for id: UUID?) -> Bool {
        UserDefaults.standard.string(forKey: downloadSharingKey) == (id ?? ProfileStorage.originalID).uuidString
    }

    static var downloads: URL { downloads(for: ProfileStorage.activeID) }

    static func downloads(for id: UUID?) -> URL {
        directory(sharesDownloads(for: id) ? sharedDownloads(for: id) : privateDownloads(for: id))
    }

    static var privateEphemeralDownloads: URL {
        let dir = directory(ephemeralPrivateDownloads)
        var attrs = [FileAttributeKey: Any]()
        attrs[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        try? FileManager.default.setAttributes(attrs, ofItemAtPath: dir.path)
        try? NSURL(fileURLWithPath: dir.path).setResourceValue(true, forKey: URLResourceKey.isExcludedFromBackupKey)
        return dir
    }

    @MainActor static func prepareDownloadSharing() throws {
        if UserDefaults.standard.string(forKey: downloadSharingKey) == nil {
            let legacy = PaneDefaults.store.object(forKey: PaneDefaults.Key.fileSharing) as? Bool ?? (ProfileStorage.activeID == nil)
            try setDownloadSharing(legacy)
        } else {
            try reconcileDownloadSharing()
        }
    }

    @MainActor static func setDownloadSharing(_ sharing: Bool) throws {
        let owner = ProfileStorage.activeID ?? ProfileStorage.originalID
        UserDefaults.standard.set(sharing ? owner.uuidString : "", forKey: downloadSharingKey)
        try reconcileDownloadSharing()
    }

    @MainActor private static func reconcileDownloadSharing() throws {
        let fm = FileManager.default
        let userRoots = fm.fileExists(atPath: sharedUsers.path) ? try fm.contentsOfDirectory(at: sharedUsers, includingPropertiesForKeys: nil) : []
        let userIDs = userRoots.compactMap { UUID(uuidString: $0.lastPathComponent) }
        let owner = UserDefaults.standard.string(forKey: downloadSharingKey).flatMap(UUID.init(uuidString:))
        let supportedIDs = ((try? fm.contentsOfDirectory(at: baseSupport.appending(path: "Profiles"), includingPropertiesForKeys: nil)) ?? [])
            .compactMap { UUID(uuidString: $0.lastPathComponent) }
        let profileIDs = Set(userIDs + supportedIDs + [owner, ProfileStorage.activeID].compactMap { $0 }).subtracting([ProfileStorage.originalID])
        var firstError: Error?
        for id in [nil] + profileIDs.map(Optional.some) {
            do {
                let shared = sharedDownloads(for: id)
                let local = privateDownloads(for: id)
                let unshared = support(for: id).appending(path: "UnsharedDownloads", directoryHint: .isDirectory)
                if !sharesDownloads(for: id), fm.fileExists(atPath: shared.path) {
                    try moveDownloadDirectory(shared, to: unshared)
                }
                try moveDownloadDirectory(unshared, to: local)
                if sharesDownloads(for: id) {
                    try moveDownloadDirectory(local, to: shared)
                }
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        for folder in userRoots + [sharedUsers] {
            if (try? fm.contentsOfDirectory(atPath: folder.path).isEmpty) == true { _ = rmdir(folder.path) }
        }
        if let firstError { throw firstError }
    }

    private static func moveDownloadDirectory(_ from: URL, to: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: from.path) else { return }
        if !fm.fileExists(atPath: to.path) {
            try fm.createDirectory(at: to.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: from, to: to)
            return
        }
        for url in try fm.contentsOfDirectory(at: from, includingPropertiesForKeys: [.isDirectoryKey]) {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            let candidate = to.appending(path: url.lastPathComponent)
            if isDir, (try? candidate.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                try moveDownloadDirectory(url, to: candidate)
            } else {
                try fm.moveItem(at: url, to: unique(in: to, name: url.lastPathComponent))
            }
        }
        if rmdir(from.path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    static func isLibraryDownload(_ destination: URL) -> Bool {
        let std = destination.standardizedFileURL
        let current = downloads.standardizedFileURL
        let parentName = std.deletingLastPathComponent().lastPathComponent
        if std == current { return true }
        return std.lastPathComponent == "Downloads"
            && parentName != "Downloads"
            && parentName != "LockedDownloads"
    }

    static var existingEphemeralPrivateDownloads: URL? {
        let dir = ephemeralPrivateDownloads
        return FileManager.default.fileExists(atPath: dir.path) ? dir : nil
    }

    static func transferDirectory(_ destination: URL, id: UUID, profileID: UUID?) throws -> URL {
        let root = support(for: profileID)
        let target = isLibraryDownload(destination) ? root.appending(path: "IncomingDownloads/\(id.uuidString)") : root.appending(path: destination.lastPathComponent)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        return target
    }

    private static func readyDownloads(for id: UUID?) -> URL { support(for: id).appending(path: "ReadyDownloads", directoryHint: .isDirectory) }

    static func stageFinishedDownload(_ file: URL, name: String, id: UUID, profileID: UUID?) throws -> URL {
        let fm = FileManager.default
        let ready = readyDownloads(for: profileID).appending(path: id.uuidString, directoryHint: .isDirectory)
        if file.deletingLastPathComponent().standardizedFileURL == ready.standardizedFileURL { return file }
        try fm.createDirectory(at: ready, withIntermediateDirectories: true)
        let target = unique(in: ready, name: name)
        try fm.moveItem(at: file, to: target)
        return target
    }

    @MainActor static func publishDownload(_ file: URL, profileID: UUID?) throws -> URL {
        let target = unique(in: downloads(for: profileID), name: file.lastPathComponent)
        let stagingDir = file.deletingLastPathComponent()
        try FileManager.default.moveItem(at: file, to: target)
        if stagingDir.deletingLastPathComponent().standardizedFileURL == readyDownloads(for: profileID).standardizedFileURL {
            try? FileManager.default.removeItem(at: stagingDir)
        } else {
            _ = rmdir(stagingDir.path)
        }
        return target
    }

    static func readyDownloadsForRecovery(profileID: UUID?) -> [URL] {
        let ready = readyDownloads(for: profileID)
        let fm = FileManager.default
        let transfers = (try? fm.contentsOfDirectory(at: ready, includingPropertiesForKeys: nil)) ?? []
        return transfers.compactMap { folder in
            (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))?.first
        }
    }
    static var lockedDownloads: URL { directory(support.appending(path: "LockedDownloads", directoryHint: .isDirectory)) }
    static var extensions: URL { directory(support.appending(path: "Extensions", directoryHint: .isDirectory)) }
    static var staging: URL { directory(support.appending(path: "Staging", directoryHint: .isDirectory)) }

    static func wipeAll(for id: UUID? = ProfileStorage.activeID) {
        let fm = FileManager.default
        let profileSupport = support(for: id)
        let shared = sharedDownloads(for: id)
        let profileStaging = profileSupport.appending(path: "Staging", directoryHint: .isDirectory)
        for dir in [profileSupport, shared, profileStaging] {
            for url in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
                if dir == baseSupport && url.lastPathComponent == "Profiles" { continue }
                try? fm.removeItem(at: url)
            }
        }
        let profileLocked = profileSupport.appending(path: "LockedDownloads", directoryHint: .isDirectory)
        let profileExt = profileSupport.appending(path: "Extensions", directoryHint: .isDirectory)
        for dir in [profileSupport, profileStaging, downloads(for: id), profileLocked, profileExt] {
            _ = directory(dir)
        }
    }

    private static func directory(_ url: URL) -> URL {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func unique(in dir: URL, name: String, avoiding others: [URL] = []) -> URL {
        let sanitizedScalars = name.unicodeScalars.map { scalar -> Character in
            if scalar == "/" || scalar == ":" || CharacterSet.controlCharacters.contains(scalar) {
                return "-"
            }
            return Character(scalar)
        }
        var cleaned = String(sanitizedScalars).trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        if cleaned.isEmpty || cleaned == "-" { cleaned = "download" }
        let base = cleaned as NSString
        var stem = base.deletingPathExtension
        let ext = String(base.pathExtension.prefix(16))
        if stem.isEmpty { stem = "download" }
        // Keep filenames well under APFS's 255-byte UTF-8 limit, leaving room for " 9999.<ext>".
        let maxStemBytes = max(16, 220 - ext.utf8.count)
        while stem.utf8.count > maxStemBytes && stem.count > 1 {
            stem.removeLast()
        }
        let initialName = ext.isEmpty ? stem : "\(stem).\(ext)"
        var candidate = dir.appending(path: initialName)
        var n = 2
        func taken(_ candidate: URL) -> Bool {
            FileManager.default.fileExists(atPath: candidate.path) || others.contains { FileManager.default.fileExists(atPath: $0.appending(path: candidate.lastPathComponent).path) }
        }
        while taken(candidate) {
            candidate = dir.appending(path: ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)")
            n += 1
        }
        return candidate
    }
}

extension UIApplication {
    var topViewController: UIViewController? {
        let scene = connectedScenes.compactMap { $0 as? UIWindowScene }.first { $0.activationState == .foregroundActive }
            ?? connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var vc = scene?.keyWindow?.rootViewController
        while let presented = vc?.presentedViewController, !presented.isBeingDismissed { vc = presented }
        return vc
    }
}

enum Share {
    static func present(_ items: [Any]) {
        guard let top = UIApplication.shared.topViewController else { return }
        let show: (UIViewController) -> Void = { host in
            let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
            vc.popoverPresentationController?.sourceView = host.view
            vc.popoverPresentationController?.sourceRect = CGRect(x: host.view.bounds.midX, y: host.view.bounds.maxY - 80, width: 1, height: 1)
            host.present(vc, animated: true)
        }
        if let dismissing = top.presentedViewController, dismissing.isBeingDismissed {
            if let coordinator = dismissing.transitionCoordinator {
                coordinator.animate(alongsideTransition: nil) { _ in
                    if let nextTop = UIApplication.shared.topViewController { show(nextTop) }
                }
            } else {
                DispatchQueue.main.async {
                    if let nextTop = UIApplication.shared.topViewController { show(nextTop) }
                }
            }
            return
        }
        show(top)
    }
}

nonisolated enum MediaKind {
    case image, video, other

    init(_ url: URL) {
        let type = UTType(filenameExtension: url.pathExtension.lowercased())
        if type?.conforms(to: .image) == true { self = .image }
        else if type?.conforms(to: .movie) == true || type?.conforms(to: .video) == true { self = .video }
        else { self = .other }
    }

    var savableToPhotos: Bool { self != .other }
}

enum PhotoSaver {
    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    static func save(_ fileURL: URL) async throws {
        let kind = MediaKind(fileURL)
        guard kind != .other else {
            throw Failure(errorDescription: "This file format can't be added to Photos.")
        }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw Failure(errorDescription: "Allow Pane to add to Photos in Settings.")
        }
        var source = fileURL
        if kind == .image, !["jpg", "jpeg", "png", "heic", "heif", "gif"].contains(fileURL.pathExtension.lowercased()) {
            let stagedURL = Paths.staging.appending(path: UUID().uuidString + ".jpg")
            source = try await Task.detached(priority: .userInitiated) {
                guard let image = UIImage(contentsOfFile: fileURL.path), let data = image.jpegData(compressionQuality: 0.95) else {
                    throw Failure(errorDescription: "This image format can't be added to Photos.")
                }
                try data.write(to: stagedURL)
                return stagedURL
            }.value
        }
        let url = source
        defer {
            if url != fileURL { try? FileManager.default.removeItem(at: url) }
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: kind == .video ? .video : .photo, fileURL: url, options: nil)
            }
        } catch let error as PHPhotosError where kind == .video && (error.code == .invalidResource || error.code == .invalid) {
            throw Failure(errorDescription: "Photos can't import this video format.")
        } catch {
            throw Failure(errorDescription: error.localizedDescription)
        }
    }
}

nonisolated enum CRX {
    struct InvalidPackage: LocalizedError {
        var errorDescription: String? { "That file isn't a valid Chrome extension package." }
    }

    static func zipData(from data: Data) throws -> Data {
        if data.starts(with: [0x50, 0x4B, 0x03, 0x04]) { return data }
        guard data.count > 16, data.starts(with: Array("Cr24".utf8)) else { throw InvalidPackage() }
        func u32(_ offset: Int) -> Int {
            data.subdata(in: offset..<offset + 4).withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        }
        let start: Int
        switch u32(4) {
        case 2: start = 16 + u32(8) + u32(12)
        case 3: start = 12 + u32(8)
        default: throw InvalidPackage()
        }
        guard start < data.count else { throw InvalidPackage() }
        return data.subdata(in: start..<data.count)
    }

    static func chromeID(from input: String) -> String? {
        let lower = input.lowercased()
        guard let range = lower.range(of: "(?<![a-p])[a-p]{32}(?![a-p])", options: .regularExpression) else { return nil }
        return String(lower[range])
    }

    static func downloadURL(for id: String) throws -> URL {
        guard let cleanID = chromeID(from: id),
              let url = URL(string: "https://clients2.google.com/service/update2/crx?response=redirect&prodversion=140.0.0.0&acceptformat=crx2,crx3&x=id%3D\(cleanID)%26uc") else {
            throw InvalidPackage()
        }
        return url
    }
}

enum Scripts {
    static let instagramScrollRestoration = #"""
    (() => {
      if (!/^(www\.|m\.)?instagram\.com$/.test(location.hostname)) return;

      const storageKey = 'pane.instagramScrollPositions';
      const positions = new Map();
      try {
        for (const [url, y] of JSON.parse(sessionStorage.getItem(storageKey) || '[]')) {
          if (typeof url === 'string' && Number.isFinite(y) && y >= 0) positions.set(url, y);
        }
      } catch {}

      const isPost = url => /^\/(?:[^/]+\/)?(?:p|reel|tv)\/[^/]+(?:\/|$)/.test(url.pathname);
      const remember = (url, y) => {
        positions.delete(url);
        positions.set(url, Math.max(0, y));
        if (positions.size > 32) positions.delete(positions.keys().next().value);
        try { sessionStorage.setItem(storageKey, JSON.stringify([...positions])); } catch {}
      };

      let postClick;
      let restoration = 0;
      const cancelRestore = () => { restoration++; };
      addEventListener('pointerdown', cancelRestore, {capture: true, passive: true});
      addEventListener('wheel', cancelRestore, {capture: true, passive: true});
      addEventListener('keydown', cancelRestore, {capture: true});
      addEventListener('pagehide', cancelRestore);

      addEventListener('click', event => {
        const link = event.target.closest?.('a[href]');
        if (!link || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey ||
            (link.target && link.target !== '_self')) return;
        const from = new URL(location.href);
        const to = new URL(link.href, from);
        if (to.origin !== from.origin || !isPost(to) || isPost(from)) return;
        postClick = {from: from.href, to: to.pathname, y: scrollY, time: performance.now()};
        remember(from.href, postClick.y);
      }, true);

      const pushState = history.pushState;
      history.pushState = function(...args) {
        const from = new URL(location.href);
        const y = scrollY;
        const result = pushState.apply(this, args);
        const to = new URL(location.href);
        if (from.href !== to.href) cancelRestore();
        if (!isPost(from) && isPost(to)) {
          // The router can reset scroll before calling pushState.
          const clicked = postClick?.from === from.href && postClick.to === to.pathname &&
            performance.now() - postClick.time < 1000;
          remember(from.href, clicked ? postClick.y : y);
          postClick = undefined;
        }
        return result;
      };

      const restore = () => {
        const url = location.href;
        const attempt = ++restoration;
        postClick = undefined;
        const y = positions.get(url);
        if (!(y > 0)) return;
        // Instagram may reset scroll or rebuild the feed after popstate.
        for (const delay of [0, 80, 200, 450, 900, 1800, 3000]) {
          setTimeout(() => {
            if (attempt !== restoration || location.href !== url || scrollY >= y - 2) return;
            const root = document.scrollingElement;
            if (root && root.scrollHeight - root.clientHeight >= y - 2) {
              scrollTo({top: y, behavior: 'instant'});
            }
          }, delay);
        }
      };
      addEventListener('popstate', restore);
      addEventListener('pageshow', event => {
        if (event.persisted || performance.getEntriesByType('navigation')[0]?.type === 'back_forward') restore();
      });
    })();
    """#

    static let touchTracker = """
    (() => {
      const style = document.createElement('style');
      style.textContent = '*{-webkit-touch-callout:none !important}img,video,video *{-webkit-user-select:none !important}';
      (document.head || document.documentElement).appendChild(style);
      const isTop = window === window.top;
      const abs = (u) => { try { return new URL(u, location.href).href } catch (e) { return null } };
      const box = (el) => (el && el.getBoundingClientRect ? el.getBoundingClientRect() : null);
      const size = (el) => { const r = box(el); return r ? r.width * r.height : 0 };
      const covers = (el, video) => { const v = size(video); return v > 0 && size(el) >= 0.5 * v };
      const collectVideos = (stack) => {
        const direct = document.getElementsByTagName('video');
        if (direct.length) return Array.from(direct);
        const found = [];
        const visited = new Set();
        const walkShadow = (root) => {
          if (!root || visited.has(root)) return;
          visited.add(root);
          root.querySelectorAll('video').forEach((v) => found.push(v));
          for (const el of root.elementsFromPoint ? root.elementsFromPoint(startX, startY) : []) {
            if (el.shadowRoot) walkShadow(el.shadowRoot);
          }
        };
        for (const el of stack) {
          if (el.shadowRoot) walkShadow(el.shadowRoot);
        }
        return found;
      };
      const videoByRect = (x, y, stack) => {
        const hits = collectVideos(stack).filter((v) => {
          const r = v.getBoundingClientRect();
          return r.width > 40 && r.height > 40 && x >= r.left && x <= r.right && y >= r.top && y <= r.bottom;
        });
        return hits.length ? hits[hits.length - 1] : null;
      };
      const mediaAt = (x, y) => {
        const stack = document.elementsFromPoint(x, y);
        const pointVideo = videoByRect(x, y, stack);
        for (const el of stack) {
          if (el.tagName === 'IMG' && pointVideo && covers(el, pointVideo)) return pointVideo;
          if (el.tagName === 'IMG' && pointVideo && size(el) < 0.1 * size(pointVideo)) continue;
          if (el.tagName === 'VIDEO' || el.tagName === 'IMG') return el;
          if (el.tagName === 'PICTURE') {
            const img = el.querySelector('img');
            if (img) return pointVideo && covers(el, pointVideo) ? pointVideo : img;
          }
          const bg = getComputedStyle(el).backgroundImage;
          const m = bg && bg !== 'none' && bg.match(/url\\(["']?([^"')]+)["']?\\)/);
          if (m) {
            if (pointVideo && covers(el, pointVideo)) return pointVideo;
            if (pointVideo && size(el) < 0.1 * size(pointVideo)) continue;
            return { tagName: 'IMG', currentSrc: m[1], src: m[1] };
          }
        }
        return pointVideo;
      };
      const videoInfo = (el) => {
        const sources = [el.currentSrc, el.getAttribute('src'), ...Array.from(el.querySelectorAll('source')).map((s) => s.getAttribute('src'))]
          .filter(Boolean).map(abs).filter(Boolean);
        const names = performance.getEntriesByType('resource').map((r) => r.name)
          .filter((n) => /\\.(mp4|m4v|mov|webm|m3u8)(\\?|$)/i.test(n));
        const hls = names.filter((n) => /\\.m3u8(\\?|$)/i.test(n));
        const files = names.filter((n) => !/\\.m3u8(\\?|$)/i.test(n));
        const candidates = [...hls.slice(-3), ...files.slice(-4)];
        return { sources: [...new Set(sources)], candidates: [...new Set(candidates)].slice(0, 4), poster: el.poster ? abs(el.poster) : null };
      };
      const declaredVideo = () => {
        const meta = document.querySelector('meta[property="og:video:secure_url"], meta[property="og:video:url"], meta[property="og:video"], meta[name="twitter:player:stream"]');
        const src = meta && abs(meta.content);
        return src ? { sources: [src], candidates: [], poster: null } : null;
      };
      const describe = (x, y) => {
        const el = mediaAt(x, y);
        let video = el && el.tagName === 'VIDEO' ? videoInfo(el) : null;
        const image = el && el.tagName === 'IMG' ? abs(el.currentSrc || el.src) : null;
        if (!video && !isTop && image) video = declaredVideo();
        const top = document.elementFromPoint(x, y);
        const a = top && top.closest('a[href]');
        const r = box(el && el.getBoundingClientRect ? el : a);
        const rect = r && r.width > 0 ? [r.left, r.top, r.width, r.height] : null;
        return { video, image, link: a ? a.href : null, rect, vw: window.innerWidth, tx: x, ty: y };
      };
      // Always post directly through the isolated WKContentWorld message handler;
      // never relay through window.postMessage (which crosses into the untrusted .page world).
      const post = (info) => { try { window.webkit.messageHandlers.paneTouch.postMessage(info) } catch (err) {} };
      let startX = 0, startY = 0, active = false, posted = false, holdTimer = null;
      const clearHold = () => {
        if (holdTimer !== null) {
          clearTimeout(holdTimer);
          holdTimer = null;
        }
      };
      // Defer DOM inspection until the touch is held long enough to be a long press,
      // so normal taps and scrolling avoid forced layout and IPC overhead.
      document.addEventListener('touchstart', (e) => {
        clearHold();
        const t = e.touches[0];
        if (!t || e.touches.length > 1) {
          active = false;
          if (posted) {
            posted = false;
            post(null);
          }
          return;
        }
        startX = t.clientX;
        startY = t.clientY;
        active = true;
        posted = false;
        const x = startX, y = startY;
        holdTimer = setTimeout(() => {
          holdTimer = null;
          if (!active) return;
          posted = true;
          post(describe(x, y));
        }, 120);
      }, { capture: true, passive: true });
      document.addEventListener('touchmove', (e) => {
        if (!active) return;
        const t = e.touches[0];
        if (!t || Math.hypot(t.clientX - startX, t.clientY - startY) > 10) {
          active = false;
          clearHold();
          if (posted) {
            posted = false;
            post({ cancelSnapshot: true });
          }
        }
      }, { capture: true, passive: true });
      const endTouch = () => {
        if (!active) return;
        active = false;
        clearHold();
        if (posted) {
          posted = false;
          post({ cancelSnapshot: true });
        }
      };
      document.addEventListener('touchend', endTouch, { capture: true, passive: true });
      document.addEventListener('touchcancel', endTouch, { capture: true, passive: true });
    })();
    """

    static let pageMedia = """
    const abs = (u) => { try { return new URL(u, location.href).href } catch (e) { return null } };
    const videos = [], images = [], seen = new Set();
    const addVideo = (src, extra) => {
      const url = abs(src);
      if (!url || seen.has(url)) return;
      seen.add(url);
      videos.push(Object.assign({ src: url }, extra || {}));
    };
    document.querySelectorAll('video').forEach((v) => {
      const meta = { poster: v.poster ? abs(v.poster) : null, width: v.videoWidth || 0, height: v.videoHeight || 0, duration: isFinite(v.duration) ? v.duration : 0 };
      [v.currentSrc, v.getAttribute('src'), ...Array.from(v.querySelectorAll('source')).map((s) => s.getAttribute('src'))].forEach((s) => s && addVideo(s, meta));
    });
    document.querySelectorAll('meta[property="og:video"], meta[property="og:video:url"], meta[property="og:video:secure_url"], meta[name="twitter:player:stream"]').forEach((m) => m.content && addVideo(m.content));
    const mediaRe = /\\.(mp4|m4v|mov|webm|m3u8)$/i;
    const isMedia = (u) => { try { const x = new URL(u, location.href); return mediaRe.test(x.pathname) && !/\\/(wiki|w)\\//.test(x.pathname) } catch (e) { return false } };
    document.querySelectorAll('a[href]').forEach((a) => isMedia(a.href) && addVideo(a.href));
    performance.getEntriesByType('resource').forEach((r) => isMedia(r.name) && addVideo(r.name));
    const imgSeen = new Set();
    Array.from(document.images).forEach((i) => {
      const src = abs(i.currentSrc || i.src);
      if (!src || imgSeen.has(src) || i.naturalWidth < 120 || i.naturalHeight < 120) return;
      imgSeen.add(src);
      images.push({ src, width: i.naturalWidth, height: i.naturalHeight });
    });
    return JSON.stringify({ videos, images: images.slice(0, 150) });
    """
}

nonisolated func debugLog(_ message: String) {
    #if DEBUG
    Logger(subsystem: "com.bryce.pane", category: "debug").notice("\(message, privacy: .public)")
    #endif
}

nonisolated func safeWrite(_ data: Data, to url: URL, options: Data.WritingOptions = [.atomic, .completeFileProtectionUnlessOpen]) {
    do {
        try data.write(to: url, options: options)
    } catch {
        Logger(subsystem: "com.bryce.pane", category: "storage").warning("Failed to write \(url.lastPathComponent): \(error.localizedDescription, privacy: .public)")
    }
}

extension String {
    var searchWords: [String] { lowercased().split(whereSeparator: \.isWhitespace).map(String.init) }
}

/// True when every word appears somewhere in the fields, in any order.
func matchesSearch(_ words: [String], in fields: String...) -> Bool {
    let lowered = fields.map { $0.lowercased() }
    return words.allSatisfy { word in lowered.contains { $0.contains(word) } }
}

extension URL {
    private static let trackingParamPrefixes = ["utm_", "mc_", "oly_", "vero_", "hsa_", "_hs"]
    private static let trackingParamNames: Set<String> = [
        "fbclid", "gclid", "gbraid", "wbraid", "dclid", "msclkid", "yclid", "twclid",
        "igshid", "igsh", "si", "ref_src", "ref_url", "s_cid", "s_kwcid", "icid",
        "mkt_tok", "trk", "spm", "scm", "feature", "pp", "ved", "ei"
    ]

    var strippedOfTrackingParameters: URL {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false),
              let items = components.queryItems, !items.isEmpty else { return self }
        let filtered = items.filter { item in
            let name = item.name.lowercased()
            if Self.trackingParamNames.contains(name) { return false }
            return !Self.trackingParamPrefixes.contains { name.hasPrefix($0) }
        }
        guard filtered.count != items.count else { return self }
        components.queryItems = filtered.isEmpty ? nil : filtered
        return components.url ?? self
    }
}
