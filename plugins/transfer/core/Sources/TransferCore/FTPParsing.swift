import Foundation

/// One FTP server reply (RFC 959 section 4.2), possibly spanning several lines.
public struct FTPReply: Equatable, Sendable {
    public let code: Int
    /// Raw lines without line terminators.
    public let lines: [String]

    public init(code: Int, lines: [String]) {
        self.code = code
        self.lines = lines
    }

    /// All lines joined with "\n".
    public var text: String { lines.joined(separator: "\n") }

    /// The reply text without the leading "123-" / "123 " markers, suitable for error messages.
    public var message: String {
        let prefix = String(code)
        let stripped = lines.map { line -> String in
            let text = line.hasPrefix(prefix) && line.count >= 4 ? String(line.dropFirst(4)) : line
            return text.trimmingCharacters(in: .whitespaces)
        }
        return stripped.filter { !$0.isEmpty }.joined(separator: " ")
    }

    var isPreliminary: Bool { (100 ..< 200).contains(code) }
    var isSuccess: Bool { (200 ..< 300).contains(code) }
    var isIntermediate: Bool { (300 ..< 400).contains(code) }
}

/// Splits the control connection's byte stream into replies.
///
/// A multi-line reply starts with "123-" and ends with a line starting with "123 " (same code). Lines in
/// between may contain anything, including other numbers. Both CRLF and bare LF are accepted.
public struct FTPReplyParser {
    private var buffer: [UInt8] = []
    private var pendingCode: Int?
    private var pendingLines: [String] = []

    public init() {}

    public mutating func feed(_ data: Data) -> [FTPReply] {
        buffer.append(contentsOf: data)
        var replies: [FTPReply] = []
        while let line = nextLine() {
            if let reply = consume(line) { replies.append(reply) }
        }
        return replies
    }

    private mutating func nextLine() -> String? {
        guard let newline = buffer.firstIndex(of: 0x0A) else { return nil }
        var lineBytes = Array(buffer[..<newline])
        buffer.removeSubrange(...newline)
        if lineBytes.last == 0x0D { lineBytes.removeLast() }
        // Servers send UTF-8 or a legacy 8-bit encoding; Latin-1 never fails.
        return String(bytes: lineBytes, encoding: .utf8) ?? String(bytes: lineBytes, encoding: .isoLatin1) ?? ""
    }

    private mutating func consume(_ line: String) -> FTPReply? {
        if let code = pendingCode {
            pendingLines.append(line)
            if Self.code(of: line) == code, Self.separator(of: line) != "-" {
                let reply = FTPReply(code: code, lines: pendingLines)
                pendingCode = nil
                pendingLines = []
                return reply
            }
            return nil
        }
        guard let code = Self.code(of: line) else { return nil } // stray text outside a reply
        if Self.separator(of: line) == "-" {
            pendingCode = code
            pendingLines = [line]
            return nil
        }
        return FTPReply(code: code, lines: [line])
    }

    /// The three-digit code at the start of the line, if any.
    static func code(of line: String) -> Int? {
        let digits = line.prefix(3)
        guard digits.count == 3, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        if line.count > 3 {
            let fourth = line[line.index(line.startIndex, offsetBy: 3)]
            guard fourth == " " || fourth == "-" else { return nil }
        }
        return Int(digits)
    }

    private static func separator(of line: String) -> Character? {
        guard line.count > 3 else { return nil }
        return line[line.index(line.startIndex, offsetBy: 3)]
    }
}

/// Passive mode replies.
public enum FTPPassive {
    /// Port from a 229 reply: "229 Entering Extended Passive Mode (|||6446|)" (RFC 2428).
    public static func parseEPSV(_ text: String) -> Int? {
        guard let open = text.firstIndex(of: "("),
              let close = text[open...].firstIndex(of: ")") else { return nil }
        let inner = text[text.index(after: open) ..< close]
        guard let delimiter = inner.first, inner.count >= 5 else { return nil }
        let fields = inner.split(separator: delimiter, omittingEmptySubsequences: false)
        guard fields.count == 5, let port = Int(fields[3]), (1 ... 65535).contains(port) else { return nil }
        return port
    }

    /// Host and port from a 227 reply: "227 Entering Passive Mode (h1,h2,h3,h4,p1,p2)".
    /// The parentheses are optional (some servers omit them).
    public static func parsePASV(_ text: String) -> (host: String, port: Int)? {
        let numbers = text.split(whereSeparator: { !$0.isASCII || !($0.isNumber || $0 == ",") })
        for candidate in numbers {
            let parts = candidate.split(separator: ",", omittingEmptySubsequences: false)
            guard parts.count == 6 else { continue }
            let values = parts.compactMap { Int($0) }
            guard values.count == 6, values.allSatisfy({ (0 ... 255).contains($0) }) else { continue }
            let port = values[4] * 256 + values[5]
            guard port > 0 else { continue }
            return ("\(values[0]).\(values[1]).\(values[2]).\(values[3])", port)
        }
        return nil
    }

    /// The host to open the data connection to. Servers behind NAT often announce their private address
    /// in the PASV reply; that address is unreachable from outside, so the control connection's host is
    /// used instead whenever the announced address is private, loopback, link-local or otherwise unroutable.
    public static func dataHost(announced: String, controlHost: String) -> String {
        isUnroutableIPv4(announced) ? controlHost : announced
    }

    public static func isUnroutableIPv4(_ address: String) -> Bool {
        let octets = address.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0 ... 255).contains($0) }) else { return true }
        switch (octets[0], octets[1]) {
        case (0, _), (10, _), (127, _): return true
        case (100, 64 ... 127): return true // carrier-grade NAT
        case (169, 254): return true
        case (172, 16 ... 31): return true
        case (192, 168): return true
        case (224 ... 255, _): return true // multicast and reserved
        default: return false
        }
    }
}

/// Directory listings.
public enum FTPListing {
    /// MLSD lines (RFC 3659): "type=file;size=1234;modify=20240101120000; name".
    /// "cdir" / "pdir" entries ("." and "..") are skipped.
    public static func parseMLSD(_ text: String) -> [RemoteEntry] {
        var entries: [RemoteEntry] = []
        for rawLine in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
            let line = String(rawLine)
            guard let space = line.firstIndex(of: " ") else { continue }
            let name = String(line[line.index(after: space)...])
            guard !name.isEmpty, name != ".", name != ".." else { continue }
            var facts: [String: String] = [:]
            for fact in line[..<space].split(separator: ";") {
                guard let equals = fact.firstIndex(of: "=") else { continue }
                facts[fact[..<equals].lowercased()] = String(fact[fact.index(after: equals)...])
            }
            let type = (facts["type"] ?? "").lowercased()
            if type == "cdir" || type == "pdir" { continue }
            let kind: RemoteEntry.Kind
            if type == "file" {
                kind = .file
            } else if type == "dir" {
                kind = .dir
            } else if type.contains("slink") || type.contains("symlink") {
                kind = .link
            } else {
                kind = .other
            }
            let size = UInt64(facts["size"] ?? facts["sizd"] ?? "") ?? 0
            entries.append(RemoteEntry(name: name, type: kind, size: size, mtime: facts["modify"].flatMap(parseMLSDTime)))
        }
        return entries
    }

    /// "YYYYMMDDHHMMSS[.sss]" in UTC → seconds since 1970.
    static func parseMLSDTime(_ value: String) -> Int64? {
        let digits = value.prefix(14)
        guard digits.count == 14, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        func field(_ start: Int, _ length: Int) -> Int? {
            let from = digits.index(digits.startIndex, offsetBy: start)
            return Int(digits[from ..< digits.index(from, offsetBy: length)])
        }
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(identifier: "UTC")
        components.year = field(0, 4)
        components.month = field(4, 2)
        components.day = field(6, 2)
        components.hour = field(8, 2)
        components.minute = field(10, 2)
        components.second = field(12, 2)
        guard let date = components.date else { return nil }
        return Int64(date.timeIntervalSince1970)
    }

    private static let months: Set<String> = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    /// LIST output: Unix "ls -l" style, with a fallback for Windows/IIS style. Unparseable lines are skipped.
    /// Times are not reported (LIST times are local to the server and imprecise).
    public static func parseLIST(_ text: String) -> [RemoteEntry] {
        var entries: [RemoteEntry] = []
        for rawLine in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }) {
            let line = String(rawLine)
            if let entry = parseUnixLine(line) ?? parseDOSLine(line) {
                if entry.name != "." && entry.name != ".." { entries.append(entry) }
            }
        }
        return entries
    }

    /// "drwxr-xr-x 2 user group 4096 Jan  1 12:00 name" (the group column is optional).
    static func parseUnixLine(_ line: String) -> RemoteEntry? {
        // Tokens with their end positions, so the name keeps its inner spaces.
        var tokens: [(text: Substring, end: String.Index)] = []
        var index = line.startIndex
        while index < line.endIndex {
            while index < line.endIndex, line[index] == " " || line[index] == "\t" { index = line.index(after: index) }
            guard index < line.endIndex else { break }
            let start = index
            while index < line.endIndex, line[index] != " ", line[index] != "\t" { index = line.index(after: index) }
            tokens.append((line[start ..< index], index))
        }
        guard tokens.count >= 6, let typeChar = tokens[0].text.first, "-dlbcps".contains(typeChar) else { return nil }
        // Find "<size> <month> <day> <time|year>" followed by the name.
        for i in 2 ..< tokens.count - 3 {
            let month = tokens[i].text.lowercased()
            guard months.contains(month),
                  let day = Int(tokens[i + 1].text), (1 ... 31).contains(day),
                  isTimeOrYear(tokens[i + 2].text),
                  let size = UInt64(tokens[i - 1].text) else { continue }
            var name = String(line[tokens[i + 2].end...])
            name = String(name.drop(while: { $0 == " " || $0 == "\t" }))
            let kind: RemoteEntry.Kind
            switch typeChar {
            case "d": kind = .dir
            case "-": kind = .file
            case "l":
                kind = .link
                if let arrow = name.range(of: " -> ") { name = String(name[..<arrow.lowerBound]) }
            default: kind = .other
            }
            guard !name.isEmpty else { return nil }
            return RemoteEntry(name: name, type: kind, size: size, mtime: nil)
        }
        return nil
    }

    private static func isTimeOrYear(_ token: Substring) -> Bool {
        if token.count == 4, token.allSatisfy({ $0.isASCII && $0.isNumber }) { return true }
        let parts = token.split(separator: ":")
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty && $0.count <= 2 && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }
    }

    /// "01-15-24  12:00PM       <DIR>          name" or "01-15-24  12:00PM  1234 name".
    static func parseDOSLine(_ line: String) -> RemoteEntry? {
        let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
        guard parts.count == 4,
              parts[0].count >= 8, parts[0].contains("-"), parts[0].allSatisfy({ $0.isNumber || $0 == "-" }),
              parts[1].contains(":") else { return nil }
        let name = String(parts[3]).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        if parts[2].uppercased() == "<DIR>" {
            return RemoteEntry(name: name, type: .dir, size: 0, mtime: nil)
        }
        guard let size = UInt64(parts[2]) else { return nil }
        return RemoteEntry(name: name, type: .file, size: size, mtime: nil)
    }

    /// The path in a 257 reply: `257 "/home/user" is the current directory` (embedded quotes are doubled).
    static func parsePWD(_ text: String) -> String? {
        guard let open = text.firstIndex(of: "\"") else { return nil }
        var result = ""
        var index = text.index(after: open)
        while index < text.endIndex {
            let character = text[index]
            if character == "\"" {
                let next = text.index(after: index)
                if next < text.endIndex, text[next] == "\"" {
                    result.append("\"")
                    index = text.index(after: next)
                    continue
                }
                return result
            }
            result.append(character)
            index = text.index(after: index)
        }
        return nil
    }

    /// Feature names from a multi-line 211 FEAT reply, upper-cased ("MLSD", "EPSV", "UTF8", …).
    static func parseFeatures(_ reply: FTPReply) -> Set<String> {
        guard reply.code == 211 else { return [] }
        var features = Set<String>()
        for line in reply.lines.dropFirst() where line.hasPrefix(" ") {
            if let name = line.trimmingCharacters(in: .whitespaces).split(separator: " ").first {
                features.insert(name.uppercased())
            }
        }
        return features
    }
}
