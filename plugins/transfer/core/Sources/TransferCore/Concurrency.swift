import Foundation

extension NSLock {
    /// Runs `body` while holding the lock.
    func sync<T>(_ body: () throws -> T) rethrows -> T {
        lock()
        defer { unlock() }
        return try body()
    }
}

/// A flag that can be claimed exactly once, from any thread.
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    /// Returns true for the first caller only.
    func claim() -> Bool {
        lock.sync {
            if claimed { return false }
            claimed = true
            return true
        }
    }
}

/// Races an async operation against a timer.
///
/// Unlike a task group, this returns as soon as the timer fires even when the operation ignores
/// cancellation (NIO futures do): `onTimeout` should then tear the connection down so the
/// abandoned operation finishes with an error in the background.
enum Deadline {
    static func run<T>(
        seconds: TimeInterval,
        message: String = "The server did not respond in time.",
        onTimeout: @escaping @Sendable () -> Void = {},
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let nanoseconds = UInt64(min(max(seconds, 0.001), 86_400) * 1_000_000_000)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            let once = OnceFlag()
            let timer = Task {
                do {
                    try await Task.sleep(nanoseconds: nanoseconds)
                } catch {
                    return // cancelled: the operation finished first
                }
                if once.claim() {
                    onTimeout()
                    continuation.resume(throwing: TransferError(.timeout, message))
                }
            }
            Task {
                do {
                    let value = try await operation()
                    timer.cancel()
                    if once.claim() { continuation.resume(returning: value) }
                } catch {
                    timer.cancel()
                    if once.claim() { continuation.resume(throwing: error) }
                }
            }
        }
    }
}

/// Runs async operations one at a time, in the order they were submitted.
/// (An actor alone is not enough: actor methods interleave at every `await`.)
actor SerialRunner {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func run<T>(_ body: @Sendable () async throws -> T) async throws -> T {
        await acquire()
        defer { release() }
        return try await body()
    }

    private func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            waiters.append(continuation)
        }
    }

    private func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            // Hand the slot directly to the next waiter; `busy` stays true.
            waiters.removeFirst().resume()
        }
    }
}

/// Helpers for remote paths (always "/"-separated).
enum RemotePath {
    /// The directories to create, outermost first: "/a/b/c" → ["/a", "/a/b", "/a/b/c"], "a/b" → ["a", "a/b"].
    /// Repeated and trailing slashes are ignored; "." segments are dropped.
    static func prefixes(_ path: String) -> [String] {
        let absolute = path.hasPrefix("/")
        let segments = path.split(separator: "/").map(String.init).filter { $0 != "." }
        var result: [String] = []
        var current: String? = absolute ? "" : nil
        for segment in segments {
            let next = current.map { $0 + "/" + segment } ?? segment
            result.append(next)
            current = next
        }
        return result
    }

    /// Paths reach FTP as part of a command line and SFTP as a C string on the server, so line breaks
    /// and NUL bytes are refused everywhere (they would allow command injection over FTP).
    /// (Checked on Unicode scalars: "\r\n" is a single Character in Swift.)
    static func validate(_ path: String) throws {
        guard !path.isEmpty else { throw TransferError.invalidArgument("The path is empty.") }
        guard !path.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) else {
            throw TransferError.invalidArgument("The path contains a line break or NUL character.")
        }
    }
}
