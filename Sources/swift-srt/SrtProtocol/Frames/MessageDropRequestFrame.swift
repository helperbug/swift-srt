//
//  MessageDropRequestFrame.swift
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

/// A Message Drop Request control packet is sent by the sender to the receiver when a retransmission of an unacknowledged packet (forming a whole or a part of a message) which is not present in the sender's buffer is requested. This may happen, for example, when a TTL parameter (passed in the sending function) triggers a timeout for retransmitting one or more lost packets which constitute parts of a message, causing these packets to be removed from the sender's buffer.
///
/// The sender notifies the receiver that it must not wait for retransmission of this message. Note that a Message Drop Request control packet is not sent if the Too Late Packet Drop mechanism (Section 4.6) causes the sender to drop a message, as in this case the receiver is expected to drop it anyway.
/// A Message Drop Request contains the message number and corresponding range of packet sequence numbers which form the whole message. If the sender does not already have in its buffer the specific packet or packets for which retransmission was requested, then it is unable to restore the message number. In this case the Message Number field must be set to zero, and the receiver should drop packets in the provided packet sequence number range.
///

struct MessageDropRequestFrame: ByteFrame {

    /// Byte representation of the frame
    let data: Data
    
    /// Packet Type: 1 bit, value = 1. The packet type value of a Drop Request control packet is "1"
    var isControl: Bool {
        return (data[0] & 0b10000000) != 0
    }
    
    /// Control Type: 15 bits, value = 7. The control type value of a Drop Request control packet is "7".
    var controlType: UInt16 {
        return data.prefix(2).withUnsafeBytes { $0.load(as: UInt16.self) }.bigEndian & 0x7FFF
    }
    
    /// Reserved always zero
    var reserved: UInt16 {
        return data.subdata(in: 2..<4).withUnsafeBytes { $0.load(as: UInt16.self) }.bigEndian
    }

    /// The identifying number of the message requested to be dropped. See the Message Number field in Section 3.1.
    var messageNumber: UInt32 {

        return data.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
    }
    
    var timestamp: UInt32 {

        return data.subdata(in: 8..<12).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian

    }

    var destinationSocketID: UInt32 {

        return data.subdata(in: 12..<16).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian

    }
    
    /// The sequence number of the first packet in the message.
    var firstSequenceNumber: UInt32 {

        return data.subdata(in: 16..<20).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian & 0x7FFFFFFF

    }
    
    /// The sequence number of the last packet in the message.
    var lastSequenceNumber: UInt32 {

        return data.subdata(in: 20..<24).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian & 0x7FFFFFFF

    }
    
    /// Constructor used by the receive network path
    init?(_ bytes: Data) {
        
        /// libsrt takes any body of eight bytes or more and reads the first
        /// two words of it. So does this.
        guard bytes.count >= 24 else {
            return nil
        }
        
        /// A slice keeps the indices of the buffer it was cut from, and the
        /// fields are read at offsets counted from zero. The copy starts there.
        self.data = Data(bytes)
        
        guard isControl, controlType == 7 else { return nil }

        /// The range is judged the way libsrt does, by the wrap-aware distance
        /// from first to last, so a request that straddles 0x7FFFFFFF is a
        /// forward range. A reversed range, or one spanning more packets than
        /// could plausibly be in flight, must not reach the receiver buffer.
        let distance = SrtSequence.offset(from: firstSequenceNumber, to: lastSequenceNumber)
        guard distance >= 0, distance <= Int(Self.maximumDropRange) else {
            return nil
        }
    }

    /// Upper bound on how many packets one drop request may span. Tighter
    /// than libsrt's quarter of the sequence space, because the receiver
    /// buffer walks the range.
    static let maximumDropRange: UInt32 = 1 << 20
    
}
