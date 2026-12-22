import CommonCrypto
import Foundation

nonisolated enum StreamError: LocalizedError {
    case protected
    case noSegments
    case badResponse(Int)
    case badKey

    var errorDescription: String? {
        switch self {
        case .protected: "This stream is protected and can't be saved."
        case .noSegments: "No video segments were found in that stream."
        case .badResponse(let code): "The stream server responded with \(code)."
        case .badKey: "Couldn't get the decryption key for this stream."
        }
    }
}

nonisolated struct HLSPlaylist: Equatable {
    struct Variant: Equatable {
        let url: URL
        let bandwidth: Int
        let height: Int
    }

    struct Key: Equatable {
        let url: URL
        let iv: Data?
    }

    struct Segment: Equatable {
        let url: URL
        let key: Key?
        let sequence: Int
        var byteRange: ClosedRange<Int64>? = nil
    }

    enum Kind: Equatable {
        case master([Variant])
        case media(segments: [Segment], map: URL?)
    }

    let kind: Kind
    var mapKey: Key? = nil
    var mapByteRange: ClosedRange<Int64>? = nil
    var mediaSequence: Int = 0

    static func parse(_ text: String, base: URL) throws -> HLSPlaylist {
        let cleaned = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        let lines = cleaned.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.first(where: { !$0.isEmpty }) == "#EXTM3U" else { throw StreamError.noSegments }
        if lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF") }) {
            var variants: [Variant] = []
            var pending: (bandwidth: Int, height: Int)?
            for line in lines {
                if line.hasPrefix("#EXT-X-STREAM-INF") {
                    let attributes = attributes(in: line)
                    let resolution = (attributes["RESOLUTION"] ?? "").split(separator: "x").compactMap { Int($0) }
                    pending = (Int(attributes["BANDWIDTH"] ?? "") ?? 0, resolution.count == 2 ? resolution[1] : 0)
                } else if let info = pending, !line.isEmpty, !line.hasPrefix("#"), let url = URL(string: line, relativeTo: base)?.absoluteURL {
                    variants.append(Variant(url: url, bandwidth: info.bandwidth, height: info.height))
                    pending = nil
                }
            }
            guard !variants.isEmpty else { throw StreamError.noSegments }
            return HLSPlaylist(kind: .master(variants))
        }

        var sequence = 0
        for line in lines where line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
            sequence = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
        }
        var segments: [Segment] = []
        var key: Key?
        var map: URL?
        var mapKey: Key?
        var mapByteRange: ClosedRange<Int64>?
        var index = 0
        var pendingRange: ClosedRange<Int64>?
        var lastOffsetByURI: [URL: Int64] = [:]

        func parseByteRange(_ spec: String, for uri: URL) -> ClosedRange<Int64>? {
            let parts = spec.split(separator: "@", maxSplits: 1)
            guard let length = Int64(parts[0]), length > 0 else { return nil }
            let start = parts.count == 2 ? Int64(parts[1]) : lastOffsetByURI[uri]
            guard let offset = start, offset >= 0 else { return nil }
            lastOffsetByURI[uri] = offset + length
            return offset ... (offset + length - 1)
        }

        for line in lines {
            if line.hasPrefix("#EXT-X-KEY:") {
                let attributes = attributes(in: line)
                switch attributes["METHOD"] {
                case "NONE": key = nil
                case "AES-128":
                    guard let raw = attributes["URI"], let uri = URL(string: raw, relativeTo: base)?.absoluteURL else { throw StreamError.badKey }
                    key = Key(url: uri, iv: attributes["IV"].flatMap(hexData))
                default: throw StreamError.protected
                }
            } else if line.hasPrefix("#EXT-X-MAP:") {
                let attributes = attributes(in: line)
                if let raw = attributes["URI"], let uri = URL(string: raw, relativeTo: base)?.absoluteURL {
                    map = uri
                    mapKey = key
                    if let spec = attributes["BYTERANGE"] { mapByteRange = parseByteRange(spec, for: uri) }
                }
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                pendingRange = nil
                let spec = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
                let parts = spec.split(separator: "@", maxSplits: 1)
                if let length = Int64(parts[0]), length > 0 {
                    if parts.count == 2, let offset = Int64(parts[1]), offset >= 0 {
                        pendingRange = offset ... (offset + length - 1)
                    } else {
                        pendingRange = (-length) ... (-length) // marker resolved once URL line follows
                    }
                }
            } else if !line.isEmpty, !line.hasPrefix("#"), let url = URL(string: line, relativeTo: base)?.absoluteURL {
                var resolvedRange = pendingRange
                pendingRange = nil
                if let r = resolvedRange {
                    if r.lowerBound < 0 {
                        let length = -r.lowerBound
                        let offset = lastOffsetByURI[url] ?? 0
                        resolvedRange = offset ... (offset + length - 1)
                        lastOffsetByURI[url] = offset + length
                    } else {
                        lastOffsetByURI[url] = r.upperBound + 1
                    }
                }
                segments.append(Segment(url: url, key: key, sequence: sequence + index, byteRange: resolvedRange))
                index += 1
            }
        }
        guard !segments.isEmpty else { throw StreamError.noSegments }
        return HLSPlaylist(kind: .media(segments: segments, map: map), mapKey: mapKey, mapByteRange: mapByteRange, mediaSequence: sequence)
    }

    static func attributes(in line: String) -> [String: String] {
        guard let colon = line.firstIndex(of: ":") else { return [:] }
        var result: [String: String] = [:]
        var key = ""
        var value = ""
        var readingValue = false
        var quoted = false
        for character in line[line.index(after: colon)...] {
            if character == "\"" { quoted.toggle(); continue }
            if !quoted, character == "," {
                if !key.isEmpty { result[key] = value }
                key = ""
                value = ""
                readingValue = false
                continue
            }
            if !quoted, character == "=", !readingValue {
                readingValue = true
                continue
            }
            if readingValue { value.append(character) } else { key.append(character) }
        }
        if !key.isEmpty { result[key] = value }
        return result
    }

    static func hexData(_ text: String) -> Data? {
        var digits = Substring(text)
        if digits.hasPrefix("0x") || digits.hasPrefix("0X") { digits = digits.dropFirst(2) }
        guard !digits.isEmpty else { return nil }
        let padded = digits.count % 2 == 1 ? "0" + String(digits) : String(digits)
        var data = Data()
        var index = padded.startIndex
        while index < padded.endIndex {
            let next = padded.index(index, offsetBy: 2)
            guard let byte = UInt8(padded[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }
}

nonisolated enum StreamDownloader {
    private static let fragmentedExtensions: Set<String> = ["m4s", "mp4", "m4a", "m4v", "cmfv", "cmfa"]
    private static let concurrency = 4
    private static let retryableHTTPStatuses: Set<Int> = [429, 502, 503, 504]

    static func isPlaylist(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.path().lowercased().hasSuffix(".m3u8")
    }

    static func download(_ url: URL, request template: URLRequest, into directory: URL, name: String, profileID: UUID? = ProfileStorage.activeID, progress: @escaping @MainActor (Double) -> Void) async throws -> URL {
        let work = Paths.support(for: profileID).appending(path: "Streams/\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let originHost = template.url?.host()?.lowercased() ?? url.host()?.lowercased()
        var playlist = try HLSPlaylist.parse(String(decoding: try await fetchData(template, url, originHost: originHost), as: UTF8.self), base: url)
        if case .master(let variants) = playlist.kind {
            guard let best = variants.max(by: { $0.bandwidth < $1.bandwidth }) else { throw StreamError.noSegments }
            playlist = try HLSPlaylist.parse(String(decoding: try await fetchData(template, best.url, originHost: originHost), as: UTF8.self), base: best.url)
        }
        guard case .media(let segments, let map) = playlist.kind else { throw StreamError.noSegments }

        var keys: [URL: Data] = [:]
        var keyURLs: [URL] = []
        if let mk = playlist.mapKey { keyURLs.append(mk.url) }
        keyURLs += segments.compactMap { $0.key?.url }
        for keyURL in keyURLs where keys[keyURL] == nil {
            let data = try await fetchData(template, keyURL, originHost: originHost)
            guard data.count == kCCKeySizeAES128 else { throw StreamError.badKey }
            keys[keyURL] = data
        }

        let fragmented = map != nil || fragmentedExtensions.contains(segments[0].url.pathExtension.lowercased())
        var jobs: [(url: URL, key: HLSPlaylist.Key?, sequence: Int, byteRange: ClosedRange<Int64>?)] = []
        if let map { jobs.append((map, playlist.mapKey, playlist.mediaSequence, playlist.mapByteRange)) }
        jobs += segments.map { (url: $0.url, key: $0.key, sequence: $0.sequence, byteRange: $0.byteRange) }
        let total = jobs.count
        let fetchJobs = jobs
        let keyData = keys

        let run: @Sendable (Int) async throws -> Int = { index in
            let job = fetchJobs[index]
            var req = template
            if let range = job.byteRange {
                req.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
            }
            var data = try await fetchData(req, job.url, originHost: originHost, expectedByteRange: job.byteRange)
            if let key = job.key, let secret = keyData[key.url] {
                data = try decrypt(data, key: secret, iv: iv(for: key, sequence: job.sequence))
            }
            try data.write(to: work.appending(path: "\(index)"))
            return index
        }

        await progress(0)
        try await withThrowingTaskGroup(of: Int.self) { group in
            var next = 0
            while next < min(concurrency, total) {
                let index = next
                next += 1
                group.addTask { try await run(index) }
            }
            var done = 0
            for try await _ in group {
                done += 1
                await progress(Double(done) / Double(total))
                if next < total {
                    let index = next
                    next += 1
                    group.addTask { try await run(index) }
                }
            }
        }

        let output = Paths.unique(in: directory, name: "\(name).\(fragmented ? "mp4" : "ts")")
        guard FileManager.default.createFile(atPath: output.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: output) else { throw StreamError.noSegments }
        do {
            for index in 0..<total {
                let input = try FileHandle(forReadingFrom: work.appending(path: "\(index)"))
                while let chunk = try input.read(upToCount: 8 << 20), !chunk.isEmpty { try handle.write(contentsOf: chunk) }
                try input.close()
            }
            try handle.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: output)
            throw error
        }
        return output
    }

    static func fetchData(_ template: URLRequest, _ url: URL, originHost: String? = nil, expectedByteRange: ClosedRange<Int64>? = nil) async throws -> Data {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do {
                var request = template
                request.url = url
                request.timeoutInterval = 30
                // Never forward the playlist origin's Cookie or Referer headers to a different host.
                if let originHost, let targetHost = url.host()?.lowercased(), targetHost != originHost {
                    request.setValue(nil, forHTTPHeaderField: "Cookie")
                    request.setValue(nil, forHTTPHeaderField: "Referer")
                }
                let (data, response) = try await ProfileStorage.anonymousNetwork.data(for: request)
                if let http = response as? HTTPURLResponse {
                    guard (200..<300).contains(http.statusCode) else {
                        throw StreamError.badResponse(http.statusCode)
                    }
                    if let range = expectedByteRange, http.statusCode == 200 {
                        let lo = Int(range.lowerBound)
                        let hi = Int(range.upperBound) + 1
                        guard lo >= 0, hi <= data.count, lo < hi else {
                            throw StreamError.badResponse(http.statusCode)
                        }
                        return Data(data[(data.startIndex + lo)..<(data.startIndex + hi)])
                    }
                }
                return data
            } catch is CancellationError {
                throw CancellationError()
            } catch let StreamError.badResponse(code) where retryableHTTPStatuses.contains(code) {
                attempt += 1
                if attempt >= 3 { throw StreamError.badResponse(code) }
                try await Task.sleep(for: .seconds(Double(attempt)))
            } catch let error as StreamError {
                throw error
            } catch {
                attempt += 1
                if attempt >= 3 { throw error }
                try await Task.sleep(for: .seconds(Double(attempt)))
            }
        }
    }

    static func iv(for key: HLSPlaylist.Key, sequence: Int) -> Data {
        if let iv = key.iv {
            if iv.count == kCCBlockSizeAES128 { return iv }
            if iv.count < kCCBlockSizeAES128 {
                return Data(repeating: 0, count: kCCBlockSizeAES128 - iv.count) + iv
            }
            return Data(iv.suffix(kCCBlockSizeAES128))
        }
        var bytes = [UInt8](repeating: 0, count: kCCBlockSizeAES128)
        var value = UInt64(max(sequence, 0))
        for index in stride(from: 15, through: 8, by: -1) {
            bytes[index] = UInt8(value & 0xff)
            value >>= 8
        }
        return Data(bytes)
    }

    static func decrypt(_ data: Data, key: Data, iv: Data) throws -> Data {
        var output = Data(count: data.count + kCCBlockSizeAES128)
        var moved = 0
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES128), CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                                input.baseAddress, data.count, out.baseAddress, out.count, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw StreamError.badKey }
        return output.prefix(moved)
    }
}
