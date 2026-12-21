import Compression
import Foundation

nonisolated enum ZipArchive {
    struct Malformed: LocalizedError {
        var errorDescription: String? { "The extension archive is damaged or uses an unsupported format." }
    }

    static let maxEntrySize = 64 * 1024 * 1024
    static let maxTotalSize = 256 * 1024 * 1024

    static func extract(_ data: Data, to destination: URL) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { throw Malformed() }
            let countBytes = raw.count
            func u16(_ o: Int) -> Int { Int(base[o]) | Int(base[o + 1]) << 8 }
            func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }

            guard countBytes >= 22 else { throw Malformed() }
            var end = countBytes - 22
            let floor = max(0, countBytes - 22 - 65_535)
            while end >= floor, u32(end) != 0x0605_4B50 { end -= 1 }
            guard end >= floor else { throw Malformed() }

            let count = u16(end + 10)
            var cursor = u32(end + 16)
            let root = destination.standardizedFileURL.path + "/"
            var total = 0

            enum PlannedKind {
                case directory
                case file(method: Int, start: Int, compressedSize: Int, size: Int)
            }
            struct PlannedEntry {
                let target: URL
                let kind: PlannedKind
            }

            var plan: [PlannedEntry] = []
            plan.reserveCapacity(count)

            for _ in 0..<count {
                guard cursor >= 0, cursor + 46 <= countBytes, u32(cursor) == 0x0201_4B50 else { throw Malformed() }
                let versionMadeBy = u16(cursor + 4) >> 8
                let method = u16(cursor + 10)
                let compressedSize = u32(cursor + 20)
                let size = u32(cursor + 24)
                let nameLength = u16(cursor + 28)
                let extraLength = u16(cursor + 30)
                let commentLength = u16(cursor + 32)
                let attributes = u32(cursor + 38)
                let localOffset = u32(cursor + 42)
                guard cursor + 46 + nameLength + extraLength + commentLength <= countBytes else { throw Malformed() }
                let nameSlice = UnsafeBufferPointer(start: base + cursor + 46, count: nameLength)
                let name = String(decoding: nameSlice, as: UTF8.self)
                cursor += 46 + nameLength + extraLength + commentLength

                let unixMode = attributes >> 16
                let isUnixSymlink = versionMadeBy == 3 && (unixMode & 0o170000) == 0o120000
                let isDirectoryAttr = (versionMadeBy == 3 && (unixMode & 0o170000) == 0o040000)
                    || (versionMadeBy == 0 && (attributes & 0x10) != 0)
                guard !name.isEmpty, !name.hasPrefix("/"), !name.contains("\0"), !isUnixSymlink, size <= maxEntrySize else { throw Malformed() }
                total += size
                guard total <= maxTotalSize else { throw Malformed() }

                let isDirectory = name.hasSuffix("/") || isDirectoryAttr
                let cleanName = isDirectory && name.hasSuffix("/") ? String(name.dropLast()) : name
                let target = destination.appending(path: cleanName).standardizedFileURL
                guard (target.path + (isDirectory ? "/" : "")).hasPrefix(root) || target.path == destination.standardizedFileURL.path else {
                    throw Malformed()
                }
                if isDirectory {
                    plan.append(PlannedEntry(target: target, kind: .directory))
                    continue
                }
                guard localOffset >= 0, localOffset + 30 <= countBytes, u32(localOffset) == 0x0403_4B50 else { throw Malformed() }
                let start = localOffset + 30 + u16(localOffset + 26) + u16(localOffset + 28)
                guard start >= 0, start + compressedSize <= countBytes else { throw Malformed() }
                switch method {
                case 0:
                    guard compressedSize == size else { throw Malformed() }
                case 8:
                    break
                default:
                    throw Malformed()
                }
                plan.append(PlannedEntry(target: target, kind: .file(method: method, start: start, compressedSize: compressedSize, size: size)))
            }

            let fm = FileManager.default
            try? fm.removeItem(at: destination)
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)

            for entry in plan {
                switch entry.kind {
                case .directory:
                    try fm.createDirectory(at: entry.target, withIntermediateDirectories: true)
                case let .file(method, start, compressedSize, size):
                    let contents: Data
                    if method == 0 {
                        contents = Data(bytes: base + start, count: compressedSize)
                    } else if size == 0 {
                        // Still decode to reject oversized deflate bombs declaring size == 0.
                        var probe = [UInt8](repeating: 0, count: 1)
                        let written = compression_decode_buffer(&probe, 1, base + start, compressedSize, nil, COMPRESSION_ZLIB)
                        guard written == 0 else { throw Malformed() }
                        contents = Data()
                    } else {
                        var output = [UInt8](repeating: 0, count: size + 1)
                        let written = compression_decode_buffer(&output, size + 1, base + start, compressedSize, nil, COMPRESSION_ZLIB)
                        guard written == size else { throw Malformed() }
                        contents = Data(output.prefix(size))
                    }
                    try fm.createDirectory(at: entry.target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try contents.write(to: entry.target)
                }
            }
        }
    }
}
