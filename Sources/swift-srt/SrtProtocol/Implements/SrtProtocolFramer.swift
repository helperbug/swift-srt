//
//  SrtProtocolFramer.swift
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
import Network
import os

private let framerLog = Logger(subsystem: "swift-srt", category: "Framer")

class SrtProtocolFramer: NWProtocolFramerImplementation {
    required init(framer: NWProtocolFramer.Instance) { }
    
    static let label: String = "SrtProtocolFramer"
    static let definition = NWProtocolFramer.Definition(implementation: SrtProtocolFramer.self)
    
    func wakeup(framer: NWProtocolFramer.Instance) { }
    
    func stop(framer: NWProtocolFramer.Instance) -> Bool {
        return true
    }
    
    func cleanup(framer: NWProtocolFramer.Instance) { }
    
    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult {
        return .ready
    }
    
    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        while true {
            var srtPacket: SrtPacket? = nil
            var bodyLength = 0

            let headerSize = 16
            
            /// One UDP datagram is one SRT packet, so the framer has to be
            /// shown all of it. With a smaller limit it delivers what it was
            /// shown, and this loop parses the rest of the datagram as a
            /// second packet. Whether the packet is too long to be one is
            /// for the connection to say.
            let input = framer.parseInput(minimumIncompleteLength: 0, maximumLength: 65535) {
                (buffer, isComplete) -> Int in
                
                guard let buffer else {
                    return headerSize
                }
                
                let count = buffer.count
                if count < headerSize {
                    return headerSize
                }
                
                /// The whole datagram is kept with the packet; what follows
                /// the header is delivered as its body.
                srtPacket = .init(data: Data(UnsafeRawBufferPointer(buffer)))
                bodyLength = count - headerSize
                return headerSize
            }

            guard input, let srtPacket else {
                return headerSize
            }

            let message = NWProtocolFramer.Message(srtPacket: srtPacket)
            
            if !framer.deliverInputNoCopy(length: bodyLength, message: message, isComplete: true) {
                return headerSize
            }
        }
    }
    
    func handleOutput(framer: NWProtocolFramer.Instance,
                      message: NWProtocolFramer.Message,
                      messageLength: Int,
                      isComplete: Bool) {

        guard let srtPacket = message.srtPacket else {
            return
        }

        framer.writeOutput(data: srtPacket.data)
        
        do {

            try framer.writeOutputNoCopy(length: messageLength)

        } catch {

            framerLog.error("Could not write a packet out: \(error, privacy: .public)")

        }
    }
}
