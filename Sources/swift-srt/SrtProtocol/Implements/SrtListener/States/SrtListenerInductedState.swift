//
//  SrtListenerInductedState.swift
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

struct SrtListenerInductedState: SrtListenerState {
    
    let name: SrtListenerStates = .inducted
    
    func auto(_ context: SrtListenerContext) {
        
        /// Echo the key material we accepted. A refused exchange never gets
        /// here: it is answered with a rejection before this state.
        let keyMaterialResponse = context.encryption?.keyMaterial

        let conclusionResponse = SrtHandshake.makeConclusionResponse(
            srtSocketID: context.srtSocketID,
            initialPacketSequenceNumber: context.initialPacketSequenceNumber,
            synCookie: context.synCookie,
            peerIpAddress: context.peerIpAddress,
            latency: context.negotiatedLatency ?? NegotiatedLatency(own: context.latency),
            maximumTransmissionUnitSize: context.negotiatedMss ?? SrtHandshake.defaultMss,
            keyMaterialResponse: keyMaterialResponse,
            encryptionField: context.encryption?.encryptionField ?? context.keyLength?.encryptionField ?? 0
        )

        /// Addressed to the caller, advertising this listener's own socket ID.
        let packet = SrtPacket(
            field1: ControlTypes.handshake.asField,
            socketID: context.peerSocketID,
            contents: Data()
        )

        /// The socket is keyed by this listener's own ID: that is what the caller
        /// puts in the destination field of everything it sends. Register it, and
        /// move to active, before the response goes out -- the caller may send data
        /// the instant it lands.
        let socket = SrtSocketContext(
            encrypted: context.encrypted,
            socketId: context.srtSocketID,
            peerSocketId: context.peerSocketID,
            synCookie: context.synCookie
        )

        /// The receive buffer starts where the peer said its first data packet
        /// will; our first data packet starts where we told the peer.
        socket.initialPacketSequenceNumber = context.peerInitialSequence ?? context.initialPacketSequenceNumber
        socket.ownInitialSequenceNumber = context.initialPacketSequenceNumber
        socket.encryption = context.encryption

        /// Carry across what the caller asked for in its conclusion request.
        socket.srtVersion = context.srtVersion
        socket.srtFlags = context.srtFlags
        let latency = context.negotiatedLatency ?? NegotiatedLatency(own: context.latency)
        socket.receiveLatencyMilliseconds = latency.receive
        socket.peerLatencyMilliseconds = latency.peer
        socket.payloadSize = SrtHandshake.payloadSize(forMss: context.negotiatedMss ?? SrtHandshake.defaultMss)
        socket.streamId = context.streamId

        /// The response goes out with the socket and stays with it: a caller
        /// that missed it repeats its conclusion and gets it again.
        context.set(newState: .active)
        context.socketCreated(socket, reply: (packet, conclusionResponse.data))
        
    }

}
