import Foundation
import NIOCore

// SFTP version 3 wire format (draft-ietf-secsh-filexfer-02), the version OpenSSH and practically every
// server speaks. Only the requests the plugin needs are implemented.

enum SFTPWireError: Error, Equatable {
    case malformed
    case packetTooLarge
}

enum SFTPPacketType: UInt8 {
    case initialize = 1
    case version = 2
    case open = 3
    case close = 4
    case write = 6
    case lstat = 7
    case opendir = 11
    case readdir = 12
    case remove = 13
    case mkdir = 14
    case realpath = 16
    case stat = 17
    case status = 101
    case handle = 102
    case data = 103
    case name = 104
    case attrs = 105
}

/// SSH_FX_* status codes.
enum SFTPStatus {
    static let ok: UInt32 = 0
    static let eof: UInt32 = 1
    static let noSuchFile: UInt32 = 2
    static let permissionDenied: UInt32 = 3
    static let failure: UInt32 = 4
    static let badMessage: UInt32 = 5
    static let noConnection: UInt32 = 6
    static let connectionLost: UInt32 = 7
    static let operationUnsupported: UInt32 = 8
}

/// SSH_FXF_* open flags.
enum SFTPOpenFlags {
    static let read: UInt32 = 0x01
    static let write: UInt32 = 0x02
    static let append: UInt32 = 0x04
    static let create: UInt32 = 0x08
    static let truncate: UInt32 = 0x10
    static let exclusive: UInt32 = 0x20
}

/// File attributes (ATTRS). Only the fields of version 3.
struct SFTPAttributes: Equatable, Sendable {
    var size: UInt64?
    var uid: UInt32?
    var gid: UInt32?
    var permissions: UInt32?
    var accessTime: UInt32?
    var modificationTime: UInt32?

    static let empty = SFTPAttributes()

    private static let sizeFlag: UInt32 = 0x01
    private static let uidGidFlag: UInt32 = 0x02
    private static let permissionsFlag: UInt32 = 0x04
    private static let timesFlag: UInt32 = 0x08
    private static let extendedFlag: UInt32 = 0x8000_0000

    func write(to buffer: inout ByteBuffer) {
        var flags: UInt32 = 0
        if size != nil { flags |= Self.sizeFlag }
        if uid != nil, gid != nil { flags |= Self.uidGidFlag }
        if permissions != nil { flags |= Self.permissionsFlag }
        if accessTime != nil, modificationTime != nil { flags |= Self.timesFlag }
        buffer.writeInteger(flags)
        if let size { buffer.writeInteger(size) }
        if let uid, let gid {
            buffer.writeInteger(uid)
            buffer.writeInteger(gid)
        }
        if let permissions { buffer.writeInteger(permissions) }
        if let accessTime, let modificationTime {
            buffer.writeInteger(accessTime)
            buffer.writeInteger(modificationTime)
        }
    }

    static func read(from buffer: inout ByteBuffer) throws -> SFTPAttributes {
        guard let flags = buffer.readInteger(as: UInt32.self) else { throw SFTPWireError.malformed }
        var attributes = SFTPAttributes()
        if flags & sizeFlag != 0 {
            guard let size = buffer.readInteger(as: UInt64.self) else { throw SFTPWireError.malformed }
            attributes.size = size
        }
        if flags & uidGidFlag != 0 {
            guard let uid = buffer.readInteger(as: UInt32.self), let gid = buffer.readInteger(as: UInt32.self) else {
                throw SFTPWireError.malformed
            }
            attributes.uid = uid
            attributes.gid = gid
        }
        if flags & permissionsFlag != 0 {
            guard let permissions = buffer.readInteger(as: UInt32.self) else { throw SFTPWireError.malformed }
            attributes.permissions = permissions
        }
        if flags & timesFlag != 0 {
            guard let atime = buffer.readInteger(as: UInt32.self), let mtime = buffer.readInteger(as: UInt32.self) else {
                throw SFTPWireError.malformed
            }
            attributes.accessTime = atime
            attributes.modificationTime = mtime
        }
        if flags & extendedFlag != 0 {
            guard let count = buffer.readInteger(as: UInt32.self) else { throw SFTPWireError.malformed }
            for _ in 0 ..< count {
                _ = try buffer.readSFTPString()
                _ = try buffer.readSFTPString()
            }
        }
        return attributes
    }

    /// File type from the permission bits (S_IFMT), when the server sent them.
    var kind: RemoteEntry.Kind? {
        guard let permissions else { return nil }
        switch permissions & 0o170000 {
        case 0o040000: return .dir
        case 0o100000: return .file
        case 0o120000: return .link
        default: return .other
        }
    }
}

struct SFTPNameEntry: Equatable, Sendable {
    let filename: String
    let longname: String
    let attributes: SFTPAttributes
}

enum SFTPRequest: Sendable {
    case open(path: String, flags: UInt32)
    case close(handle: [UInt8])
    case write(handle: [UInt8], offset: UInt64, data: Data)
    case opendir(path: String)
    case readdir(handle: [UInt8])
    case remove(path: String)
    case mkdir(path: String)
    case realpath(path: String)
    case stat(path: String)
    case lstat(path: String)
}

enum SFTPResponse: Equatable, Sendable {
    case version(UInt32)
    case status(id: UInt32, code: UInt32, message: String)
    case handle(id: UInt32, handle: [UInt8])
    case data(id: UInt32, data: Data)
    case name(id: UInt32, entries: [SFTPNameEntry])
    case attrs(id: UInt32, attributes: SFTPAttributes)
    /// A reply type this client never asks for (EXTENDED_REPLY, …).
    case other(id: UInt32, type: UInt8)

    var requestId: UInt32? {
        switch self {
        case .version: return nil
        case .status(let id, _, _), .handle(let id, _), .data(let id, _), .name(let id, _),
             .attrs(let id, _), .other(let id, _):
            return id
        }
    }
}

enum SFTPCodec {
    /// Largest reply accepted (a READDIR batch of long names is the biggest thing a server sends here).
    static let maximumPacketLength = 4 * 1024 * 1024

    /// SSH_FXP_INIT, version 3.
    static func encodeInit(into buffer: inout ByteBuffer) {
        framed(&buffer) { body in
            body.writeInteger(SFTPPacketType.initialize.rawValue)
            body.writeInteger(UInt32(3))
        }
    }

    static func encode(_ request: SFTPRequest, id: UInt32, into buffer: inout ByteBuffer) {
        framed(&buffer) { body in
            switch request {
            case .open(let path, let flags):
                body.writeInteger(SFTPPacketType.open.rawValue)
                body.writeInteger(id)
                body.writeSFTPString(path)
                body.writeInteger(flags)
                SFTPAttributes.empty.write(to: &body)
            case .close(let handle):
                body.writeInteger(SFTPPacketType.close.rawValue)
                body.writeInteger(id)
                body.writeSFTPString(handle)
            case .write(let handle, let offset, let data):
                body.writeInteger(SFTPPacketType.write.rawValue)
                body.writeInteger(id)
                body.writeSFTPString(handle)
                body.writeInteger(offset)
                body.writeInteger(UInt32(data.count))
                body.writeBytes(data)
            case .opendir(let path):
                body.writeInteger(SFTPPacketType.opendir.rawValue)
                body.writeInteger(id)
                body.writeSFTPString(path)
            case .readdir(let handle):
                body.writeInteger(SFTPPacketType.readdir.rawValue)
                body.writeInteger(id)
                body.writeSFTPString(handle)
            case .remove(let path):
                body.writeInteger(SFTPPacketType.remove.rawValue)
                body.writeInteger(id)
                body.writeSFTPString(path)
            case .mkdir(let path):
                body.writeInteger(SFTPPacketType.mkdir.rawValue)
                body.writeInteger(id)
                body.writeSFTPString(path)
                SFTPAttributes.empty.write(to: &body)
            case .realpath(let path):
                body.writeInteger(SFTPPacketType.realpath.rawValue)
                body.writeInteger(id)
                body.writeSFTPString(path)
            case .stat(let path):
                body.writeInteger(SFTPPacketType.stat.rawValue)
                body.writeInteger(id)
                body.writeSFTPString(path)
            case .lstat(let path):
                body.writeInteger(SFTPPacketType.lstat.rawValue)
                body.writeInteger(id)
                body.writeSFTPString(path)
            }
        }
    }

    /// Writes a uint32 length followed by the body.
    private static func framed(_ buffer: inout ByteBuffer, _ writeBody: (inout ByteBuffer) -> Void) {
        let lengthIndex = buffer.writerIndex
        buffer.writeInteger(UInt32(0))
        writeBody(&buffer)
        let length = buffer.writerIndex - lengthIndex - 4
        buffer.setInteger(UInt32(length), at: lengthIndex)
    }

    /// Removes and returns the next complete packet body (type byte onwards), or nil if more bytes are needed.
    static func nextPacket(from buffer: inout ByteBuffer) throws -> ByteBuffer? {
        guard let length = buffer.getInteger(at: buffer.readerIndex, as: UInt32.self) else { return nil }
        guard length >= 1, Int(length) <= maximumPacketLength else { throw SFTPWireError.packetTooLarge }
        guard buffer.readableBytes >= 4 + Int(length) else { return nil }
        buffer.moveReaderIndex(forwardBy: 4)
        guard let packet = buffer.readSlice(length: Int(length)) else { throw SFTPWireError.malformed }
        return packet
    }

    static func decode(_ packet: ByteBuffer) throws -> SFTPResponse {
        var body = packet
        guard let typeByte = body.readInteger(as: UInt8.self) else { throw SFTPWireError.malformed }
        if typeByte == SFTPPacketType.version.rawValue {
            guard let version = body.readInteger(as: UInt32.self) else { throw SFTPWireError.malformed }
            return .version(version) // extension pairs ignored
        }
        guard let id = body.readInteger(as: UInt32.self) else { throw SFTPWireError.malformed }
        switch SFTPPacketType(rawValue: typeByte) {
        case .status?:
            guard let code = body.readInteger(as: UInt32.self) else { throw SFTPWireError.malformed }
            // The message and language tag are missing in some old servers' replies.
            let message = body.readableBytes > 0 ? (try? body.readSFTPText()) ?? "" : ""
            return .status(id: id, code: code, message: message)
        case .handle?:
            return .handle(id: id, handle: try body.readSFTPString())
        case .data?:
            return .data(id: id, data: Data(try body.readSFTPString()))
        case .name?:
            guard let count = body.readInteger(as: UInt32.self) else { throw SFTPWireError.malformed }
            // Each entry takes at least 12 bytes; reject counts the packet cannot hold.
            guard Int(count) <= body.readableBytes / 12 + 1 else { throw SFTPWireError.malformed }
            var entries: [SFTPNameEntry] = []
            entries.reserveCapacity(Int(count))
            for _ in 0 ..< count {
                let filename = try body.readSFTPText()
                let longname = try body.readSFTPText()
                let attributes = try SFTPAttributes.read(from: &body)
                entries.append(SFTPNameEntry(filename: filename, longname: longname, attributes: attributes))
            }
            return .name(id: id, entries: entries)
        case .attrs?:
            return .attrs(id: id, attributes: try SFTPAttributes.read(from: &body))
        default:
            return .other(id: id, type: typeByte)
        }
    }
}

extension ByteBuffer {
    mutating func writeSFTPString(_ value: String) {
        writeSFTPString(Array(value.utf8))
    }

    mutating func writeSFTPString(_ bytes: [UInt8]) {
        writeInteger(UInt32(bytes.count))
        writeBytes(bytes)
    }

    mutating func readSFTPString() throws -> [UInt8] {
        guard let length = readInteger(as: UInt32.self), Int(length) <= readableBytes,
              let bytes = readBytes(length: Int(length)) else {
            throw SFTPWireError.malformed
        }
        return bytes
    }

    /// File names are bytes on the server; they are shown as UTF-8, falling back to Latin-1.
    mutating func readSFTPText() throws -> String {
        let bytes = try readSFTPString()
        return String(bytes: bytes, encoding: .utf8) ?? String(bytes: bytes, encoding: .isoLatin1) ?? ""
    }
}
