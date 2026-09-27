//
//  SrtRejectReason.swift
//  swift-srt
//
//  Why a connection was refused or never came up. On the wire a refusal is
//  a handshake whose type is 1000 plus the reason; libsrt defines the first
//  seventeen (SRT_REJ_* in srt.h), keeps 1000 and up for servers and 2000
//  and up for users, and reports the same codes for its own timeouts.
//

import Foundation

public struct SrtRejectReason: RawRepresentable, Hashable, Sendable, CustomStringConvertible {

    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let unknown = SrtRejectReason(rawValue: 0)
    public static let system = SrtRejectReason(rawValue: 1)
    public static let peer = SrtRejectReason(rawValue: 2)
    public static let resource = SrtRejectReason(rawValue: 3)
    public static let rogue = SrtRejectReason(rawValue: 4)
    public static let backlog = SrtRejectReason(rawValue: 5)
    public static let internalError = SrtRejectReason(rawValue: 6)
    public static let close = SrtRejectReason(rawValue: 7)
    public static let version = SrtRejectReason(rawValue: 8)
    public static let rendezvousCookie = SrtRejectReason(rawValue: 9)
    public static let badSecret = SrtRejectReason(rawValue: 10)
    public static let unsecure = SrtRejectReason(rawValue: 11)
    public static let messageApi = SrtRejectReason(rawValue: 12)
    public static let congestion = SrtRejectReason(rawValue: 13)
    public static let filter = SrtRejectReason(rawValue: 14)
    public static let group = SrtRejectReason(rawValue: 15)
    public static let timeout = SrtRejectReason(rawValue: 16)

    /// The access-control codes of libsrt's access-control.md, for a
    /// listener refusing a caller by what it asked for. On the wire they are
    /// 1000 higher again: 2403 for forbidden.
    public static let badRequest = SrtRejectReason(rawValue: 1400)
    public static let unauthorized = SrtRejectReason(rawValue: 1401)
    public static let forbidden = SrtRejectReason(rawValue: 1403)
    public static let notFound = SrtRejectReason(rawValue: 1404)
    public static let conflict = SrtRejectReason(rawValue: 1409)

    /// The handshake type that carries this reason.
    public var handshakeType: UInt32 { 1000 + rawValue }

    public var description: String {
        switch self {
        case .unknown: return "unknown"
        case .system: return "system error"
        case .peer: return "rejected by peer"
        case .resource: return "resource allocation failed"
        case .rogue: return "rogue peer or incorrect parameters"
        case .backlog: return "listener backlog exceeded"
        case .internalError: return "internal error"
        case .close: return "socket closing"
        case .version: return "peer version too old"
        case .rendezvousCookie: return "rendezvous cookie collision"
        case .badSecret: return "bad secret"
        case .unsecure: return "password required or unexpected"
        case .messageApi: return "message API mismatch"
        case .congestion: return "congestion controller mismatch"
        case .filter: return "packet filter mismatch"
        case .group: return "group settings mismatch"
        case .timeout: return "connection timeout"
        case .badRequest: return "bad request"
        case .unauthorized: return "unauthorized"
        case .forbidden: return "forbidden"
        case .notFound: return "not found"
        case .conflict: return "conflict"
        default: return rawValue >= 1000 ? "rejected by application, code \(rawValue)" : "reason \(rawValue)"
        }
    }

    /// How a failed key exchange is reported: a wrong passphrase as a bad
    /// secret, a missing one on either side as unsecure, as libsrt does.
    init(_ error: SrtEncryptionError) {
        switch error {
        case .noSecret, .peerRejected(.noSecret), .peerRejected(.unsecured):
            self = .unsecure
        default:
            self = .badSecret
        }
    }
}
