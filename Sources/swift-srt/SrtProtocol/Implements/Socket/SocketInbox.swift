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
    /// Rejected without evicting earlier work: the queue count or byte budget
    /// is exhausted, or the payload exceeds the per-message limit.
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
    private struct State {
        var dataCount = 0
        var controlCount = 0
        var sendBytes = 0
        var tickPending = false
        var closing = false
        var finished = false
        var dropped = 0
    }
    private let state = Mutex(State())
    private let continuation: AsyncStream<SrtSocketEvent>.Continuation
    private let capacity: Int
    private let byteCapacity: Int
    private let maximumMessageSize: Int
    private let controlCapacity = 256

    // The stream itself is unbounded, but every insertion is admitted here.
    // At most capacity data events, 256 controls, one tick, one close and one
    // terminal event can exist. process() releases admission before execution.
    init(_ continuation: AsyncStream<SrtSocketEvent>.Continuation,
         capacity: Int = 4096, byteCapacity: Int = 8 << 20,
         maximumMessageSize: Int = 1 << 20) {
        self.continuation = continuation
        self.capacity = capacity
        self.byteCapacity = byteCapacity
        self.maximumMessageSize = maximumMessageSize
    }

    @discardableResult
    func yield(_ event: SrtSocketEvent) -> SrtSendResult {
        state.withLock { state in
            guard !state.finished else { return .closed }
            switch event {
            case .send(let payload):
                guard !state.closing else { return .closed }
                guard payload.count <= maximumMessageSize, state.dataCount < capacity,
                      payload.count <= byteCapacity - state.sendBytes else {
                    state.dropped += 1
                    return .overflowed
                }
                state.dataCount += 1
                state.sendBytes += payload.count
            case .packet(let packet):
                if packet.isData {
                    guard state.dataCount < capacity else { state.dropped += 1; return .overflowed }
                    state.dataCount += 1
                } else {
                    guard state.controlCount < controlCapacity else { state.dropped += 1; return .overflowed }
                    state.controlCount += 1
                }
            case .tick:
                guard !state.tickPending else { return .queued }
                state.tickPending = true
            case .close:
                guard !state.closing else { return .closed }
                state.closing = true
            case .closed:
                state.finished = true
            }
            if case .terminated = continuation.yield(event) { state.finished = true; return .closed }
            return .queued
        }
    }

    func processed(_ event: SrtSocketEvent) {
        state.withLock { state in
            switch event {
            case .send(let payload):
                state.dataCount = max(0, state.dataCount - 1)
                state.sendBytes = max(0, state.sendBytes - payload.count)
            case .packet(let packet):
                if packet.isData { state.dataCount = max(0, state.dataCount - 1) }
                else { state.controlCount = max(0, state.controlCount - 1) }
            case .tick: state.tickPending = false
            case .close, .closed: break
            }
        }
    }

    func close(_ reason: SrtCloseReason) {
        yield(.closed(reason))
        continuation.finish()
    }

    var droppedCount: Int { state.withLock { $0.dropped } }
}
