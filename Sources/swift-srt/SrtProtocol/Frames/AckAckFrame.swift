//
//  AckAckFrame.swift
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

/// Acknowledgement of Acknowledgement control packets are sent to acknowledge the reception of a Full ACK and used in the calculation of the round-trip time by the SRT receiver.
struct AckAckFrame: ByteFrame {

    /// Byte representation of the frame
    let data: Data
    
    /// Packet Type: 1 bit, value = 1. The packet type value of an ACKACK control packet is "1".
    var isControl: Bool {
        return (data[0] & 0b10000000) == 0x80
    }
    
    /// The control type value of an ACKACK control packet is "6".
    var controlType: UInt16 {
        return data.prefix(2).withUnsafeBytes { $0.load(as: UInt16.self) }.bigEndian & 0x7FFF
    }
    
    var reserved: UInt16 {
        return data.subdata(in: 2..<4).withUnsafeBytes { $0.load(as: UInt16.self) }.bigEndian
    }
    
    var acknowledgementNumber: UInt32 {
        return data.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
    }
    
    var timestamp: UInt32 {
        return data.subdata(in: 8..<12).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
    }
    
    var destinationSocketID: UInt32 {
        return data.subdata(in: 12..<16).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
    }
    
    /// Constructor used by the receive network path
    init?(_ bytes: Data) {
        guard bytes.count >= 16 else {
            return nil
        }
        
        /// A slice keeps the indices of the buffer it was cut from, and the
        /// fields are read at offsets counted from zero. The copy starts there.
        self.data = Data(bytes)
        
        guard isControl else {
            return nil
        }
        
        guard controlType == 6 else {
            return nil
        }
    }

}
