//
//  SrtOptions.swift
//  swift-srt
//
//  How a connection is set up: one value for a listener, a caller or a
//  rendezvous, with libsrt's defaults. The names follow libsrt's socket
//  options, so its documentation reads across.
//

import Foundation
import Network

public struct SrtOptions: Sendable, Equatable {

    /// SRTO_LATENCY: how long packets are held for loss recovery before they
    /// are delivered, each way. The larger of the two ends' wins.
    public var latency: Duration = .milliseconds(120)

    /// SRTO_PASSPHRASE: 10 to 80 bytes, or nil for no encryption. Both ends
    /// must have it, or neither.
    public var passphrase: String?

    /// SRTO_PBKEYLEN: the AES key size. Unset, a caller follows what the
    /// listener advertises, and AES-128 when it advertises nothing.
    public var keyLength: SrtKeyLength?

    /// SRTO_STREAMID: what a caller asks the listener for; at most 512 bytes.
    public var streamId: String?

    /// SRTO_PAYLOADSIZE: the most one data packet carries. 1316 bytes is
    /// seven MPEG-TS packets; a smaller MSS lowers it further.
    public var payloadSize = 1316

    /// SRTO_CONNTIMEO: how long a handshake may take. Rendezvous gets ten times this.
    public var connectTimeout: Duration = .seconds(3)

    /// SRTO_PEERIDLETIMEO: how long a socket may hear nothing from its peer
    /// before it is closed.
    public var peerIdleTimeout: Duration = .seconds(5)

    /// SRTO_KMREFRESHRATE and SRTO_KMPREANNOUNCE: a stream key serves this
    /// many packets, and the next is announced this many before it takes over.
    public var keyRefreshRate: UInt32 = 1 << 24
    public var keyPreAnnounce: UInt32 = 1 << 16

    /// Upper bound on SRT data bytes per second, including the 16-byte SRT
    /// header and retransmissions. nil keeps application-paced behavior.
    /// Control packets bypass this budget. Bursts are capped at two milliseconds.
    public var maximumBandwidth: Int?
    /// Bytes admitted to the outbound inbox, before packetization.
    public var sendQueueBytes: Int = 8 << 20
    /// Maximum bytes in one outbound.send call; rejected atomically if larger.
    public var maximumMessageSize: Int = 1 << 20

    public init() {}

    /// Throws `SrtError.invalidOptions` saying what is out of range.
    public func validate() throws {
        guard sendQueueBytes > 0, maximumMessageSize > 0, maximumMessageSize <= sendQueueBytes else {
            throw SrtError.invalidOptions("message and queue byte limits must be positive, with message <= queue")
        }
        if let maximumBandwidth, !(1...1_000_000_000).contains(maximumBandwidth) {
            throw SrtError.invalidOptions("maximum bandwidth must be 1 to 1000000000 bytes/s")
        }
        if let passphrase {
            do {
                try SrtCrypto.validate(passphrase: passphrase)
            } catch {
                throw SrtError.invalidOptions("passphrase must be 10 to 80 bytes, is \(passphrase.utf8.count)")
            }
        }
        guard (0...65_535).contains(latency.milliseconds) else {
            throw SrtError.invalidOptions("latency must be 0 to 65535 ms")
        }
        guard (1...Self.maximumPayloadSize).contains(payloadSize) else {
            throw SrtError.invalidOptions("payload size must be 1 to \(Self.maximumPayloadSize) bytes")
        }
        if let streamId, streamId.utf8.count > Self.maximumStreamIdLength {
            throw SrtError.invalidOptions("stream ID must be at most \(Self.maximumStreamIdLength) bytes, is \(streamId.utf8.count)")
        }
        guard connectTimeout > .zero, peerIdleTimeout > .zero else {
            throw SrtError.invalidOptions("timeouts must be longer than zero")
        }
        guard keyRefreshRate >= 3, (1...(keyRefreshRate - 1) / 2).contains(keyPreAnnounce) else {
            throw SrtError.invalidOptions("key pre-announce must be 1 to (refresh rate - 1) / 2 packets")
        }
    }

    /// 1500 bytes of MSS less the IPv4, UDP and SRT headers, as libsrt allows.
    public static let maximumPayloadSize = 1456
    /// SRT_CMD_SID carries at most 512 bytes.
    public static let maximumStreamIdLength = 512

    var latencyMilliseconds: UInt16 { UInt16(clamping: latency.milliseconds) }
}

/// What the manager's setup calls throw.
public enum SrtError: Error, Sendable, Equatable, CustomStringConvertible {
    /// An option is out of range; the text says which.
    case invalidOptions(String)
    /// The port already has a listener; remove it first.
    case duplicateListener
    /// No answer within the connect timeout.
    case connectTimeout
    /// The peer refused, or we refused its answer; the reason says why.
    case rejected(SrtRejectReason)
    /// The UDP flow underneath failed.
    case transport(NWError)
    /// The task waiting for the socket was cancelled.
    case cancelled
    /// An srt:// address that cannot be read; the text says what is wrong.
    case invalidURL(String)

    public var description: String {
        switch self {
        case .invalidOptions(let reason): return "invalid options: \(reason)"
        case .invalidURL(let reason): return "invalid address: \(reason)"
        case .duplicateListener: return "already listening on that port"
        case .connectTimeout: return "connect timeout"
        case .rejected(let reason): return "rejected: \(reason)"
        case .transport(let error): return "transport failed: \(error)"
        case .cancelled: return "cancelled"
        }
    }

    /// How a failed handshake is reported to the one who called.
    init(_ reason: SrtRejectReason) {
        self = reason == .timeout ? .connectTimeout : .rejected(reason)
    }
}

extension Duration {
    /// Whole milliseconds, rounded down.
    var milliseconds: Int64 {
        let parts = components
        return parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000
    }
}
