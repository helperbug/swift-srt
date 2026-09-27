//
//  SocketInbox.swift
//  swift-srt
//
//  The way into one socket's event stream, shared by the router, the ticker
//  and the socket's outbound. It says what became of each event, and counts
//  the ones the stream had to drop because its owner fell behind.
//

import Foundation
import Network
import Synchronization

/// What became of a payload handed to `SrtSocketOutbound.send`.
public enum SrtSendResult: Sendable, Equatable {
    /// Queued for the socket's owner to packetize and send.
    case queued
    /// Queued, but the socket's stream was full and let its oldest event go:
    /// the owner is not keeping up with what arrives.
    case overflowed
    /// The socket is closed; nothing was sent.
    case closed
}

/// Why a socket's event stream ended. It is the stream's last event, and
/// `SrtSocket.closeReason` keeps it once processed.
public enum SrtCloseReason: Sendable, Equatable {
    /// The peer sent SHUTDOWN.
    case peerShutdown
    /// Nothing arrived from the peer for the peer idle timeout, five
    /// seconds by default as libsrt's SRTO_PEERIDLETIMEO.
    case peerIdleTimeout
    /// Closed from this side.
    case localClose
    /// The UDP flow underneath failed.
    case transportFailed(NWError)
    /// The peer's sequence numbers jumped past the whole receive buffer while
    /// it held nothing, which libsrt treats as the point of no return.
    case sequenceDiscrepancy
}

final class SocketInbox: Sendable {

    private let continuation: AsyncStream<SrtSocketEvent>.Continuation
    private let dropped = Atomic<Int>(0)

    init(_ continuation: AsyncStream<SrtSocketEvent>.Continuation) {
        self.continuation = continuation
    }

    @discardableResult
    func yield(_ event: SrtSocketEvent) -> SrtSendResult {
        switch continuation.yield(event) {
        case .enqueued:
            return .queued
        case .dropped:
            dropped.wrappingAdd(1, ordering: .relaxed)
            return .overflowed
        case .terminated:
            return .closed
        @unknown default:
            return .closed
        }
    }

    /// Ends the stream with its reason as the last event.
    func close(_ reason: SrtCloseReason) {
        continuation.yield(.closed(reason))
        continuation.finish()
    }

    /// Events the stream let go of because it was full.
    var droppedCount: Int { dropped.load(ordering: .relaxed) }
}
