//
//  SrtSocketOutbound.swift
//  swift-srt
//

import Foundation

/// The way into a socket for data to send. Sendable, so a capture thread can
/// hold it; each payload is queued as an event and packetized by whichever
/// task owns the socket, so the engine stays single-owner.
public struct SrtSocketOutbound: Sendable {

    private let inbox: SocketInbox

    init(inbox: SocketInbox) {
        self.inbox = inbox
    }

    /// Queues one payload. For MPEG-TS this is one or more whole 188 byte
    /// packets, at most the negotiated payload size per call.
    ///
    /// `.queued` admits the payload to the bounded inbox; subsequent protocol
    /// window or deadline drops are reported in socket statistics. `.overflowed`
    /// rejects this payload and preserves all previously accepted work.
    /// `.closed` means close has begun or the socket has ended.
    @discardableResult
    public func send(_ payload: Data) -> SrtSendResult {
        inbox.yield(.send(payload))
    }

    /// Closes the socket after everything queued before this has been sent.
    /// The peer is told with a SHUTDOWN.
    public func close() {
        inbox.yield(.close)
    }
}
