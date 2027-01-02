import Foundation
import Compression

/// Reads the parts of a ZIP file, which is what a Word or PowerPoint file is. Names and sizes come from the list at the
/// end of the file, as Google writes a part's size after its data and leaves it out in front.
struct ZipArchive: Sendable {
    private struct Entry: Sendable {
        let name: String
        let method: Int
        let packedSize: Int
        /// What the file says. It can be wrong, so unpacking counts for itself.
        let claimedSize: Int
        let header: Int
    }

    private let data: Data
    private let entries: [Entry]

    init(_ data: Data) throws {
        self.data = data
        entries = try Self.entries(in: data)
    }

    /// The unpacked part, or nil when there is none by that name. Names of parts ignore case.
    func part(_ name: String, limit: Int) throws -> Data? {
        guard let entry = entries.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else { return nil }
        var contents = Data()
        _ = try unpack(entry, limit: limit) { contents.append(contentsOf: $0) }
        return contents
    }

    /// Unpacks every part without keeping it, and stops as soon as they pass `limit` together.
    func checkUnpackedSize(limit: Int) throws {
        guard entries.reduce(0, { $0 + $1.claimedSize }) <= limit else { throw OfficeImportError.tooLarge }
        var room = limit
        for entry in entries { room -= try unpack(entry, limit: room) { _ in } }
    }

    // MARK: The list of parts

    private static func entries(in data: Data) throws -> [Entry] {
        // The end record is the last thing in the file, before a comment of up to 65,535 bytes.
        let endSize = 22
        let last = data.count - endSize
        guard let end = stride(from: last, through: max(0, last - 0xFFFF), by: -1).first(where: { data.number(at: $0, bytes: 4) == 0x0605_4B50 }),
              let count = data.number(at: end + 10, bytes: 2), var place = data.number(at: end + 16, bytes: 4) else { throw OfficeImportError.damaged }
        var entries: [Entry] = []
        for _ in 0..<count {
            guard data.number(at: place, bytes: 4) == 0x0201_4B50,
                  let method = data.number(at: place + 10, bytes: 2),
                  let packedSize = data.number(at: place + 20, bytes: 4), let claimedSize = data.number(at: place + 24, bytes: 4),
                  let nameLength = data.number(at: place + 28, bytes: 2), let extraLength = data.number(at: place + 30, bytes: 2),
                  let commentLength = data.number(at: place + 32, bytes: 2), let header = data.number(at: place + 42, bytes: 4),
                  let name = data.slice(at: place + 46, count: nameLength) else { throw OfficeImportError.damaged }
            entries.append(Entry(name: String(decoding: name, as: UTF8.self), method: method, packedSize: packedSize, claimedSize: claimedSize, header: header))
            place += 46 + nameLength + extraLength + commentLength
        }
        return entries
    }

    // MARK: Unpacking

    /// Hands the part over piece by piece, and returns its real size.
    private func unpack(_ entry: Entry, limit: Int, to take: (UnsafeRawBufferPointer) -> Void) throws -> Int {
        guard data.number(at: entry.header, bytes: 4) == 0x0403_4B50,
              let nameLength = data.number(at: entry.header + 26, bytes: 2), let extraLength = data.number(at: entry.header + 28, bytes: 2),
              let packed = data.slice(at: entry.header + 30 + nameLength + extraLength, count: entry.packedSize) else { throw OfficeImportError.damaged }
        let size: Int
        switch entry.method {
        case 0:
            guard packed.count <= limit else { throw OfficeImportError.tooLarge }
            packed.withUnsafeBytes { take($0) }
            size = packed.count
        case 8:
            size = try Self.inflate(packed, limit: limit, to: take)
        default:
            throw OfficeImportError.damaged
        }
        guard size == entry.claimedSize else { throw OfficeImportError.damaged }
        return size
    }

    private static func inflate(_ packed: Data, limit: Int, to take: (UnsafeRawBufferPointer) -> Void) throws -> Int {
        let room = 1 << 16
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: room)
        defer { buffer.deallocate() }
        return try packed.withUnsafeBytes { bytes in
            guard let source = bytes.bindMemory(to: UInt8.self).baseAddress else { throw OfficeImportError.damaged }
            var stream = compression_stream(dst_ptr: buffer, dst_size: room, src_ptr: source, src_size: bytes.count, state: nil)
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else { throw OfficeImportError.damaged }
            defer { compression_stream_destroy(&stream) }
            stream.src_ptr = source
            stream.src_size = bytes.count
            var total = 0
            while true {
                stream.dst_ptr = buffer
                stream.dst_size = room
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let made = room - stream.dst_size
                let ended = status == COMPRESSION_STATUS_END
                // Data that is cut off can also stand still without an error.
                guard ended || (status == COMPRESSION_STATUS_OK && made > 0) else { throw OfficeImportError.damaged }
                total += made
                guard total <= limit else { throw OfficeImportError.tooLarge }
                take(UnsafeRawBufferPointer(start: buffer, count: made))
                if ended { return total }
            }
        }
    }
}

extension Data {
    /// A little-endian number of up to four bytes, or nil when it lies outside the data.
    func number(at offset: Int, bytes: Int) -> Int? {
        slice(at: offset, count: bytes)?.reversed().reduce(0) { $0 << 8 | Int($1) }
    }

    func slice(at offset: Int, count length: Int) -> Data? {
        guard offset >= 0, length >= 0, offset <= count - length else { return nil }
        let start = startIndex + offset
        return self[start..<start + length]
    }
}
