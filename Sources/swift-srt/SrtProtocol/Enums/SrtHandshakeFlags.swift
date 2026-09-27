//
//  SrtHandshakeFlags.swift
//  swift-srt
//
//  The SRT flags word of HSREQ and HSRSP: draft-sharabayko-srt-01 Table 6,
//  libsrt's SRT_OPT_* in handshake.h.
//

import Foundation

struct SrtHandshakeFlags: OptionSet, Sendable {
    let rawValue: UInt32

    static let tsbpdSender = SrtHandshakeFlags(rawValue: 1 << 0)
    static let tsbpdReceiver = SrtHandshakeFlags(rawValue: 1 << 1)
    static let crypt = SrtHandshakeFlags(rawValue: 1 << 2)
    static let tooLatePacketDrop = SrtHandshakeFlags(rawValue: 1 << 3)
    static let periodicNak = SrtHandshakeFlags(rawValue: 1 << 4)
    static let retransmitFlag = SrtHandshakeFlags(rawValue: 1 << 5)
    /// Stream mode, not message mode: file transfer, which this library does not do.
    static let stream = SrtHandshakeFlags(rawValue: 1 << 6)
    /// The capability bit libsrt always sets; no filter is configured by it.
    static let packetFilter = SrtHandshakeFlags(rawValue: 1 << 7)

    /// What we send, as libsrt 1.5.7 sends it in live mode: 0xbf.
    static let live: SrtHandshakeFlags = [.tsbpdSender, .tsbpdReceiver, .crypt, .tooLatePacketDrop,
                                          .periodicNak, .retransmitFlag, .packetFilter]
}
