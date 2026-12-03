import Foundation
import NIOCore
import NIOPosix
import NIOSSH

/// Errors of the SSH / SFTP plumbing below; SSHErrors.map turns them into TransferError.
enum SFTPChannelError: Error, Equatable {
    /// The server refused the "sftp" subsystem request.
    case subsystemRefused
    /// The server speaks an SFTP version older than 3.
    case unsupportedVersion(UInt32)
    /// The connection or the SFTP channel closed.
    case closed
    /// The server sent bytes that are not valid SFTP.
    case malformed
    /// A reply of an unexpected type.
    case unexpectedReply
}

/// Holds the TCP channel once it exists, so a timeout can close it from outside.
final class ChannelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var channel: Channel?

    func set(_ channel: Channel) {
        lock.sync { self.channel = channel }
    }

    func close() {
        let channel = lock.sync { self.channel }
        channel?.close(promise: nil)
    }
}

/// Last handler of the SSH connection's pipeline: completes `authenticated` on success, fails it on any
/// error or disconnect before that, and closes the connection on errors.
final class SSHAuthenticationWatcher: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = Any

    private let authenticated: EventLoopPromise<Void>
    private var completed = false // event loop only

    init(authenticated: EventLoopPromise<Void>) {
        self.authenticated = authenticated
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent, !completed {
            completed = true
            authenticated.succeed(())
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if !completed {
            completed = true
            authenticated.fail(error)
        }
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !completed {
            completed = true
            authenticated.fail(SFTPChannelError.closed)
        }
        context.fireChannelInactive()
    }
}

/// An authenticated SSH connection (swift-nio-ssh with its built-in, CryptoKit-backed algorithms only).
final class SSHConnection: @unchecked Sendable {
    let channel: Channel

    private init(channel: Channel) {
        self.channel = channel
    }

    /// Connects, verifies the host key (through `hostKeyDelegate`) and signs in.
    /// The channel is put into `box` as soon as it exists, so the caller can close it on timeout.
    static func connect(
        host: String,
        port: Int,
        connectTimeout: TimeInterval,
        userAuthDelegate: NIOSSHClientUserAuthenticationDelegate,
        hostKeyDelegate: NIOSSHClientServerAuthenticationDelegate,
        box: ChannelBox
    ) async throws -> SSHConnection {
        let eventLoop = MultiThreadedEventLoopGroup.singleton.next()
        let authenticated = eventLoop.makePromise(of: Void.self)
        let watcher = SSHAuthenticationWatcher(authenticated: authenticated)
        let configuration = SSHClientConfiguration(userAuthDelegate: userAuthDelegate, serverAuthDelegate: hostKeyDelegate)

        let bootstrap = ClientBootstrap(group: eventLoop)
            .connectTimeout(.milliseconds(Int64(min(max(connectTimeout, 1), 600) * 1000)))
            .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
            .channelInitializer { channel in
                channel.pipeline.addHandlers([
                    NIOSSHHandler(role: .client(configuration), allocator: channel.allocator, inboundChildChannelInitializer: nil),
                    watcher
                ])
            }

        let channel = try await bootstrap.connect(host: host, port: port).get()
        box.set(channel)
        do {
            try await authenticated.futureResult.get()
        } catch {
            channel.close(promise: nil)
            throw error
        }
        return SSHConnection(channel: channel)
    }

    /// Opens a session channel, starts the "sftp" subsystem and exchanges INIT / VERSION.
    func openSFTP() async throws -> SFTPChannelClient {
        let eventLoop = channel.eventLoop
        let handler = SFTPChannelHandler(eventLoop: eventLoop)
        let childPromise = eventLoop.makePromise(of: Channel.self)
        let parent = channel

        let child: Channel = try await eventLoop.flatSubmit {
            parent.pipeline.handler(type: NIOSSHHandler.self).flatMap { sshHandler -> EventLoopFuture<Channel> in
                sshHandler.createChannel(childPromise, channelType: .session) { childChannel, _ in
                    childChannel.pipeline.addHandler(handler)
                }
                return childPromise.futureResult
            }
        }.get()

        do {
            let requested = eventLoop.makePromise(of: Void.self)
            child.triggerUserOutboundEvent(SSHChannelRequestEvent.SubsystemRequest(subsystem: "sftp", wantReply: true), promise: requested)
            try await requested.futureResult.get()
            try await handler.subsystemReady.futureResult.get()

            var initPacket = child.allocator.buffer(capacity: 16)
            SFTPCodec.encodeInit(into: &initPacket)
            try await child.writeAndFlush(initPacket).get()
            let version = try await handler.versionReceived.futureResult.get()
            guard version >= 3 else { throw SFTPChannelError.unsupportedVersion(version) }
        } catch {
            child.close(promise: nil)
            throw error
        }
        return SFTPChannelClient(channel: child, handler: handler)
    }

    func close() async {
        let closed = channel.eventLoop.makePromise(of: Void.self)
        channel.close(promise: closed)
        _ = try? await closed.futureResult.get()
    }
}

/// Pipeline handler of the SFTP session channel: frames SFTP packets and matches replies to requests.
/// All state is confined to the channel's event loop.
final class SFTPChannelHandler: ChannelDuplexHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = Never
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    let subsystemReady: EventLoopPromise<Void>
    let versionReceived: EventLoopPromise<UInt32>
    private var subsystemDone = false
    private var versionDone = false
    private var buffer = ByteBufferAllocator().buffer(capacity: 0)
    private var pending: [UInt32: EventLoopPromise<SFTPResponse>] = [:]
    private var isClosed = false

    init(eventLoop: EventLoop) {
        subsystemReady = eventLoop.makePromise(of: Void.self)
        versionReceived = eventLoop.makePromise(of: UInt32.self)
    }

    /// Registers the promise for a request id. Must be called on the event loop.
    func register(id: UInt32, promise: EventLoopPromise<SFTPResponse>) {
        if isClosed {
            promise.fail(SFTPChannelError.closed)
        } else {
            pending[id] = promise
        }
    }

    /// Fails one request (e.g. when writing it failed). Must be called on the event loop.
    func fail(id: UInt32, error: Error) {
        pending.removeValue(forKey: id)?.fail(error)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        // Extended data (stderr) is not part of the SFTP stream.
        guard message.type == .channel, case .byteBuffer(var bytes) = message.data else { return }
        buffer.writeBuffer(&bytes)
        do {
            while let packet = try SFTPCodec.nextPacket(from: &buffer) {
                dispatch(try SFTPCodec.decode(packet))
            }
            buffer.discardReadBytes()
        } catch {
            failAll(SFTPChannelError.malformed)
            context.close(promise: nil)
        }
    }

    private func dispatch(_ response: SFTPResponse) {
        if case .version(let version) = response {
            if !versionDone {
                versionDone = true
                versionReceived.succeed(version)
            }
            return
        }
        if let id = response.requestId, let promise = pending.removeValue(forKey: id) {
            promise.succeed(response)
        }
        // Replies to unknown ids are ignored.
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is ChannelSuccessEvent, !subsystemDone {
            subsystemDone = true
            subsystemReady.succeed(())
        } else if event is ChannelFailureEvent, !subsystemDone {
            subsystemDone = true
            subsystemReady.fail(SFTPChannelError.subsystemRefused)
        }
        context.fireUserInboundEventTriggered(event)
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let bytes = unwrapOutboundIn(data)
        context.write(wrapOutboundOut(SSHChannelData(type: .channel, data: .byteBuffer(bytes))), promise: promise)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        failAll(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        failAll(SFTPChannelError.closed)
        context.fireChannelInactive()
    }

    private func failAll(_ error: Error) {
        isClosed = true
        if !subsystemDone {
            subsystemDone = true
            subsystemReady.fail(error)
        }
        if !versionDone {
            versionDone = true
            versionReceived.fail(error)
        }
        let promises = pending.values
        pending.removeAll()
        for promise in promises { promise.fail(error) }
    }
}

/// Sends SFTP requests over the session channel; each call returns the matching reply.
final class SFTPChannelClient: @unchecked Sendable {
    let channel: Channel
    private let handler: SFTPChannelHandler
    private var nextId: UInt32 = 1 // event loop only

    init(channel: Channel, handler: SFTPChannelHandler) {
        self.channel = channel
        self.handler = handler
    }

    func send(_ request: SFTPRequest) -> EventLoopFuture<SFTPResponse> {
        let channel = self.channel
        return channel.eventLoop.flatSubmit { [self] in
            let id = nextId
            nextId &+= 1
            let promise = channel.eventLoop.makePromise(of: SFTPResponse.self)
            handler.register(id: id, promise: promise)
            var packet = channel.allocator.buffer(capacity: 64)
            SFTPCodec.encode(request, id: id, into: &packet)
            channel.writeAndFlush(packet).whenFailure { [handler] error in
                handler.fail(id: id, error: error)
            }
            return promise.futureResult
        }
    }

    func close() async {
        let closed = channel.eventLoop.makePromise(of: Void.self)
        channel.close(promise: closed)
        _ = try? await closed.futureResult.get()
    }
}
