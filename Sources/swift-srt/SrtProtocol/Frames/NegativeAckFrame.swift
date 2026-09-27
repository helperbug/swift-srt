//
//  NegativeAckFrame.swift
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

/// Negative acknowledgment (NAK) control packets are used to signal failed data packet deliveries. The receiver notifies the sender about lost data packets by sending a NAK packet that contains a list of sequence numbers for those lost packets.
struct NegativeAckFrame: ByteFrame {
    let data: Data

    /// The packet type value of a NAK control packet is "1".
    var isControl: Bool {
        (data[0] & 0b10000000) != 0
    }

    /// The control type value of a NAK control packet is "3".
    var controlType: UInt16 {
        UInt16(data.prefix(2).withUnsafeBytes { $0.load(as: UInt16.self) }.bigEndian) & 0x7FFF
    }

    /// Reserved for future use, always 0.
    var reserved: UInt16 {
        data.subdata(in: 2..<4).withUnsafeBytes { $0.load(as: UInt16.self) }.bigEndian
    }

    /// Reserved for future definition.
    var typeSpecificInformation: UInt32 {
        data.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
    }

    /// Timestamp of the NAK packet.
    var timestamp: UInt32 {
        data.subdata(in: 8..<12).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
    }

    /// Destination SRT Socket ID.
    var destinationSocketID: UInt32 {
        data.subdata(in: 12..<16).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
    }

    /// Control Information Field (CIF) that includes a list of lost packet sequence numbers.
    var lossList: [UInt32] {
        // Parsing the loss list, assuming starting at byte index 16.
        // Actual implementation would depend on the specific encoding of the list.
        var losses = [UInt32]()
        var index = 16
        while index + 4 <= data.count {
            let sequenceNumber = data.subdata(in: index..<index+4).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
            losses.append(sequenceNumber)
            index += 4
        }
        return losses
    }

    /// Constructor for initializing with data.
    init?(_ bytes: Data) {
        guard bytes.count >= 16 else { return nil }
        /// A slice keeps the indices of the buffer it was cut from, and the
        /// fields are read at offsets counted from zero. The copy starts there.
        self.data = Data(bytes)
    }

}
