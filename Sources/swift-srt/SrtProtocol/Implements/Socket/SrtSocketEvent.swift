//
//  SrtSocketEvent.swift
//  swift-srt
//

import Foundation

/// What a socket's owner pulls from its stream: packets from the wire, and
/// ticks from the connection's timer so time-driven work (ACKs, NAKs, TSBPD
/// release, too-late drops) happens even when nothing is arriving.
public enum SrtSocketEvent: Sendable {
    case packet(SrtPacket)
    /// The connection's timer fired. It carries no time: the time of an
    /// event is read when the event is processed, not when it was queued.
    case tick
    /// Application payload to packetize and send.
    case send(Data)
    /// Close the socket once the events before it have been handled, so what
    /// was queued to send goes first. `SrtSocketOutbound.close` queues it.
    case close
    /// The socket is closed, and why. Always the last event.
    case closed(SrtCloseReason)
}
