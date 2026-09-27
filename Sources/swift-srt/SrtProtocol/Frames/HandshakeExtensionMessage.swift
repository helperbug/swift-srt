//
//  HandshakeExtensionMessage.swift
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

/// In a Handshake Extension, the value of the Extension Field of the handshake control packet is defined as 1 for a Handshake Extension request (SRT_CMD_HSREQ in Table 5), and 2 for a Handshake Extension response (SRT_CMD_HSRSP in Table 5).
struct HandshakeExtensionMessage: ByteFrame {

    let data: Data

    /// SRT library version MUST be formed as major * 0x10000 + minor * 0x100 + patch.
    var srtVersion: UInt32 {
        return data.prefix(4).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
    }

    /// SRT configuration flags (see Section 3.2.1.1.1).
    var srtFlags: UInt32 {
        return data.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
    }

    /// Timestamp-Based Packet Delivery (TSBPD) Delay of the receiver, in milliseconds. Refer to Section 4.5.
    var receiverTsbpdDelay: UInt16 {
        return data.subdata(in: 8..<10).withUnsafeBytes { $0.load(as: UInt16.self) }.bigEndian
    }

    /// TSBPD of the sender, in milliseconds. Refer to Section 4.5.
    var senderTsbpdDelay: UInt16 {
        return data.subdata(in: 10..<12).withUnsafeBytes { $0.load(as: UInt16.self) }.bigEndian
    }

    /// Constructor used by the receive network path
    init?(_ bytes: Data) {
        
        guard bytes.count >= 12 else { return nil }

        /// A slice keeps the indices of the buffer it was cut from, and the
        /// fields are read at offsets counted from zero. The copy starts there.
        self.data = Data(bytes)
    }

    /// Constructor used when sending over the network
    init(srtVersion: UInt32, srtFlags: UInt32, receiverTsbpdDelay: UInt16, senderTsbpdDelay: UInt16) {
        var data = Data(capacity: 12)

        var srtVersionBigEndian = srtVersion.bigEndian
        data.append(contentsOf: withUnsafeBytes(of: &srtVersionBigEndian) { Data($0) })

        var srtFlagsBigEndian = srtFlags.bigEndian
        data.append(contentsOf: withUnsafeBytes(of: &srtFlagsBigEndian) { Data($0) })

        var receiverTsbpdDelayBigEndian = receiverTsbpdDelay.bigEndian
        data.append(contentsOf: withUnsafeBytes(of: &receiverTsbpdDelayBigEndian) { Data($0) })

        var senderTsbpdDelayBigEndian = senderTsbpdDelay.bigEndian
        data.append(contentsOf: withUnsafeBytes(of: &senderTsbpdDelayBigEndian) { Data($0) })

        self.data = data
    }

}
