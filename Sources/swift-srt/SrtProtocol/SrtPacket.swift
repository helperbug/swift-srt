//
//  SrtPacket.swift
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

public struct SrtPacket: Sendable {
    
    let data: Data
    
    var isData: Bool {
        
        guard data.count > 0 else {
            return false
        }
        
        return (data[0] & 0b10000000) == 0
        
    }
    
    var field1: UInt32 {
        
        guard data.count > 15 else {
            return 0
        }
        
        return data.prefix(4).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian & 0x7FFFFFFF

    }
    
    var field2: UInt32 {

        guard data.count > 15 else {
            return 0
        }
        
        return data.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
    }
    
    var timestamp: UInt32 {

        guard data.count > 15 else {
            return 0
        }

        return data.subdata(in: 8..<12).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian

    }
    
    var destinationSocketID: UInt32 {

        guard data.count > 15 else {
            return 0
        }

        return data.subdata(in: 12..<16).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian

    }
    
    var contents: Data {

        guard data.count > 15 else {
            return Data()
        }

        return data.subdata(in: 16..<data.count)

    }
    
    /// The one encoder of the 16-byte header. The timestamp is set when the
    /// packet is sent; see stampedForWire.
    init(isData: Bool = false, field1: UInt32, field2: UInt32 = 0, timestamp: UInt32 = 0, socketID: UInt32, contents: Data) {
        
        var data = Data(capacity: 16 + contents.count)
        
        let field1WithIsData = (field1 & 0x7FFFFFFF) | (isData ? 0x00000000 : 0x80000000)
        var field1BigEndian = field1WithIsData.bigEndian
        data.append(contentsOf: withUnsafeBytes(of: &field1BigEndian) { Data($0) })

        var field2BigEndian = field2.bigEndian
        data.append(contentsOf: withUnsafeBytes(of: &field2BigEndian) { Data($0) })
        
        var timestampBigEndian = timestamp.bigEndian
        data.append(contentsOf: withUnsafeBytes(of: &timestampBigEndian) { Data($0) })
        
        var socketIdBigEndian = socketID.bigEndian
        data.append(contentsOf: withUnsafeBytes(of: &socketIdBigEndian) { Data($0) })

        data.append(contents)
        
        self.data = data
    }
    
    /// A slice keeps the indices of the buffer it was cut from, and the
    /// fields are read at offsets counted from zero. The copy starts there.
    init(data: Data) {
        self.data = Data(data)
    }

    /// The same packet with its timestamp field rewritten.
    func stamped(_ timestamp: UInt32) -> SrtPacket {
        guard data.count >= 16 else { return self }
        var copy = data
        var bigEndian = timestamp.bigEndian
        withUnsafeBytes(of: &bigEndian) { copy.replaceSubrange(8..<12, with: $0) }
        return SrtPacket(data: copy)
    }

    /// The packet as it goes on the wire at `now`. A control packet is built
    /// where the protocol logic lives and takes the time it is sent. A data
    /// packet keeps the time the engine gave it, which is its origin time,
    /// on the first transmission and on every one after it: the receiver
    /// plays the packet at the time its timestamp names, and libsrt stamps a
    /// retransmission with the origin time for that reason (packLostData).
    func stampedForWire(_ now: UInt32) -> SrtPacket {
        isData ? self : stamped(now)
    }

}
