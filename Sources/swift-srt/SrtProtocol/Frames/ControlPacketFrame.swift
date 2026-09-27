//
//  ControlPacketFrame.swift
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

struct ControlPacketFrame: ByteFrame {

    let data: Data

    /// Control Type: 15 bits
    var controlType: UInt16 {
        return UInt16(data.prefix(2).withUnsafeBytes { $0.load(as: UInt16.self) }.bigEndian) & 0x7FFF
    }

    /// Subtype: 16 bits
    var subtype: UInt16 {
        return data.subdata(in: 2..<4).withUnsafeBytes { $0.load(as: UInt16.self) }.bigEndian
    }

    /// Type-specific Information: 32 bits
    var typeSpecificInformation: UInt32 {
        return data.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
    }

    /// Timestamp: 32 bits
    var timestamp: UInt32 {
        return data.subdata(in: 8..<12).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
    }

    /// Destination SRT Socket ID: 32 bits
    var destinationSocketID: UInt32 {
        return data.subdata(in: 12..<16).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
    }

    /// Control Information Field (CIF): variable length
    var controlInformationField: Data {
        return data.subdata(in: 16..<data.count)
    }

    var controlPacketType: ControlTypes

    init?(_ bytes: Data) {
        guard bytes.count >= 16 else {
            return nil
        }
        
        let rawControlType = UInt16(bytes.prefix(2).withUnsafeBytes { $0.load(as: UInt16.self) }.bigEndian) & 0x7FFF
        
        guard let controlType = ControlTypes(rawValue: rawControlType) else {
            return nil
        }

        self.controlPacketType = controlType
        
        /// A slice keeps the indices of the buffer it was cut from, and the
        /// fields are read at offsets counted from zero. The copy starts there.
        self.data = Data(bytes)
    }

}
