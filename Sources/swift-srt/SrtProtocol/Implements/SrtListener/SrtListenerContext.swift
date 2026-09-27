//
//  SrtListenerContext.swift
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

/// The listener side of the SRT handshake for one socket: answers the
/// induction, checks the conclusion, and makes the socket.
class SrtListenerContext {
    
    /// This listener's own socket ID, which it advertises to the caller.
    let srtSocketID: UInt32

    /// Socket ID of the caller, taken from the induction request. Every response
    /// is addressed to it.
    let peerSocketID: UInt32

    let initialPacketSequenceNumber: UInt32
    let synCookie: UInt32
    let peerIpAddress: Data
    /// Shared secret, if this side requires encryption. The accept closure
    /// can set one per caller.
    private(set) var passphrase: String?
    var encrypted: Bool { passphrase != nil }

    /// The application's say on each caller, and where the caller is.
    let accept: (@Sendable (SrtConnectionRequest) -> SrtAcceptDecision)?
    let remoteEndpoint: NWEndpoint

    /// The stream's keys once the exchange has succeeded.
    private(set) var encryption: SrtEncryption?

    /// Accumulated by the states while an event is handled, then returned.
    private var actions: [HandshakeAction] = []

    /// The current handshake phase, observable so callers and tests can tell an
    /// established connection from one still negotiating.
    var state: SrtListenerStates { _state.name }

    private var _state: SrtListenerState
    
    init(
        srtSocketID: UInt32,
        peerSocketID: UInt32,
        initialPacketSequenceNumber: UInt32,
        synCookie: UInt32,
        peerIpAddress: Data,
        encrypted: Bool,
        passphrase: String? = nil,
        accept: (@Sendable (SrtConnectionRequest) -> SrtAcceptDecision)? = nil,
        remoteEndpoint: NWEndpoint = UdpHeader.blank.remote,
        latency: UInt16 = NegotiatedLatency.defaultMilliseconds,
        keyLength: SrtKeyLength? = nil
    ) {
        self.latency = latency
        self.keyLength = keyLength
        self.srtSocketID = srtSocketID
        self.peerSocketID = peerSocketID
        self.initialPacketSequenceNumber = initialPacketSequenceNumber
        self.synCookie = synCookie
        self.peerIpAddress = peerIpAddress
        self.passphrase = passphrase
        self.accept = accept
        self.remoteEndpoint = remoteEndpoint
        self._state = SrtListenerInducedState()
        
    }

    /// Sending from `init` meant the reply could arrive before the caller had a
    /// reference to hand it to. Starting is now a separate, explicit step.
    func start() -> [HandshakeAction] {
        _state.auto(self)
        return drain()
    }

    /// Parameters the caller asked for in its conclusion request.
    private(set) var streamId: String?
    /// The peer's initial packet sequence number, from its conclusion message.
    private(set) var peerInitialSequence: UInt32?
    private(set) var srtVersion: UInt32?
    private(set) var srtFlags: UInt32?
    /// Our latency, and the key length we advertise, if one is configured.
    let latency: UInt16
    let keyLength: SrtKeyLength?
    /// What we settled on answering the conclusion request.
    private(set) var negotiatedLatency: NegotiatedLatency?
    private(set) var negotiatedMss: UInt32?

    /// Record what the caller requested so the socket can be built from it.
    func apply(handshake: SrtHandshake) {

        self.streamId = handshake.streamId
        self.peerInitialSequence = handshake.initialPacketSequenceNumber
        self.srtVersion = handshake.srtVersion
        self.srtFlags = handshake.srtFlags
        self.negotiatedLatency = .responding(own: latency, to: handshake)
        self.negotiatedMss = min(SrtHandshake.defaultMss, handshake.maximumTransmissionUnitSize)

    }

    func handleHandshake(handshake: SrtHandshake) -> [HandshakeAction] {
        _state.handleHandshake(self, handshake: handshake)
        return drain()
    }

    func install(encryption: SrtEncryption?) {
        self.encryption = encryption
    }


    /// The accept closure's choice of passphrase for this caller.
    func use(passphrase: String?) {
        self.passphrase = passphrase
    }

    /// The handshake is over and did not succeed: say why and stop.
    func fail(_ reason: SrtRejectReason) {
        actions.append(.failed(reason))
        set(newState: .shutdown)
    }

    /// Tells the caller why it is refused -- a handshake of type 1000 plus
    /// the reason, as libsrt answers -- and stops.
    func refuse(_ reason: SrtRejectReason) {
        let rejection = SrtHandshake.makeRejection(reason: reason, srtSocketID: srtSocketID,
                                                   synCookie: synCookie, peerIpAddress: peerIpAddress)
        send(SrtPacket(field1: ControlTypes.handshake.asField, socketID: peerSocketID, contents: Data()), rejection.data)
        fail(reason)
    }

    func send(_ packet: SrtPacket, _ contents: Data) {
        actions.append(.send(packet, contents))
    }

    func socketCreated(_ engine: SrtSocketContext, reply: (SrtPacket, Data)) {
        actions.append(.socketCreated(engine, reply: reply))
    }

    private func drain() -> [HandshakeAction] {
        defer { actions.removeAll() }
        return actions
    }
    
    @discardableResult
    func set(newState: SrtListenerStates) -> SrtListenerState {
        
        self._state = newState.instance
        return self._state
        
    }
    
}
