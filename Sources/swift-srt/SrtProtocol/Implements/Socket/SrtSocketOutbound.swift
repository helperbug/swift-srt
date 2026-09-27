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
    /// `.overflowed` means the socket's owner is not keeping up: the payload
    /// was queued and the oldest event waiting was let go. `.closed` means the
    /// socket is gone and nothing will be sent.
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
