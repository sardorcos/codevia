import Foundation
import XCTest
@testable import TransferCore

final class FTPReplyParserTests: XCTestCase {
    func testSingleLineReplies() {
        var parser = FTPReplyParser()
        let replies = parser.feed(Data("220 Welcome\r\n331 Password required\r\n".utf8))
        XCTAssertEqual(replies.map(\.code), [220, 331])
        XCTAssertEqual(replies[0].message, "Welcome")
    }

    func testMultiLineReplyWithEmbeddedCodes() {
        var parser = FTPReplyParser()
        let text = "211-Features:\r\n MLSD\r\n EPSV\r\n UTF8\r\n211-not the end\r\n123 also not the end\r\n211 End\r\n200 next\r\n"
        let replies = parser.feed(Data(text.utf8))
        XCTAssertEqual(replies.count, 2)
        XCTAssertEqual(replies[0].code, 211)
        XCTAssertEqual(replies[0].lines.count, 7)
        XCTAssertEqual(FTPListing.parseFeatures(replies[0]), ["MLSD", "EPSV", "UTF8"])
        XCTAssertEqual(replies[1].code, 200)
    }

    func testRepliesSplitAcrossReadsAndBareLF() {
        var parser = FTPReplyParser()
        XCTAssertTrue(parser.feed(Data("230-Hello\n line".utf8)).isEmpty)
        XCTAssertTrue(parser.feed(Data(" two\n230".utf8)).isEmpty)
        let replies = parser.feed(Data(" Logged in\n".utf8))
        XCTAssertEqual(replies, [FTPReply(code: 230, lines: ["230-Hello", " line two", "230 Logged in"])])
        XCTAssertEqual(replies[0].message, "Hello line two Logged in")
    }

    func testCodeOnlyLineAndGarbage() {
        var parser = FTPReplyParser()
        let replies = parser.feed(Data("garbage line\r\n220\r\n2200 nope\r\n".utf8))
        XCTAssertEqual(replies.map(\.code), [220])
    }

    func testLatin1Fallback() {
        var parser = FTPReplyParser()
        let replies = parser.feed(Data([0x32, 0x35, 0x37, 0x20, 0x22, 0x2F, 0xE9, 0x22, 0x0D, 0x0A])) // 257 "/é" in Latin-1
        XCTAssertEqual(replies.first?.code, 257)
        XCTAssertEqual(replies.first.flatMap { FTPListing.parsePWD($0.text) }, "/é")
    }
}

final class FTPPassiveTests: XCTestCase {
    func testEPSV() {
        XCTAssertEqual(FTPPassive.parseEPSV("229 Entering Extended Passive Mode (|||6446|)"), 6446)
        XCTAssertEqual(FTPPassive.parseEPSV("229 EPSV ok (!!!50000!)."), 50000)
        XCTAssertNil(FTPPassive.parseEPSV("229 Entering Extended Passive Mode"))
        XCTAssertNil(FTPPassive.parseEPSV("229 (|||0|)"))
        XCTAssertNil(FTPPassive.parseEPSV("229 (|||70000|)"))
    }

    func testPASV() {
        let reply = FTPPassive.parsePASV("227 Entering Passive Mode (203,0,113,9,195,80).")
        XCTAssertEqual(reply?.host, "203.0.113.9")
        XCTAssertEqual(reply?.port, 195 * 256 + 80)
        let bare = FTPPassive.parsePASV("227 =10,1,2,3,4,1")
        XCTAssertEqual(bare?.host, "10.1.2.3")
        XCTAssertEqual(bare?.port, 1025)
        XCTAssertNil(FTPPassive.parsePASV("227 Entering Passive Mode (1,2,3,4,5)"))
        XCTAssertNil(FTPPassive.parsePASV("227 (300,1,1,1,1,1)"))
    }

    func testPrivateAddressFallsBackToControlHost() {
        let control = "ftp.example.com"
        for address in ["10.0.0.5", "192.168.1.20", "172.16.0.1", "172.31.255.255", "127.0.0.1", "0.0.0.0", "169.254.3.4", "100.64.0.1"] {
            XCTAssertEqual(FTPPassive.dataHost(announced: address, controlHost: control), control, address)
        }
        for address in ["203.0.113.9", "172.32.0.1", "8.8.8.8", "100.128.0.1"] {
            XCTAssertEqual(FTPPassive.dataHost(announced: address, controlHost: control), address, address)
        }
        XCTAssertTrue(FTPPassive.isUnroutableIPv4("not an address"))
    }
}

final class FTPListingTests: XCTestCase {
    func testMLSD() {
        let text = """
        type=cdir;modify=20240101120000; .
        type=pdir;modify=20240101120000; ..
        type=file;size=1234;modify=20240102030405.123;perm=r; index file.html\r
        Type=dir;Modify=20231231235959; assets
        type=OS.unix=slink:/target;size=7; link
        type=file;sizd=12; weird
        """
        let entries = FTPListing.parseMLSD(text)
        XCTAssertEqual(entries.map(\.name), ["index file.html", "assets", "link", "weird"])
        XCTAssertEqual(entries[0], RemoteEntry(name: "index file.html", type: .file, size: 1234, mtime: 1_704_164_645))
        XCTAssertEqual(entries[1].type, .dir)
        XCTAssertEqual(entries[1].mtime, 1_704_067_199)
        XCTAssertEqual(entries[2].type, .link)
        XCTAssertEqual(entries[3].size, 12)
    }

    func testUnixLIST() {
        let text = """
        total 12
        drwxr-xr-x    2 user     group        4096 Jan  1 12:00 assets
        -rw-r--r--    1 user     group        1234 Mar 15  2023 my page.html
        lrwxrwxrwx    1 user     group          11 Feb 29 08:15 latest -> releases/v2
        -rw-r--r--    1 1001     1001            0 Dec 31 23:59 empty.txt
        -rw-r--r--   1 owner 5000000000 Jul  4 10:00 big.bin
        drwxr-xr-x    2 user     group        4096 Jan  1 12:00 .
        not a listing line
        """
        let entries = FTPListing.parseLIST(text)
        XCTAssertEqual(entries.map(\.name), ["assets", "my page.html", "latest", "empty.txt", "big.bin"])
        XCTAssertEqual(entries[0].type, .dir)
        XCTAssertEqual(entries[1], RemoteEntry(name: "my page.html", type: .file, size: 1234, mtime: nil))
        XCTAssertEqual(entries[2].type, .link)
        XCTAssertEqual(entries[3].size, 0)
        XCTAssertEqual(entries[4].size, 5_000_000_000)
    }

    func testDOSLIST() {
        let text = "01-15-24  12:00PM       <DIR>          My Folder\r\n01-15-24  09:03AM                 2048 site.css\r\n"
        let entries = FTPListing.parseLIST(text)
        XCTAssertEqual(entries, [
            RemoteEntry(name: "My Folder", type: .dir, size: 0, mtime: nil),
            RemoteEntry(name: "site.css", type: .file, size: 2048, mtime: nil)
        ])
    }

    func testPWD() {
        XCTAssertEqual(FTPListing.parsePWD("257 \"/home/user\" is the current directory"), "/home/user")
        XCTAssertEqual(FTPListing.parsePWD("257 \"/a \"\"quoted\"\" dir\" created"), "/a \"quoted\" dir")
        XCTAssertNil(FTPListing.parsePWD("257 no quotes"))
    }
}

final class PathAndInputTests: XCTestCase {
    func testPrefixes() {
        XCTAssertEqual(RemotePath.prefixes("/a/b/c"), ["/a", "/a/b", "/a/b/c"])
        XCTAssertEqual(RemotePath.prefixes("a//b/"), ["a", "a/b"])
        XCTAssertEqual(RemotePath.prefixes("./www/./site"), ["www", "www/site"])
        XCTAssertEqual(RemotePath.prefixes("/"), [])
    }

    func testPathValidationBlocksCommandInjection() {
        XCTAssertNoThrow(try RemotePath.validate("public_html/über café.html"))
        for bad in ["", "a\r\nDELE b", "a\nb", "a\rb", "a\u{0}b"] {
            XCTAssertThrowsError(try RemotePath.validate(bad)) { error in
                XCTAssertEqual((error as? TransferError)?.code, .protocolError)
            }
        }
    }

    func testHostValidation() {
        XCTAssertNoThrow(try TransferService.validate(host: "example.com", port: 22))
        XCTAssertNoThrow(try TransferService.validate(host: "::1", port: 990))
        XCTAssertThrowsError(try TransferService.validate(host: " example.com", port: 22))
        XCTAssertThrowsError(try TransferService.validate(host: "example.com/x", port: 22))
        XCTAssertThrowsError(try TransferService.validate(host: "example.com", port: 0))
        XCTAssertThrowsError(try TransferService.validate(host: "example.com", port: 70000))
    }

    func testTimeouts() {
        XCTAssertEqual(TransferDefaults.timeout(fromMilliseconds: nil), 30)
        XCTAssertEqual(TransferDefaults.timeout(fromMilliseconds: 5000), 5)
        XCTAssertEqual(TransferDefaults.timeout(fromMilliseconds: 10), 1)
        XCTAssertEqual(TransferDefaults.timeout(fromMilliseconds: 1e12), 600)
        XCTAssertEqual(TransferDefaults.timeout(fromMilliseconds: -1), 30)
    }

    func testHTTPOnlyAllowsHTTPS() {
        for url in ["http://example.com", "ftp://example.com", "file:///etc/passwd", "https://", "not a url"] {
            XCTAssertThrowsError(try HTTPClient.makeRequest(HTTPRequestOptions(url: url, method: "GET"))) { error in
                XCTAssertEqual((error as? TransferError)?.code, .protocolError, url)
            }
        }
        XCTAssertThrowsError(try HTTPClient.makeRequest(HTTPRequestOptions(url: "https://example.com", method: "TRACE")))
        let request = try? HTTPClient.makeRequest(HTTPRequestOptions(url: "https://api.netlify.com/api/v1/sites", method: "post",
                                                                     headers: ["Authorization": "Bearer x"], body: Data([0, 1, 2])))
        XCTAssertEqual(request?.httpMethod, "POST")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "authorization"), "Bearer x")
        XCTAssertEqual(request?.httpBody, Data([0, 1, 2]))
    }

    func testServerTextIsSanitised() {
        XCTAssertEqual(TransferError.serverText("bad\u{7}bell\ttab"), "bad bell tab")
        XCTAssertEqual(TransferError.serverText(String(repeating: "x", count: 500)).count, 200)
    }

    func testNoSessionAndSerialRunner() async throws {
        let service = TransferService()
        do {
            _ = try await service.list(sessionId: "missing", path: "/")
            XCTFail("expected NO_SESSION")
        } catch let error as TransferError {
            XCTAssertEqual(error.code, .noSession)
        }
        await service.disconnect(sessionId: "missing") // idempotent

        let runner = SerialRunner()
        let log = Log()
        await withTaskGroup(of: Void.self) { group in
            for index in 0 ..< 5 {
                group.addTask {
                    _ = try? await runner.run {
                        await log.append("start \(index)")
                        try await Task.sleep(nanoseconds: 2_000_000)
                        await log.append("end \(index)")
                    }
                }
            }
        }
        let entries = await log.entries
        XCTAssertEqual(entries.count, 10)
        for pair in stride(from: 0, to: entries.count, by: 2) {
            // Each operation finishes before the next one starts.
            XCTAssertEqual(entries[pair].replacingOccurrences(of: "start", with: "end"), entries[pair + 1])
        }
    }

    func testDeadlineReturnsWhileOperationHangs() async {
        let started = Date()
        do {
            _ = try await Deadline.run(seconds: 0.2) {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return 1
            }
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual((error as? TransferError)?.code, .timeout)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }
}

private actor Log {
    var entries: [String] = []
    func append(_ entry: String) { entries.append(entry) }
}
