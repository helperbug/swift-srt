//
//  SrtConnectionRequest.swift
//  swift-srt
//
//  What a listener's accept closure sees of a caller, and what it answers:
//  libsrt's srt_listen_callback, as plain values.
//

import Foundation
import Network

/// A caller asking to connect, as the listener sees it before it answers.
public struct SrtConnectionRequest: Sendable, Equatable {
    /// What the caller asked for, if anything.
    public let streamId: String?
    /// Where it called from: its address and port.
    public let remoteEndpoint: NWEndpoint

    public init(streamId: String?, remoteEndpoint: NWEndpoint) {
        self.streamId = streamId
        self.remoteEndpoint = remoteEndpoint
    }
}

/// The listener's answer to one caller.
public enum SrtAcceptDecision: Sendable, Equatable {
    /// Take the caller, with this passphrase for it -- nil for none -- in
    /// place of the listener's own.
    case accept(passphrase: String?)
    /// Refuse it, and tell it why on the wire.
    case reject(SrtRejectReason)
}
