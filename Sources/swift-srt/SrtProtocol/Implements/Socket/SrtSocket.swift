//
//  SrtSocket.swift
//  swift-srt
//
//  One SRT socket, owned by whoever it was handed to. The connection routes raw
//  packets into `events`; the owner pulls them on a task of its choosing and
//  calls `process`, which runs the protocol engine -- ACKs, retransmissions,
//  keep-alives -- and hands back payload. The library spawns no task for this.
//

import Foundation
import Network

/// Deliberately not Sendable: it is transferred to exactly one owner --
/// returned by `connect` or `rendezvous`, or handed to a listener's
/// `onSocket` -- and the compiler holds it to that.
///
/// Nothing moves unless the owner drives the socket, in one of three ways:
///
/// - `for await payload in socket.payloads` to receive;
/// - `await socket.run()` for a socket that only sends;
/// - `for await event in socket.events { socket.process(event) }`, which
///   also leaves room to read `statistics` between events.
///
/// Use one of them, once: the socket has a single stream of events.
public final class SrtSocket {

    public let socketId: UInt32
    public let peerSocketId: UInt32
    public let streamId: String?
    public let header: UdpHeader

    /// Packets addressed to this socket in arrival order, interleaved with the
    /// connection's 10 ms ticks and with payloads queued through `outbound`.
    public let events: AsyncStream<SrtSocketEvent>

    /// Hand this to whatever produces data; it is safe to use from any thread.
    public let outbound: SrtSocketOutbound

    /// This end of the socket and the peer's, the same way round whichever
    /// side called.
    public var localEndpoint: NWEndpoint { header.local }
    public var remoteEndpoint: NWEndpoint { header.remote }

    /// Why the socket closed, once its last event has been processed.
    public private(set) var closeReason: SrtCloseReason?

    private var drainingClose = false
    private let engine: SrtSocketContext
    private let inbox: SocketInbox

    /// The connection's clock, the one its packets are stamped from.
    private let clock: SrtClock
    private let send: @Sendable (SrtPacket, Data) -> Void
    private let closeSocket: @Sendable () -> Void

    init(engine: SrtSocketContext,
         clock: SrtClock,
         header: UdpHeader,
         events: AsyncStream<SrtSocketEvent>,
         inbox: SocketInbox,
         send: @escaping @Sendable (SrtPacket, Data) -> Void,
         close: @escaping @Sendable () -> Void) {

        self.engine = engine
        self.clock = clock
        self.inbox = inbox
        self.outbound = SrtSocketOutbound(inbox: inbox)
        self.socketId = engine.socketId
        self.peerSocketId = engine.peerSocketId
        self.streamId = engine.streamId
        self.header = header
        self.events = events
        self.send = send
        self.closeSocket = close
    }

    /// Runs one event through the protocol engine and returns whatever became
    /// deliverable: zero or more payloads, in order, once their time has come.
    ///
    /// The clock is read here, once, and the engine uses that reading for
    /// the whole event. An event waits in the stream for as long as the
    /// owner is busy, so its time is the time it is processed.
    public func process(_ event: SrtSocketEvent) -> [SrtFrame] {
        inbox.processed(event)
        switch event {
        case .closed(let reason):
            /// A reason the engine found first is the one that matters.
            if closeReason == nil { closeReason = reason }
            return []
        case .close:
            if engine.hasPendingOutput { drainingClose = true }
            else { close() }
            return []
        default:
            break
        }

        var frames: [SrtFrame] = []
        engine.handle(event: event, now: clock.now, header: header, send: send) { frames.append($0) }

        if drainingClose, !engine.hasPendingOutput { close() }

        /// The engine can find the socket unusable -- a sequence jump past
        /// its whole buffer -- and then it is closed like any other.
        if closeReason == nil, let reason = engine.closeReason {
            closeReason = reason
            close()
        }
        return frames
    }

    /// Closes the socket: the peer is told with a SHUTDOWN, the event
    /// stream ends with `.closed(.localClose)`, and the flow under it is let
    /// go once it carries no socket. Closing twice does nothing more.
    public func close() {
        closeSocket()
    }

    /// Only meaningful from the task that calls `process`.
    public var statistics: SrtSocketStatistics {
        var statistics = engine.statistics
        statistics.inboxDropped = inbox.droppedCount
        return statistics
    }

    /// The payloads the peer sent, in order and at their time, as the socket
    /// runs. The sequence ends when the socket closes; `closeReason` says why.
    public var payloads: Payloads { Payloads(socket: self) }

    /// Runs the socket until it closes, discarding anything received: for a
    /// socket that only sends through `outbound`.
    public func run(isolation: isolated (any Actor)? = #isolation) async {
        var events = events.makeAsyncIterator()
        while let event = await events.next(isolation: isolation) {
            _ = process(event)
        }
    }

    public struct Payloads: AsyncSequence {
        public typealias Element = Data
        public typealias Failure = Never

        let socket: SrtSocket

        public func makeAsyncIterator() -> Iterator {
            Iterator(socket: socket, events: socket.events.makeAsyncIterator())
        }

        public struct Iterator: AsyncIteratorProtocol {
            let socket: SrtSocket
            var events: AsyncStream<SrtSocketEvent>.Iterator
            /// What the last event released that has not been returned yet.
            var ready: [Data] = []
            var next = 0

            public mutating func next(isolation actor: isolated (any Actor)?) async -> Data? {
                while next == ready.count {
                    guard let event = await events.next(isolation: actor) else { return nil }
                    ready = socket.process(event).map(\.payload)
                    next = 0
                }
                defer { next += 1 }
                return ready[next]
            }

            public mutating func next() async -> Data? {
                await next(isolation: nil)
            }
        }
    }
}

/// What the connection keeps for routing: just the way in. Sendable, so the
/// router can hold it after the handle itself has been handed off.
struct SocketRoute: Sendable {
    let peerSocketId: UInt32
    /// Our clock when something last arrived for this socket, for the peer
    /// idle timeout.
    var lastHeard: UInt32
    /// The peer's initial sequence number and the answer that completed the
    /// handshake, so a repeat of the handshake can be recognised and answered.
    let peerInitialSequence: UInt32
    let handshakeReply: HandshakeReply?
    let inbox: SocketInbox

    func close(_ reason: SrtCloseReason) { inbox.close(reason) }
}

/// A handshake packet kept to send again: its header and its body.
struct HandshakeReply: Sendable {
    let header: SrtPacket
    let body: Data
}
