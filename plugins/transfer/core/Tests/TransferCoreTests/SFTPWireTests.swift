import Foundation
import NIOCore
import XCTest
@testable import TransferCore

final class SFTPWireTests: XCTestCase {
    private func encode(_ request: SFTPRequest, id: UInt32) -> [UInt8] {
        var buffer = ByteBufferAllocator().buffer(capacity: 64)
        SFTPCodec.encode(request, id: id, into: &buffer)
        return Array(buffer.readableBytesView)
    }

    private func packet(_ body: [UInt8]) -> ByteBuffer {
        var buffer = ByteBufferAllocator().buffer(capacity: body.count + 4)
        buffer.writeInteger(UInt32(body.count))
        buffer.writeBytes(body)
        return buffer
    }

    private func be32(_ value: UInt32) -> [UInt8] {
        [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
    }

    private func string(_ text: String) -> [UInt8] {
        be32(UInt32(text.utf8.count)) + Array(text.utf8)
    }

    private func bytes(_ parts: [UInt8]...) -> [UInt8] {
        parts.flatMap { $0 }
    }

    func testInit() {
        var buffer = ByteBufferAllocator().buffer(capacity: 16)
        SFTPCodec.encodeInit(into: &buffer)
        XCTAssertEqual(Array(buffer.readableBytesView), bytes(be32(5), [1], be32(3)))
    }

    func testRequestEncoding() {
        XCTAssertEqual(encode(.opendir(path: "www"), id: 7), bytes(be32(12), [11], be32(7), string("www")))
        XCTAssertEqual(encode(.mkdir(path: "a"), id: 1), bytes(be32(14), [14], be32(1), string("a"), be32(0)))
        XCTAssertEqual(
            encode(.open(path: "f", flags: SFTPOpenFlags.write | SFTPOpenFlags.create | SFTPOpenFlags.truncate), id: 2),
            bytes(be32(18), [3], be32(2), string("f"), be32(0x1A), be32(0))
        )
        let write = encode(.write(handle: [0xAB, 0xCD], offset: 0x1_0000_0002, data: Data([9, 8, 7])), id: 3)
        XCTAssertEqual(write, bytes(be32(26), [6], be32(3), be32(2), [0xAB, 0xCD], be32(1), be32(2), be32(3), [9, 8, 7]))
        XCTAssertEqual(encode(.close(handle: [1]), id: 4), bytes(be32(10), [4], be32(4), be32(1), [1]))
        XCTAssertEqual(encode(.remove(path: "x"), id: 5), bytes(be32(10), [13], be32(5), string("x")))
        XCTAssertEqual(encode(.stat(path: "x"), id: 6).dropFirst(4).first, 17)
        XCTAssertEqual(encode(.lstat(path: "x"), id: 6).dropFirst(4).first, 7)
        XCTAssertEqual(encode(.realpath(path: "."), id: 6).dropFirst(4).first, 16)
        XCTAssertEqual(encode(.readdir(handle: [1]), id: 6).dropFirst(4).first, 12)
    }

    func testFramingAcrossFragments() throws {
        let body: [UInt8] = bytes([102], be32(9), be32(2), [0x01, 0x02])
        let full = Array(packet(body).readableBytesView) + Array(packet(bytes([2], be32(3))).readableBytesView)
        var buffer = ByteBufferAllocator().buffer(capacity: 64)
        buffer.writeBytes(full[0 ..< 3])
        XCTAssertNil(try SFTPCodec.nextPacket(from: &buffer))
        buffer.writeBytes(full[3 ..< 10])
        XCTAssertNil(try SFTPCodec.nextPacket(from: &buffer))
        buffer.writeBytes(full[10...])
        let first = try XCTUnwrap(try SFTPCodec.nextPacket(from: &buffer))
        XCTAssertEqual(try SFTPCodec.decode(first), .handle(id: 9, handle: [1, 2]))
        let second = try XCTUnwrap(try SFTPCodec.nextPacket(from: &buffer))
        XCTAssertEqual(try SFTPCodec.decode(second), .version(3))
        XCTAssertNil(try SFTPCodec.nextPacket(from: &buffer))

        var huge = ByteBufferAllocator().buffer(capacity: 8)
        huge.writeInteger(UInt32(64 * 1024 * 1024))
        XCTAssertThrowsError(try SFTPCodec.nextPacket(from: &huge))
    }

    func testStatusDecoding() throws {
        let full: [UInt8] = bytes([101], be32(4), be32(2), string("No such file"), string("en"))
        XCTAssertEqual(try SFTPCodec.decode(packetBody(full)), .status(id: 4, code: 2, message: "No such file"))
        // Old servers omit message and language.
        let short: [UInt8] = bytes([101], be32(5), be32(0))
        XCTAssertEqual(try SFTPCodec.decode(packetBody(short)), .status(id: 5, code: 0, message: ""))
        XCTAssertThrowsError(try SFTPCodec.decode(packetBody([101, 0, 0])))
    }

    func testNameAndAttributesDecoding() throws {
        let fileAttrs = bytes(be32(0x0F), be32(0), be32(1234), be32(501), be32(20), be32(0o100644), be32(1_700_000_000), be32(1_700_000_100))
        let dirAttrs = bytes(be32(0x04), be32(0o040755))
        let extended = bytes(be32(0x8000_0001), be32(0), be32(5), be32(1), string("k"), string("v"))
        let body = bytes(
            [104], be32(8), be32(3),
            string("index.html"), string("-rw-r--r-- 1 u g 1234 Jan 1 index.html"), fileAttrs,
            string("assets"), string("drwxr-xr-x 2 u g 4096 Jan 1 assets"), dirAttrs,
            string("odd"), string("lrwx odd"), extended
        )
        guard case .name(let id, let entries) = try SFTPCodec.decode(packetBody(body)) else {
            return XCTFail("expected NAME")
        }
        XCTAssertEqual(id, 8)
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries[0].attributes, SFTPAttributes(size: 1234, uid: 501, gid: 20, permissions: 0o100644,
                                                             accessTime: 1_700_000_000, modificationTime: 1_700_000_100))
        XCTAssertEqual(SFTPRemoteSession.entry(for: entries[0]), RemoteEntry(name: "index.html", type: .file, size: 1234, mtime: 1_700_000_100))
        XCTAssertEqual(SFTPRemoteSession.entry(for: entries[1]).type, .dir)
        // No permission bits: the type comes from the long name.
        XCTAssertEqual(SFTPRemoteSession.entry(for: entries[2]), RemoteEntry(name: "odd", type: .link, size: 5, mtime: nil))

        let attrs: [UInt8] = bytes([105], be32(9), be32(0x01), be32(0), be32(42))
        XCTAssertEqual(try SFTPCodec.decode(packetBody(attrs)), .attrs(id: 9, attributes: SFTPAttributes(size: 42)))

        // A NAME count the packet cannot hold is rejected instead of allocating.
        XCTAssertThrowsError(try SFTPCodec.decode(packetBody(bytes([104], be32(1), be32(0xFFFF_FFFF)))))
    }

    func testAttributesRoundTrip() throws {
        let attributes = SFTPAttributes(size: 99, uid: 1, gid: 2, permissions: 0o644, accessTime: 3, modificationTime: 4)
        var buffer = ByteBufferAllocator().buffer(capacity: 64)
        attributes.write(to: &buffer)
        XCTAssertEqual(try SFTPAttributes.read(from: &buffer), attributes)
        XCTAssertEqual(buffer.readableBytes, 0)
    }

    func testStatusMapping() {
        XCTAssertEqual(SSHErrors.fromStatus(code: SFTPStatus.noSuchFile, message: "gone").code, .notFound)
        XCTAssertEqual(SSHErrors.fromStatus(code: SFTPStatus.permissionDenied, message: "").code, .permissionDenied)
        XCTAssertEqual(SSHErrors.fromStatus(code: SFTPStatus.failure, message: "x").code, .protocolError)
        XCTAssertNoThrow(try SFTPRemoteSession.expectOK(.status(id: 1, code: SFTPStatus.ok, message: "")))
        XCTAssertThrowsError(try SFTPRemoteSession.expectOK(.handle(id: 1, handle: [1])))
        XCTAssertEqual(try? SFTPRemoteSession.expectHandle(.handle(id: 1, handle: [7])), [7])
    }

    private func packetBody(_ bytes: [UInt8]) -> ByteBuffer {
        var buffer = ByteBufferAllocator().buffer(capacity: bytes.count)
        buffer.writeBytes(bytes)
        return buffer
    }
}
