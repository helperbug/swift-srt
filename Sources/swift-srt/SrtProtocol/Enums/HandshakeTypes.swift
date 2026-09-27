//
//  HandshakeTypes.swift
//  swift-srt
//
//  Created by Ben Waidhofer on 6/15/2024.
//
//  This source file is part of the swift-srt open source project
//
//  Licensed under the MIT License. You may obtain a copy of the License at
//  https://opensource.org/licenses/MIT
//
//  An independent implementation of the SRT protocol from the IETF
//  Internet-Draft draft-sharabayko-srt-01, verified against libsrt 1.5.7.
//  No libsrt code is included; see README for licensing and trademark.
//

import Foundation

/// The handshake type field. Values of 1000 and above are refusals: 1000
/// plus the reason (libsrt's URQ_FAILURE_TYPES and URQFailure).
enum HandshakeTypes: RawRepresentable, Equatable, Sendable {
    case done
    case agreement
    case conclusion
    case waveAHand
    case induction
    case rejection(SrtRejectReason)

    init?(rawValue: UInt32) {
        switch rawValue {
        case 0xFFFF_FFFD: self = .done
        case 0xFFFF_FFFE: self = .agreement
        case 0xFFFF_FFFF: self = .conclusion
        case 0: self = .waveAHand
        case 1: self = .induction
        case 1000..<0xFFFF_FFFD: self = .rejection(SrtRejectReason(rawValue: rawValue - 1000))
        default: return nil
        }
    }

    var rawValue: UInt32 {
        switch self {
        case .done: return 0xFFFF_FFFD
        case .agreement: return 0xFFFF_FFFE
        case .conclusion: return 0xFFFF_FFFF
        case .waveAHand: return 0
        case .induction: return 1
        case .rejection(let reason): return reason.handshakeType
        }
    }
}
