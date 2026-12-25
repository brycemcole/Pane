import CloudKit
import CryptoKit
import Foundation
import Observation
import OSLog
import SwiftUI

private nonisolated struct SyncPath: Codable, Hashable, Sendable {
    enum Area: String, Codable, Sendable {
        case profile, bookmarks, bookmarkFolders, downloadRecords, downloads, lockedDownloads
    }

    let profileID: UUID
    let area: Area
    var components: [String] = []

    var valid: Bool {
        switch area {
        case .downloads, .lockedDownloads:
            !components.isEmpty && components.allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\0")
            }
        default:
            components.isEmpty
        }
    }

    private var localID: UUID? { profileID == ProfileStorage.originalID ? nil : profileID }

    var url: URL {
        let support = Paths.support(for: localID)
        switch area {
        case .profile: return support
        case .bookmarks: return support.appending(path: "bookmarks.json")
        case .bookmarkFolders: return support.appending(path: "bookmark-folders.json")
        case .downloadRecords: return support.appending(path: "downloads.json")
        case .downloads, .lockedDownloads:
            let root = area == .downloads ? Paths.downloads(for: localID) : support.appending(path: "LockedDownloads")
            return components.reduce(root) { $0.appending(path: $1) }
        }
    }
}

private nonisolated enum SyncLocal: Sendable {
    case directory
    case file(URL, size: Int, modified: Date)
    case profile(Data)

    var fingerprint: String {
        switch self {
        case .directory: "directory"
        case let .file(_, size, date): "\(size):\(date.timeIntervalSinceReferenceDate)"
        case let .profile(data): SHA256.hash(data: data).description
        }
    }

    static func read(_ url: URL) throws -> Self? {
        do {
            let values = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            if values.isSymbolicLink == true { return nil }
            if values.isDirectory == true { return .directory }
            guard values.isRegularFile == true, let size = values.fileSize, let date = values.contentModificationDate else { return nil }
            return .file(url, size: size, modified: date)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    @concurrent static func scan(_ ids: [UUID]) async throws -> [SyncPath: Self] {
        try scanFiles(ids)
    }

    private static func scanFiles(_ ids: [UUID]) throws -> [SyncPath: Self] {
        let fm = FileManager.default
        var entries: [SyncPath: Self] = [:]
        for id in ids {
            try Task.checkCancellation()
            for area: SyncPath.Area in [.bookmarks, .bookmarkFolders, .downloadRecords] {
                let path = SyncPath(profileID: id, area: area)
                entries[path] = try read(path.url)
            }
            for area: SyncPath.Area in [.downloads, .lockedDownloads] {
                var path = SyncPath(profileID: id, area: area)
                let root = path.url
                guard try read(root) != nil else { continue }
                var failure: Error?
                guard let iterator = fm.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles], errorHandler: { _, error in
                    failure = error
                    return false
                }) else { throw CocoaError(.fileReadUnknown) }
                for case let file as URL in iterator {
                    path.components = Array(file.pathComponents.dropFirst(root.pathComponents.count))
                    guard path.valid else { iterator.skipDescendants(); continue }
                    entries[path] = try read(file)
                }
                if let failure { throw failure }
            }
        }
        return entries
    }
}

private nonisolated struct SyncVersion: Codable, Equatable, Sendable {
    let id: UUID
    let directory: Bool
    let compressed: Bool
}

private nonisolated struct SyncManifest: Codable, Sendable {
    var version = 1
    var entries: [SyncPath: SyncVersion] = [:]
}

private nonisolated struct SyncJournal: Codable, Sendable {
    struct Entry: Codable, Sendable {
        let local: String?
        let remote: SyncVersion
    }
    let account: String
    var entries: [SyncPath: Entry] = [:]
}

private nonisolated enum SyncFiles {
    static let protection: Data.WritingOptions = [.atomic, .completeFileProtectionUnlessOpen]
    static let compressionLimit = 16 * 1024 * 1024

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(value)
    }

    @concurrent static func stage(_ local: SyncLocal, at target: URL) async throws -> Bool {
        let data: Data
        switch local {
        case .directory: return false
        case let .profile(profile): data = profile
        case let .file(file, size, _):
            if size > compressionLimit {
                do {
                    try FileManager.default.linkItem(at: file, to: target)
                } catch {
                    try FileManager.default.copyItem(at: file, to: target)
                }
                return false
            }
            data = try Data(contentsOf: file)
        }
        if let compressed = try? (data as NSData).compressed(using: .lzfse), compressed.count < data.count {
            try compressed.write(to: target, options: protection)
            return true
        }
        try data.write(to: target, options: protection)
        return false
    }

    @concurrent static func resetWorkspace(at workspace: URL) async throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: workspace.path) { try fm.removeItem(at: workspace) }
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
    }

    @concurrent static func remove(_ url: URL) async {
        try? FileManager.default.removeItem(at: url)
    }

    @concurrent static func restore(_ asset: URL, compressed: Bool, at target: URL) async throws {
        if compressed {
            let data = try NSData(contentsOf: asset, options: [])
            try data.decompressed(using: .lzfse).write(to: target, options: protection)
        } else {
            try FileManager.default.copyItem(at: asset, to: target)
            try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUnlessOpen], ofItemAtPath: target.path)
        }
    }
}

nonisolated enum PaneCloudMerge {
    static func mergeJSON(area: String, localData: Data, remoteData: Data, preferRemote: Bool) -> Data? {
        switch area {
        case "bookmarks", "bookmarkFolders":
            guard let localItems = extractVersionedItems(from: localData),
                  let remoteItems = extractVersionedItems(from: remoteData) else { return nil }
            let primary = preferRemote ? remoteItems : localItems
            let secondary = preferRemote ? localItems : remoteItems
            var merged = primary
            var seenIDs = Set(primary.compactMap { $0["id"] as? String })
            for item in secondary {
                if let id = item["id"] as? String {
                    if seenIDs.insert(id).inserted {
                        merged.append(item)
                    }
                } else {
                    merged.append(item)
                }
            }
            let payload: [String: Any] = ["version": 1, "items": merged]
            return try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])

        case "downloadRecords":
            guard let localDict = (try? JSONSerialization.jsonObject(with: localData)) as? [String: Any],
                  let remoteDict = (try? JSONSerialization.jsonObject(with: remoteData)) as? [String: Any] else { return nil }
            var merged = preferRemote ? localDict : remoteDict
            let winning = preferRemote ? remoteDict : localDict
            for (key, value) in winning {
                merged[key] = value
            }
            return try? JSONSerialization.data(withJSONObject: merged, options: [.sortedKeys])

        default:
            return nil
        }
    }

    private static func extractVersionedItems(from data: Data) -> [[String: Any]]? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }
        if let dict = obj as? [String: Any], let items = dict["items"] as? [[String: Any]] {
            return items
        }
        if let items = obj as? [[String: Any]] {
            return items
        }
        return nil
    }
}

@Observable
final class PaneCloudSync {
    private(set) var syncing = false
    private(set) var lastSync: Date?
    private(set) var message: String?
    @ObservationIgnored private let logger = Logger(subsystem: "com.bryce.pane", category: "icloud")
    @ObservationIgnored private let zoneID = CKRecordZone.ID(zoneName: "PaneLibrary")
    @ObservationIgnored private let journalURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appending(path: "PaneCloudSync.json")
    @ObservationIgnored private var cachedAccount: String?
    @ObservationIgnored private var consecutiveFailures = 0
    @ObservationIgnored private var pausePollingUntilReactivated = false

    func whileActive(_ profiles: ProfileManager) async {
        pausePollingUntilReactivated = false
        try? await Task.sleep(for: .seconds(5))
        while !Task.isCancelled {
            await sync(profiles)
            if pausePollingUntilReactivated { return }
            try? await Task.sleep(for: .seconds(nextPollDelay()))
        }
    }

    private func nextPollDelay() -> Double {
        if consecutiveFailures > 0 {
            return min(1200, 60 * pow(3, Double(min(consecutiveFailures - 1, 3))))
        }
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled || info.thermalState == .serious || info.thermalState == .critical {
            return 600
        }
        return 300
    }

    func sync(_ profiles: ProfileManager) async {
        guard !syncing, !profiles.isSwitching, !profiles.browser.isResettingLibrary else { return }
        syncing = true
        message = nil
        defer { syncing = false }
        do {
            if try await reconcile(profiles) {
                lastSync = .now
                consecutiveFailures = 0
                pausePollingUntilReactivated = false
                logger.notice("iCloud sync completed")
            }
        } catch is CancellationError {
        } catch let error as CKError {
            consecutiveFailures += 1
            switch error.code {
            case .quotaExceeded:
                message = "iCloud storage is full."
                pausePollingUntilReactivated = true
            case .notAuthenticated:
                cachedAccount = nil
                message = "Sign in to iCloud to sync Pane."
                pausePollingUntilReactivated = true
            case .networkUnavailable, .networkFailure:
                message = "Waiting for an internet connection."
            default:
                message = "iCloud sync couldn’t finish. Pane will retry."
            }
            logger.error("CloudKit sync failed with code \(error.errorCode)")
        } catch {
            consecutiveFailures += 1
            if (error as? SyncError) == .accountChanged {
                cachedAccount = nil
                pausePollingUntilReactivated = true
                message = "Sign in to the iCloud account previously used with Pane."
            } else {
                message = "iCloud sync couldn’t finish. Pane will retry."
            }
            let nsError = error as NSError
            logger.error("Sync failed with \(nsError.domain, privacy: .public) code \(nsError.code)")
        }
    }

    private enum SyncError: Error { case accountChanged, invalidData }

    private func reconcile(_ profiles: ProfileManager) async throws -> Bool {
        let container = CKContainer(identifier: "iCloud.com.bryce.pane")
        let account: String
        if let cachedAccount {
            account = cachedAccount
        } else {
            guard try await container.accountStatus() == .available else { throw CKError(.notAuthenticated) }
            let fetched = try await container.userRecordID().recordName
            cachedAccount = fetched
            account = fetched
        }
        let database = container.privateCloudDatabase
        var journal = try await loadJournal(account: account)
        let manifestID = CKRecord.ID(recordName: "Library", zoneID: zoneID)
        let existing: CKRecord?
        do {
            existing = try await database.record(for: manifestID)
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .unknownItem {
            // A missing zone after a successful sync may mean the iCloud encryption key was reset.
            guard error.userInfo[CKErrorUserDidResetEncryptedDataKey] == nil,
                  journal.entries.isEmpty || error.code == .unknownItem else { throw error }
            if error.code == .zoneNotFound { _ = try await database.save(CKRecordZone(zoneID: zoneID)) }
            existing = nil
        }
        var manifestRecord = existing ?? CKRecord(recordType: "PaneLibrary", recordID: manifestID)
        var manifest: SyncManifest
        if let record = existing {
            guard let url = (record["payload"] as? CKAsset)?.fileURL else { throw SyncError.invalidData }
            manifest = try await Self.decodeManifest(at: url)
        } else {
            manifest = SyncManifest()
        }
        guard manifest.version == 1, manifest.entries.keys.allSatisfy(\.valid) else { throw SyncError.invalidData }

        let local = try await snapshot(profiles)
        let work = Set(local.keys).union(manifest.entries.keys).union(journal.entries.keys).sorted {
            if ($0.area == .profile) != ($1.area == .profile) { return $0.area == .profile }
            let firstExists = local[$0]?.fingerprint != journal.entries[$0]?.local
                ? local[$0] != nil : manifest.entries[$0] != nil
            let secondExists = local[$1]?.fingerprint != journal.entries[$1]?.local
                ? local[$1] != nil : manifest.entries[$1] != nil
            if firstExists != secondExists { return firstExists }
            if ($0.area == .bookmarkFolders) != ($1.area == .bookmarkFolders) { return $0.area == .bookmarkFolders }
            return firstExists ? $0.components.count < $1.components.count : $0.components.count > $1.components.count
        }
        guard work.contains(where: {
            local[$0]?.fingerprint != journal.entries[$0]?.local || manifest.entries[$0] != journal.entries[$0]?.remote
        }) else { return true }

        let workspace = Paths.baseSupport.deletingLastPathComponent().appending(path: "PaneCloudStaging-\(UUID().uuidString)", directoryHint: .isDirectory)
        try await SyncFiles.resetWorkspace(at: workspace)
        defer { Task.detached(priority: .utility) { await SyncFiles.remove(workspace) } }

        for path in work {
            try Task.checkCancellation()
            guard !profiles.isSwitching, !profiles.browser.isResettingLibrary else { return false }
            var value = local[path]
            let remote = manifest.entries[path]
            let prior = journal.entries[path]
            let localChanged = value?.fingerprint != prior?.local
            let remoteChanged = remote != prior?.remote
            if !localChanged && !remoteChanged { continue }

            let payload = workspace.appending(path: "asset-\(UUID().uuidString)")
            defer { Task.detached(priority: .utility) { await SyncFiles.remove(payload) } }

            let isMergeableJSON = path.area == .bookmarks || path.area == .bookmarkFolders || path.area == .downloadRecords
            let shouldPullFreshRemote = prior == nil && remote != nil && !isMergeableJSON

            if localChanged, value != nil || !remoteChanged, !shouldPullFreshRemote {
                if remoteChanged, isMergeableJSON, let remote, !remote.directory, case .file(let localFile, _, _) = value {
                    let remotePayload = workspace.appending(path: "remote-\(UUID().uuidString)")
                    defer { Task.detached(priority: .utility) { await SyncFiles.remove(remotePayload) } }
                    let record = try await database.record(for: recordID(remote.id))
                    guard let url = (record["payload"] as? CKAsset)?.fileURL else { throw SyncError.invalidData }
                    try await SyncFiles.restore(url, compressed: remote.compressed, at: remotePayload)
                    try Task.checkCancellation()
                    guard !profiles.isSwitching, !profiles.browser.isResettingLibrary,
                          try current(path, profiles)?.fingerprint == value?.fingerprint else { return false }
                    if let localData = try? Data(contentsOf: localFile),
                       let remoteData = try? Data(contentsOf: remotePayload),
                       let merged = PaneCloudMerge.mergeJSON(area: path.area.rawValue, localData: localData, remoteData: remoteData, preferRemote: prior == nil) {
                        try merged.write(to: localFile, options: SyncFiles.protection)
                        reloadStoreIfActive(for: path, profiles: profiles)
                        value = try current(path, profiles)
                    }
                }
                guard !profiles.isSwitching, !profiles.browser.isResettingLibrary,
                      try current(path, profiles)?.fingerprint == value?.fingerprint else { return false }
                let next: SyncVersion?
                var records: [CKRecord] = []
                if let value {
                    let id = UUID()
                    let directory = value.fingerprint == "directory"
                    let compressed = try await SyncFiles.stage(value, at: payload)
                    guard !profiles.isSwitching, !profiles.browser.isResettingLibrary,
                          try current(path, profiles)?.fingerprint == value.fingerprint else { return false }
                    next = SyncVersion(id: id, directory: directory, compressed: compressed)
                    if !directory {
                        let record = CKRecord(recordType: "PaneFile", recordID: recordID(id))
                        record["payload"] = CKAsset(fileURL: payload)
                        records.append(record)
                    }
                } else {
                    next = nil
                }
                manifest.entries[path] = next
                let index = workspace.appending(path: "manifest")
                try SyncFiles.encode(manifest).write(to: index, options: SyncFiles.protection)
                manifestRecord["payload"] = CKAsset(fileURL: index)
                let obsolete = remote.flatMap { $0.directory ? nil : recordID($0.id) }
                let result = try await database.modifyRecords(
                    saving: records + [manifestRecord], deleting: [obsolete].compactMap { $0 },
                    savePolicy: .ifServerRecordUnchanged, atomically: true
                )
                guard let saved = result.saveResults[manifestID] else { throw SyncError.invalidData }
                manifestRecord = try saved.get()
                journal.entries[path] = next.map { SyncJournal.Entry(local: value?.fingerprint, remote: $0) }
            } else {
                if let remote, !remote.directory {
                    let record = try await database.record(for: recordID(remote.id))
                    guard let url = (record["payload"] as? CKAsset)?.fileURL else { throw SyncError.invalidData }
                    try await SyncFiles.restore(url, compressed: remote.compressed, at: payload)
                }
                try Task.checkCancellation()
                guard !profiles.isSwitching, !profiles.browser.isResettingLibrary,
                      try current(path, profiles)?.fingerprint == value?.fingerprint else { return false }
                try apply(remote, from: payload, path: path, profiles: profiles)
                let installed = try current(path, profiles)
                journal.entries[path] = remote.map { SyncJournal.Entry(local: installed?.fingerprint, remote: $0) }
            }
            try await saveJournal(journal)
        }
        return true
    }

    private func reloadStoreIfActive(for path: SyncPath, profiles: ProfileManager) {
        guard path.profileID == profiles.current.id else { return }
        switch path.area {
        case .bookmarks, .bookmarkFolders: profiles.browser.bookmarks.reload()
        case .downloadRecords: profiles.browser.downloads.reloadRecords()
        case .downloads, .lockedDownloads: profiles.browser.downloads.refresh()
        case .profile: break
        }
    }

    private func recordID(_ id: UUID) -> CKRecord.ID {
        CKRecord.ID(recordName: id.uuidString, zoneID: zoneID)
    }

    @concurrent
    private static func decodeManifest(at url: URL) async throws -> SyncManifest {
        try JSONDecoder().decode(SyncManifest.self, from: Data(contentsOf: url))
    }

    @concurrent
    private static func readJournal(at url: URL) async throws -> SyncJournal? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(SyncJournal.self, from: Data(contentsOf: url))
    }

    @concurrent
    private static func writeJournal(_ journal: SyncJournal, to url: URL) async throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try SyncFiles.encode(journal).write(to: url, options: SyncFiles.protection)
    }

    private func loadJournal(account: String) async throws -> SyncJournal {
        if let journal = try await Self.readJournal(at: journalURL) {
            guard journal.account == account else { throw SyncError.accountChanged }
            return journal
        }
        let journal = SyncJournal(account: account)
        try await saveJournal(journal)
        return journal
    }

    private func saveJournal(_ journal: SyncJournal) async throws {
        try await Self.writeJournal(journal, to: journalURL)
    }

    private func snapshot(_ profiles: ProfileManager) async throws -> [SyncPath: SyncLocal] {
        var files = try await SyncLocal.scan(profiles.profiles.map(\.id))
        for entry in try profiles.cloudProfiles() {
            let path = SyncPath(profileID: entry.profile.id, area: .profile)
            files[path] = try .profile(SyncFiles.encode(entry))
        }
        return files
    }

    private func current(_ path: SyncPath, _ profiles: ProfileManager) throws -> SyncLocal? {
        if path.area == .profile {
            return try profiles.cloudProfile(id: path.profileID).map { try .profile(SyncFiles.encode($0)) }
        }
        return try SyncLocal.read(path.url)
    }

    private func apply(_ remote: SyncVersion?, from payload: URL, path: SyncPath, profiles: ProfileManager) throws {
        if path.area == .profile {
            guard remote != nil else {
                profiles.removeCloudProfile(id: path.profileID)
                return
            }
            let profile = try JSONDecoder().decode(SyncedProfile.self, from: Data(contentsOf: payload))
            guard profile.profile.id == path.profileID else { throw SyncError.invalidData }
            try profiles.restoreCloudProfile(profile)
            return
        }
        guard profiles.profiles.contains(where: { $0.id == path.profileID }) else { throw SyncError.invalidData }
        let fm = FileManager.default
        let file = path.url
        var parent = file.deletingLastPathComponent()
        for _ in path.components {
            if (try? parent.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                throw SyncError.invalidData
            }
            parent.deleteLastPathComponent()
        }
        if let remote {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            if remote.directory {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: file.path, isDirectory: &isDir), !isDir.boolValue {
                    try fm.removeItem(at: file)
                }
                try fm.createDirectory(at: file, withIntermediateDirectories: true)
            } else {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: file.path, isDirectory: &isDir), isDir.boolValue {
                    try fm.removeItem(at: file)
                }
                let result = payload.withUnsafeFileSystemRepresentation { source in
                    file.withUnsafeFileSystemRepresentation { destination in rename(source, destination) }
                }
                if result != 0 {
                    if fm.fileExists(atPath: file.path) {
                        _ = try fm.replaceItemAt(file, withItemAt: payload)
                    } else {
                        try fm.moveItem(at: payload, to: file)
                    }
                }
            }
        } else if let existing = try SyncLocal.read(file) {
            if case .directory = existing {
                let entries = (try? fm.contentsOfDirectory(atPath: file.path)) ?? []
                if entries.allSatisfy({ $0.hasPrefix(".") }) {
                    for hidden in entries { try? fm.removeItem(at: file.appending(path: hidden)) }
                }
                // A download created locally after the snapshot can keep its folder.
                if rmdir(file.path) != 0 && errno != ENOTEMPTY { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            } else {
                try fm.removeItem(at: file)
            }
        }
        reloadStoreIfActive(for: path, profiles: profiles)
    }
}
