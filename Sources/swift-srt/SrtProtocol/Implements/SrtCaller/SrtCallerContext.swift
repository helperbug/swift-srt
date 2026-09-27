//
//  SrtCallerContext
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

class SrtCallerContext {
    
    let srtSocketID: UInt32

    /// Socket ID of the listener, learned from the induction response. Every packet
    /// after induction is addressed to it.
    var peerSocketID: UInt32 = 0

    let initialPacketSequenceNumber: UInt32
    var synCookie: UInt32
    let peerIpAddress: Data
    let encrypted: Bool

    /// Shared secret, if this side requires encryption.
    let passphrase: String?

    /// The stream's keys once the exchange has succeeded.
    private(set) var encryption: SrtEncryption?


    /// Path the caller asks the listener for, sent as SRT_CMD_SID.
    let streamId: String?

    /// Accumulated by the states while an event is handled, then returned.
    private var actions: [HandshakeAction] = []
    /// The last request sent, for retransmission while waiting.
    private var lastSent: (SrtPacket, Data)?

    /// Parameters the listener agreed to in its conclusion response.
    /// The peer's initial packet sequence number, from its conclusion message.
    private(set) var peerInitialSequence: UInt32?
    private(set) var srtVersion: UInt32?
    private(set) var srtFlags: UInt32?
    /// Our latency, and the key length we were configured with, if any.
    let latency: UInt16
    let keyLength: SrtKeyLength?
    /// The key length the listener advertised in its induction response.
    var advertisedKeyLength: SrtKeyLength?
    /// What the listener's conclusion response settled.
    private(set) var negotiatedLatency: NegotiatedLatency?
    private(set) var negotiatedMss: UInt32?

    /// libsrt's initiator (checkUpdateCryptoKeyLen): its own setting, else
    /// what the listener advertised, else AES-128.
    var chosenKeyLength: SrtKeyLength {
        keyLength ?? advertisedKeyLength ?? .aes128
    }

    /// The current handshake phase, observable so callers and tests can tell an
    /// established connection from one still negotiating.
    var state: SrtCallerStates { _state.name }

    private var _state: SrtCallerState
    
    init(
        srtSocketID: UInt32,
        initialPacketSequenceNumber: UInt32,
        synCookie: UInt32,
        peerIpAddress: Data,
        encrypted: Bool,
        passphrase: String? = nil,
        streamId: String? = nil,
        latency: UInt16 = NegotiatedLatency.defaultMilliseconds,
        keyLength: SrtKeyLength? = nil
    ) {
        self.latency = latency
        self.keyLength = keyLength

        self.srtSocketID = srtSocketID
        self.initialPacketSequenceNumber = initialPacketSequenceNumber
        self.synCookie = synCookie
        self.peerIpAddress = peerIpAddress
        self.encrypted = encrypted
        self.passphrase = passphrase
        self.streamId = streamId
        self._state = SrtCallerStartState()
        
    }

    /// Sending from `init` meant the reply could arrive before the caller had a
    /// reference to hand it to. Starting is now a separate, explicit step.
    func start() -> [HandshakeAction] {
        _state.auto(self)
        return drain()
    }

    func handleHandshake(handshake: SrtHandshake) -> [HandshakeAction] {
        _state.handleHandshake(self, handshake: handshake)
        return drain()
    }

    func install(encryption: SrtEncryption?) {
        self.encryption = encryption
    }

    /// The handshake is over and did not succeed: say why and stop.
    func fail(_ reason: SrtRejectReason) {
        actions.append(.failed(reason))
        set(newState: .shutdown)
    }

    /// We refuse the listener's answer: one SHUTDOWN to the socket it made
    /// for us, so it does not wait out a timeout, then stop.
    func refuse(_ reason: SrtRejectReason, to listenerSocket: UInt32) {
        send(SrtPacket(field1: ControlTypes.shutdown.asField, socketID: listenerSocket, contents: Data()), Data())
        fail(reason)
    }

    func send(_ packet: SrtPacket, _ contents: Data) {
        lastSent = (packet, contents)
        actions.append(.send(packet, contents))
    }

    func socketCreated(_ engine: SrtSocketContext) {
        actions.append(.socketCreated(engine, reply: nil))
    }

    /// Nothing heard in a while: send the last request again, as libsrt's
    /// startConnect does every 250 ms. The same bytes, not a rebuilt request,
    /// which would carry a new stream key.
    func retry() -> [HandshakeAction] {
        guard state == .inductionRequesting || state == .conclusionRequesting, let lastSent else { return [] }
        actions.append(.send(lastSent.0, lastSent.1))
        return drain()
    }

    private func drain() -> [HandshakeAction] {
        defer { actions.removeAll() }
        return actions
    }

    /// Record what the listener agreed to so the socket can be built from it.
    func apply(handshake: SrtHandshake) {

        self.peerInitialSequence = handshake.initialPacketSequenceNumber
        self.srtVersion = handshake.srtVersion
        self.srtFlags = handshake.srtFlags
        self.negotiatedLatency = .initiating(own: latency, from: handshake)
        self.negotiatedMss = min(SrtHandshake.defaultMss, handshake.maximumTransmissionUnitSize)

    }
    
    @discardableResult
    func set(newState: SrtCallerStates) -> SrtCallerState {
        
        self._state = newState.instance
        return self._state
        
    }
    
}
