import Foundation
import zlib

/// Reads the ZIP central directory. Only stored files and raw DEFLATE streams
/// are extracted; archive paths are never passed to a filesystem extractor.
struct SkinZip {
    // Bound the archive itself, not only its output: the central directory is
    // parsed before any file is extracted.
    private static let maxArchiveBytes: UInt64 = 20 * 1024 * 1024
    private static let maxEntries = 2000
    private let file: FileHandle
    private let length: Int

    static func read(_ file: FileHandle) throws -> SkinFiles {
        let length = try file.seekToEnd()
        guard length <= maxArchiveBytes else { throw SkinImportError.zipTooLarge }
        guard let count = Int(exactly: length) else { throw SkinImportError.invalidZip }
        return try SkinZip(file: file, length: count).extract()
    }

    private func bytes(at offset: Int, count: Int) throws -> Data {
        guard count >= 0, offset >= 0, offset <= length - count else { throw SkinImportError.invalidZip }
        if count == 0 { return Data() }
        try file.seek(toOffset: UInt64(offset))
        guard let data = try file.read(upToCount: count), data.count == count else { throw SkinImportError.invalidZip }
        return data
    }

    private func extract() throws -> SkinFiles {
        // The end record is followed only by the optional 16-bit-length comment.
        guard length >= 22 else { throw SkinImportError.invalidZip }
        let tailOffset = max(0, length - 22 - 65_535)
        let tail = try bytes(at: tailOffset, count: length - tailOffset)
        guard let end = stride(from: tail.count - 22, through: 0, by: -1).first(where: {
            tail.u32($0) == 0x06054b50 && $0 + 22 + tail.u16($0 + 20) == tail.count
        }), tail.u32(end + 4) == 0, tail.u16(end + 8) == tail.u16(end + 10) else {
            throw SkinImportError.invalidZip
        }
        let directory = tail.u32(end + 16)
        let directoryEnd = tailOffset + end
        guard directory + tail.u32(end + 12) == directoryEnd else { throw SkinImportError.invalidZip }
        // Directories and ignored entries count too.
        let entries = tail.u16(end + 10)
        guard entries <= Self.maxEntries else { throw SkinImportError.zipTooManyEntries }

        var tree = SkinFiles()
        var offset = directory
        for _ in 0..<entries {
            guard offset + 46 <= directoryEnd else { throw SkinImportError.invalidZip }
            let header = try bytes(at: offset, count: 46)
            guard header.u32(0) == 0x02014b50, header.u16(34) == 0 else { throw SkinImportError.invalidZip }
            let nameBytes = try bytes(at: offset + 46, count: header.u16(28))
            offset += 46 + nameBytes.count + header.u16(30) + header.u16(32)
            guard offset <= directoryEnd, let name = String(data: nameBytes, encoding: .utf8) else {
                throw SkinImportError.invalidZip
            }
            // A folder import never opens an ignored subtree, so its entries skip the type checks too.
            if try SkinFiles.isIgnored(name) { continue }

            let attributes = header.u32(38)
            let kind = mode_t(attributes >> 16) & S_IFMT
            let isDirectory = name.hasSuffix("/") || attributes & 0x10 != 0 || kind == S_IFDIR
            // DOS volume labels, devices and reparse points are not regular files either.
            guard [0, S_IFREG, S_IFDIR].contains(kind), !(isDirectory && kind == S_IFREG),
                  attributes & (0x08 | 0x40 | 0x400) == 0 else { throw SkinImportError.unsupportedFile(name) }
            guard let path = try tree.register(name, directory: isDirectory), !isDirectory else { continue }

            try tree.add(path) { limit in
                let flags = header.u16(8)
                let method = header.u16(10)
                // Permit DEFLATE options, a trailing data descriptor and UTF-8 names.
                guard flags & ~0x080e == 0, method == 0 || method == 8 else { throw SkinImportError.invalidZip }
                let localOffset = header.u32(42)
                let local = try bytes(at: localOffset, count: 30)
                guard local.u32(0) == 0x04034b50, local.u16(6) == flags, local.u16(8) == method,
                      try bytes(at: localOffset + 30, count: local.u16(26)) == nameBytes else {
                    throw SkinImportError.invalidZip
                }
                let start = localOffset + 30 + local.u16(26) + local.u16(28)
                let size = header.u32(20)
                guard start + size <= directory else { throw SkinImportError.invalidZip }

                let data: Data
                if method == 0 {
                    guard size <= limit else { throw SkinImportError.tooLarge }
                    data = try bytes(at: start, count: size)
                } else {
                    data = try inflateFile(start: start, size: size, limit: limit)
                }
                let crc = data.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt(data.count)) }
                guard data.count == header.u32(24), crc == header.u32(16) else { throw SkinImportError.invalidZip }
                return data
            }
        }
        guard offset == directoryEnd else { throw SkinImportError.invalidZip }
        return tree
    }

    private func inflateFile(start: Int, size: Int, limit: Int) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw SkinImportError.invalidZip
        }
        defer { inflateEnd(&stream) }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 32_768)
        var consumed = 0
        while true {
            let input = try bytes(at: start + consumed, count: min(32_768, size - consumed))
            consumed += input.count
            let ended = try input.withUnsafeBytes { raw in
                stream.next_in = UnsafeMutablePointer(mutating: raw.bindMemory(to: UInt8.self).baseAddress)
                stream.avail_in = uInt(raw.count)
                repeat {
                    let capacity = min(buffer.count, limit - result.count + 1)
                    let status = buffer.withUnsafeMutableBufferPointer { output in
                        stream.next_out = output.baseAddress
                        stream.avail_out = uInt(capacity)
                        return inflate(&stream, Z_NO_FLUSH)
                    }
                    let produced = capacity - Int(stream.avail_out)
                    guard result.count + produced <= limit else { throw SkinImportError.tooLarge }
                    result.append(contentsOf: buffer.prefix(produced))
                    if status == Z_STREAM_END {
                        guard stream.avail_in == 0, consumed == size else { throw SkinImportError.invalidZip }
                        return true
                    }
                    guard status == Z_OK else { throw SkinImportError.invalidZip }
                } while stream.avail_in > 0
                return false
            }
            if ended { return result }
        }
    }
}

private extension Data {
    func u16(_ offset: Int) -> Int {
        withUnsafeBytes { Int(UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self))) }
    }

    func u32(_ offset: Int) -> Int {
        withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self))) }
    }
}
