//
//  SrtHandshake.swift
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

import CryptoKit
import Foundation
import Network

/// Represents a handshake control packet used to exchange peer configurations, agree on connection parameters, and establish a connection.
struct SrtHandshake {

    /// The handshake version number. Currently used values are 4 and 5. Values greater than 5 are reserved for future use.
    let hsVersion: HandshakeVersions
    
    /// Block cipher family and key size. The default value is 0 (no encryption advertised). If neither peer advertises encryption, AES-128 is selected by default.
    let encryptionField: UInt16
    
    /// Message specific extension related to Handshake Type field. Must be set to 0 except for specific messages like INDUCTION or CONCLUSION.
    let extensionField: UInt16
    
    /// The sequence number of the very first data packet to be sent.
    let initialPacketSequenceNumber: UInt32
    
    /// Maximum Transmission Unit (MTU) size, in bytes. This value is typically set to 1500 bytes.
    let maximumTransmissionUnitSize: UInt32
    
    /// The maximum number of data packets allowed to be "in flight".
    let maximumFlowWindowSize: UInt32
    
    /// Indicates the handshake packet type.
    let handshakeType: HandshakeTypes
    
    /// ID of the source SRT socket from which a handshake packet is issued.
    let srtSocketID: UInt32
    
    /// Randomized value used for processing a handshake.
    let synCookie: UInt32
    
    /// IPv4 or IPv6 address of the packet's sender.
    let peerIPAddress: Data
    
    /// The extension blocks, by type: HSREQ or HSRSP, key material, stream
    /// ID and the rest.
    let extensions: [HandshakeExtensionTypes: Data]
    
    /// Serializes the struct to Data.
    var data: Data {
        var data = Data()
        data.append(contentsOf: hsVersion.rawValue.bytes)
        data.append(contentsOf: encryptionField.bytes)
        data.append(contentsOf: extensionField.bytes)
        data.append(contentsOf: initialPacketSequenceNumber.bytes)
        data.append(contentsOf: maximumTransmissionUnitSize.bytes)
        data.append(contentsOf: maximumFlowWindowSize.bytes)
        data.append(contentsOf: handshakeType.rawValue.bytes)
        data.append(contentsOf: srtSocketID.bytes)
        data.append(contentsOf: synCookie.bytes)
        data.append(peerIPAddress)
        
        /// Extensions are TLVs. A dictionary has no order of its own, so emit them
        /// by ascending type to keep the encoding deterministic — libsrt expects
        /// HSREQ/HSRSP (1, 2) ahead of the KM (3, 4) and config (5+) blocks.
        for (type, contents) in extensions.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            data.append(contentsOf: type.rawValue.bytes)
            data.append(contentsOf: UInt16(contents.count / 4).bytes)
            data.append(contents)
        }
        
        return data
    }
    
    /// The fixed part of a handshake: eight 32-bit words and the 16-byte peer
    /// address. libsrt refuses anything shorter, and so does this.
    static let fixedSize = 48

    /// Initializes a new instance from data.
    init?(data bytes: Data) {
        /// libsrt refuses a handshake shorter than the fixed part.
        guard bytes.count >= Self.fixedSize else {
            return nil
        }

        /// A slice keeps its parent's indices; the offsets below count from zero.
        let data = Data(bytes)

        /// A type that is neither a known handshake nor a refusal is not a
        /// handshake we can act on.
        guard let version = data.uint32(at: 0), let encryptionField = data.uint16(at: 4), let extensionField = data.uint16(at: 6),
              let initialSequence = data.uint32(at: 8), let mtu = data.uint32(at: 12), let window = data.uint32(at: 16),
              let rawType = data.uint32(at: 20), let type = HandshakeTypes(rawValue: rawType),
              let socketId = data.uint32(at: 24), let cookie = data.uint32(at: 28) else {
            return nil
        }
        self.hsVersion = HandshakeVersions(rawValue: version) ?? .none
        self.encryptionField = encryptionField
        self.extensionField = extensionField
        self.initialPacketSequenceNumber = initialSequence
        self.maximumTransmissionUnitSize = mtu
        self.maximumFlowWindowSize = window
        self.handshakeType = type
        self.srtSocketID = socketId
        self.synCookie = cookie
        self.peerIPAddress = data.subdata(in: 32..<Self.fixedSize)

        var extensions: [HandshakeExtensionTypes: Data] = [:]
        var offset = Self.fixedSize

        while let rawExtension = data.uint16(at: offset), let blocks = data.uint16(at: offset + 2) {
            let extensionType = HandshakeExtensionTypes(rawValue: rawExtension) ?? .none
            let extensionLength = Int(blocks) * 4
            offset += 4

            /// The length is attacker-controlled, so never read past the buffer.
            guard offset + extensionLength <= data.count else {
                return nil
            }

            extensions[extensionType] = data.subdata(in: offset..<(offset + extensionLength))
            offset += extensionLength
        }
        
        self.extensions = extensions
    }
    
    var isInductionRequest: Bool {
        hsVersion == .version4 &&
        encryptionField == 0 &&
        extensionField == 2 &&
        handshakeType == .induction &&
        srtSocketID != 0 &&
        synCookie == 0
    }
    
    var isInductionResponse: Bool {
        hsVersion == .version5 &&
        extensionField == 0x4A17 &&
        handshakeType == .induction &&
        srtSocketID != 0 &&
        synCookie != 0
    }
    
    /// A conclusion request always carries HSREQ; KMREQ and CONFIG are optional,
    /// so match on the HSREQ bit rather than on one exact extension field value.
    /// The request echoes back the cookie the listener handed out during induction.
    func isConclusionRequest(synCookie reference: UInt32) -> Bool {
        hsVersion == .version5 &&
        extensionField & UInt16(HandshakeExtensionFlagTypes.handshakeRequest.rawValue) != 0 &&
        handshakeType == .conclusion &&
        srtSocketID != 0 &&
        synCookie == reference &&
        extensions[.handshakeResponse] == nil
    }

    /// The listener answers with an HSRSP extension and no cookie, which is what
    /// separates a conclusion response from the request that provoked it.
    var isConclusionResponse: Bool {
        hsVersion == .version5 &&
        handshakeType == .conclusion &&
        srtSocketID != 0 &&
        extensions[.handshakeResponse] != nil
    }

}

extension SrtHandshake {
    init(
        hsVersion: HandshakeVersions,
        encryptionField: UInt16,
        extensionField: UInt16,
        initialPacketSequenceNumber: UInt32,
        maximumTransmissionUnitSize: UInt32,
        maximumFlowWindowSize: UInt32,
        handshakeType: HandshakeTypes,
        srtSocketID: UInt32,
        synCookie: UInt32,
        peerIPAddress: Data,
        extensions: [HandshakeExtensionTypes: Data] = [:]
    ) {
        self.hsVersion = hsVersion
        self.encryptionField = encryptionField
        self.extensionField = extensionField
        self.initialPacketSequenceNumber = initialPacketSequenceNumber
        self.maximumTransmissionUnitSize = maximumTransmissionUnitSize
        self.maximumFlowWindowSize = maximumFlowWindowSize
        self.handshakeType = handshakeType
        self.srtSocketID = srtSocketID
        self.synCookie = synCookie
        self.peerIPAddress = peerIPAddress
        self.extensions = extensions
    }
    
    /// The listener's answer to an induction request: version 5, the magic
    /// extension value, the cookie, and the key size it will require (0 for
    /// none). Key material itself only travels in the conclusion exchange.
    static func makeInductionResponse(
        srtSocketID: UInt32,
        initialPacketSequenceNumber: UInt32,
        synCookie: UInt32,
        peerIpAddress: Data,
        encryptionField: UInt16 = 0
    ) -> SrtHandshake {

        return SrtHandshake(
            hsVersion: .version5,
            encryptionField: encryptionField,
            extensionField: 0x4A17, // SRT Magic Value
            initialPacketSequenceNumber: initialPacketSequenceNumber,
            maximumTransmissionUnitSize: defaultMss,
            maximumFlowWindowSize: defaultFlowWindow,
            handshakeType: .induction,
            srtSocketID: srtSocketID,
            synCookie: synCookie,
            peerIPAddress: peerIpAddress
        )
    }

    /// Smallest MTU that still leaves room for an SRT header on top of UDP/IPv4.
    /// A peer advertising less than this would size payload buffers to nothing.
    static let minimumTransmissionUnitSize: UInt32 = 76

    /// Largest MTU worth honouring; beyond this a peer is asking us to allocate
    /// buffers out of proportion to any real path.
    static let maximumTransmissionUnitSize: UInt32 = 65536

    /// Payload bytes left once the UDP/IPv4 and SRT headers are accounted for.
    /// Our MSS, libsrt's default. The smaller of the two ends' is used.
    static let defaultMss: UInt32 = 1500
    /// The flow window we announce: libsrt's receive buffer, in packets.
    static let defaultFlowWindow: UInt32 = 8192

    /// The payload that fits an MSS: less the IPv4 and UDP headers and SRT's
    /// own, and never more than the 1316 of live mode.
    static func payloadSize(forMss mss: UInt32) -> Int {
        max(0, min(1316, Int(mss) - 28 - 16))
    }

    /// Peer-supplied transmission parameters have to be usable before anything
    /// sizes a buffer from them. The initial sequence number and the flow
    /// window follow libsrt's CHandShake::valid(): a window of fewer than two
    /// packets is refused, and so is a sequence number of 0x7FFFFFFF as well
    /// as anything above it. Above it there are no packets, and a socket
    /// that waits for one never delivers anything.
    var hasUsableTransmissionParameters: Bool {
        maximumTransmissionUnitSize >= Self.minimumTransmissionUnitSize &&
        maximumTransmissionUnitSize <= Self.maximumTransmissionUnitSize &&
        maximumFlowWindowSize >= 2 &&
        initialPacketSequenceNumber < SrtSequence.maximum
    }

    /// SRT version this package advertises, formed as major * 0x10000 + minor * 0x100 + patch.
    /// Tracks libsrt 1.5.7 (2026-08-27).
    static let srtLibraryVersion: UInt32 = 0x00010507

    /// The flags we send, as libsrt sends them in live mode; see SrtHandshakeFlags.live.
    static let defaultSrtFlags: UInt32 = SrtHandshakeFlags.live.rawValue

    /// Latency budget in milliseconds.

    /// The extension field is a bitmap of which extension groups follow, so it has
    /// to be derived from the extensions actually being sent rather than hardcoded.
    static func extensionField(for extensions: [HandshakeExtensionTypes: Data]) -> UInt16 {

        var field: UInt32 = 0

        for type in extensions.keys {
            switch type {
            case .handshakeRequest, .handshakeResponse:
                field |= HandshakeExtensionFlagTypes.handshakeRequest.rawValue
            case .keyMaterialRequest, .keyMaterialResponse:
                field |= HandshakeExtensionFlagTypes.keyMaterialRequest.rawValue
            case .streamId, .congestionControl, .filterControl, .groupControl:
                field |= HandshakeExtensionFlagTypes.configuration.rawValue
            case .none:
                break
            }
        }

        return UInt16(field)
    }

    static func makeConclusionRequest(
        srtSocketID: UInt32,
        initialPacketSequenceNumber: UInt32,
        synCookie: UInt32,
        peerIpAddress: Data,
        extensions: [HandshakeExtensionTypes: Data],
        encryptionField: UInt16 = 0
    ) -> SrtHandshake {

        return SrtHandshake(
            hsVersion: .version5,
            encryptionField: encryptionField,
            extensionField: extensionField(for: extensions),
            initialPacketSequenceNumber: initialPacketSequenceNumber,
            maximumTransmissionUnitSize: defaultMss,
            maximumFlowWindowSize: defaultFlowWindow,
            handshakeType: .conclusion,
            srtSocketID: srtSocketID,
            synCookie: synCookie,
            peerIPAddress: peerIpAddress,
            extensions: extensions
        )
    }

    /// The Handshake Extension Message MUST be present in the conclusion response,
    /// carried as HSRSP. The response does not echo the cookie back.
    ///
    /// HSRSP carries the latency both ways as the responder settled it: RCV is
    /// what we receive with, SND what the initiator receives with.
    internal static func makeConclusionResponse(
        srtSocketID: UInt32,
        initialPacketSequenceNumber: UInt32,
        synCookie: UInt32,
        peerIpAddress: Data,
        latency: NegotiatedLatency,
        maximumTransmissionUnitSize: UInt32 = defaultMss,
        keyMaterialResponse: Data? = nil,
        encryptionField: UInt16 = 0
    ) -> SrtHandshake {

        let hsrsp = HandshakeExtensionMessage(
            srtVersion: Self.srtLibraryVersion,
            srtFlags: Self.defaultSrtFlags,
            receiverTsbpdDelay: latency.receive,
            senderTsbpdDelay: latency.peer
        )

        var extensions: [HandshakeExtensionTypes: Data] = [.handshakeResponse: hsrsp.data]
        if let keyMaterialResponse {
            extensions[.keyMaterialResponse] = keyMaterialResponse
        }

        return SrtHandshake(
            hsVersion: .version5,
            encryptionField: encryptionField,
            extensionField: extensionField(for: extensions),
            initialPacketSequenceNumber: initialPacketSequenceNumber,
            maximumTransmissionUnitSize: maximumTransmissionUnitSize,
            maximumFlowWindowSize: defaultFlowWindow,
            handshakeType: .conclusion,
            srtSocketID: srtSocketID,
            synCookie: 0,
            peerIPAddress: peerIpAddress,
            extensions: extensions
        )
    }

}

extension SrtHandshake {

    /// Rendezvous opener: HSv5, our advertised key size, no extension flags
    /// (not the magic value -- libsrt does not parse a wave that carries it),
    /// and our cookie for the contest.
    static func makeWaveAHand(srtSocketID: UInt32, initialPacketSequenceNumber: UInt32, cookie: UInt32,
                              peerIpAddress: Data, encryptionField: UInt16 = 0) -> SrtHandshake {
        SrtHandshake(
            hsVersion: .version5,
            encryptionField: encryptionField,
            extensionField: 0,
            initialPacketSequenceNumber: initialPacketSequenceNumber,
            maximumTransmissionUnitSize: defaultMss,
            maximumFlowWindowSize: defaultFlowWindow,
            handshakeType: .waveAHand,
            srtSocketID: srtSocketID,
            synCookie: cookie,
            peerIPAddress: peerIpAddress
        )
    }

    /// Rendezvous closer from the initiator: no extensions, nothing to negotiate.
    static func makeAgreement(srtSocketID: UInt32, initialPacketSequenceNumber: UInt32, peerIpAddress: Data) -> SrtHandshake {
        SrtHandshake(
            hsVersion: .version5,
            encryptionField: 0,
            extensionField: 0,
            initialPacketSequenceNumber: initialPacketSequenceNumber,
            maximumTransmissionUnitSize: defaultMss,
            maximumFlowWindowSize: defaultFlowWindow,
            handshakeType: .agreement,
            srtSocketID: srtSocketID,
            synCookie: 0,
            peerIPAddress: peerIpAddress
        )
    }

    static func makeInductionRequest(
        srtSocketID: UInt32,
        initialPacketSequenceNumber: UInt32 = 0,
        serverIpAddress: Data
    ) -> SrtHandshake {

        return SrtHandshake(
            hsVersion: .version4,
            encryptionField: 0,
            extensionField: 2,
            initialPacketSequenceNumber: initialPacketSequenceNumber,
            maximumTransmissionUnitSize: defaultMss,
            maximumFlowWindowSize: defaultFlowWindow,
            handshakeType: .induction,
            srtSocketID: srtSocketID,
            synCookie: 0,
            peerIPAddress: serverIpAddress
        )
    }

}

extension SrtHandshake {
    /// SRT version formed as major * 0x10000 + minor * 0x100 + patch
    var srtVersion: UInt32? {
        if let data = extensions[.handshakeRequest], data.count >= 4 {
            return data.prefix(4).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
        } else if let data = extensions[.handshakeResponse], data.count >= 4 {
            return data.prefix(4).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
        }
        return nil
    }
    
    /// SRT configuration flags
    var srtFlags: UInt32? {
        if let data = extensions[.handshakeRequest], data.count >= 8 {
            return data.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
        } else if let data = extensions[.handshakeResponse], data.count >= 8 {
            return data.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
        }
        return nil
    }
    
    /// Receiver's TSBPD delay in milliseconds
    var receiverTsbpdDelay: UInt16? {
        if let data = extensions[.handshakeRequest], data.count >= 10 {
            return data.subdata(in: 8..<10).withUnsafeBytes { $0.load(as: UInt16.self) }.bigEndian
        } else if let data = extensions[.handshakeResponse], data.count >= 10 {
            return data.subdata(in: 8..<10).withUnsafeBytes { $0.load(as: UInt16.self) }.bigEndian
        }
        return nil
    }
    
    /// Sender's TSBPD delay in milliseconds
    var senderTsbpdDelay: UInt16? {
        if let data = extensions[.handshakeRequest], data.count >= 12 {
            return data.subdata(in: 10..<12).withUnsafeBytes { $0.load(as: UInt16.self) }.bigEndian
        } else if let data = extensions[.handshakeResponse], data.count >= 12 {
            return data.subdata(in: 10..<12).withUnsafeBytes { $0.load(as: UInt16.self) }.bigEndian
        }
        return nil
    }
    
    /// Version of the key material request
    var keyMaterialVersion: UInt32? {
        if let data = extensions[.keyMaterialRequest], data.count >= 4 {
            return data.prefix(4).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
        }
        return nil
    }
    
    /// Encryption type of the key material request
    var keyMaterialEncryptionType: UInt32? {
        if let data = extensions[.keyMaterialRequest], data.count >= 8 {
            return data.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
        }
        return nil
    }
    
    /// Length of the key in the key material request
    var keyMaterialKeyLength: UInt16? {
        if let data = extensions[.keyMaterialRequest], data.count >= 10 {
            return data.subdata(in: 8..<10).withUnsafeBytes { $0.load(as: UInt16.self) }.bigEndian
        }
        return nil
    }
    
    /// Type of key wrap in the key material request
    var keyMaterialWrapType: UInt16? {
        if let data = extensions[.keyMaterialRequest], data.count >= 12 {
            return data.subdata(in: 10..<12).withUnsafeBytes { $0.load(as: UInt16.self) }.bigEndian
        }
        return nil
    }
    
    /// Encrypted key in the key material request
    var keyMaterialEncryptedKey: Data? {
        if let data = extensions[.keyMaterialRequest], data.count > 12 {
            return data.subdata(in: 12..<data.count)
        }
        return nil
    }
    
    /// libsrt copies byte-array extensions (stream id, key material) through a
    /// 32-bit host-to-network conversion, which on a little-endian host reverses
    /// the bytes within every word. It is its own inverse.
    static func wordReversed(_ data: Data) -> Data {
        var out = Data(capacity: data.count)
        let whole = data.count - data.count % 4
        for start in stride(from: 0, to: whole, by: 4) {
            out.append(contentsOf: data[data.startIndex + start ..< data.startIndex + start + 4].reversed())
        }
        out.append(data.suffix(from: data.startIndex + whole))
        return out
    }

    /// Key material goes on the wire as haicrypt lays it out -- libsrt does not
    /// word-reverse it the way it does the stream id. A message that only
    /// parses word-reversed is accepted anyway and noted, so a peer that does
    /// it the other way still connects and the difference is visible.
    static func keyMaterial(_ raw: Data) -> Data? {
        if raw.count == 4 { return raw }
        if raw.count > 3, raw[raw.startIndex] == KeyMaterialFrame.version << 4 | KeyMaterialFrame.packetType,
           raw[raw.startIndex + 1] == 0x20, raw[raw.startIndex + 2] == 0x29 {
            return raw
        }
        let reversed = wordReversed(raw)
        if reversed.count > 3, reversed[0] == KeyMaterialFrame.version << 4 | KeyMaterialFrame.packetType,
           reversed[1] == 0x20, reversed[2] == 0x29 {
            return reversed
        }
        return raw
    }

    var keyMaterialRequest: Data? {
        extensions[.keyMaterialRequest].flatMap(Self.keyMaterial)
    }

    var keyMaterialResponse: Data? {
        extensions[.keyMaterialResponse].flatMap(Self.keyMaterial)
    }

    /// StreamID is used to identify a path. libsrt stores it as 32-bit words with
    /// the bytes reversed inside each word, zero padded to a word boundary, so the
    /// reversal has to be undone before the bytes read as text.
    var streamId: String? {
        extensions[.streamId].flatMap(Self.wordReversedText)
    }

    /// The congestion controller the peer asks for, stored the same way as
    /// the stream ID: "live", or "file" for file transfer.
    var congestionControl: String? {
        extensions[.congestionControl].flatMap(Self.wordReversedText)
    }

    private static func wordReversedText(_ encoded: Data) -> String? {
        guard !encoded.isEmpty else { return nil }

        var bytes = Data(capacity: encoded.count)
        for start in stride(from: 0, to: encoded.count - (encoded.count % 4), by: 4) {
            bytes.append(contentsOf: encoded[encoded.startIndex + start ..< encoded.startIndex + start + 4].reversed())
        }

        /// Trailing padding is zero bytes, and a short id leaves them inside the word.
        while bytes.last == 0 {
            bytes.removeLast()
        }

        return String(data: bytes, encoding: .utf8)
    }

    /// Type of filter control
    var filterControlType: UInt32? {
        if let data = extensions[.filterControl], data.count >= 4 {
            return data.prefix(4).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
        }
        return nil
    }
    
    /// Information for filter control
    var filterControlInfo: Data? {
        if let data = extensions[.filterControl], data.count > 4 {
            return data.subdata(in: 4..<data.count)
        }
        return nil
    }
    
    /// Group ID
    var groupId: UInt32? {
        if let data = extensions[.groupControl], data.count >= 4 {
            return data.prefix(4).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
        }
        return nil
    }
    
    /// Flags for group control
    var groupFlags: UInt32? {
        if let data = extensions[.groupControl], data.count >= 8 {
            return data.subdata(in: 4..<8).withUnsafeBytes { $0.load(as: UInt32.self) }.bigEndian
        }
        return nil
    }
    
}

extension SrtHandshake {

    /// Why the peer refused, when this handshake is a refusal.
    var rejectReason: SrtRejectReason? {
        if case .rejection(let reason) = handshakeType { return reason }
        return nil
    }

    /// A refusal: the 48 bytes of a handshake with no extensions, its type
    /// 1000 plus the reason, as libsrt answers a caller it will not take.
    static func makeRejection(reason: SrtRejectReason, srtSocketID: UInt32, synCookie: UInt32, peerIpAddress: Data) -> SrtHandshake {
        SrtHandshake(
            hsVersion: .version5,
            encryptionField: 0,
            extensionField: 0,
            initialPacketSequenceNumber: 0,
            maximumTransmissionUnitSize: defaultMss,
            maximumFlowWindowSize: defaultFlowWindow,
            handshakeType: .rejection(reason),
            srtSocketID: srtSocketID,
            synCookie: synCookie,
            peerIPAddress: peerIpAddress
        )
    }
}

extension SrtHandshake {

    /// The oldest peer libsrt 1.5.7 takes: 1.3.0, the first with version 5 handshakes.
    static let minimumPeerVersion: UInt32 = 0x010300

    /// What libsrt would refuse this peer for, or nil to accept it
    /// (processSrtMsg_HSREQ, interpretSrtHandshake). `block` is the one that
    /// must be there: HSREQ from an initiator, HSRSP from a responder. Then a
    /// version before 1.3.0, stream mode, a congestion controller other than
    /// live, and a packet filter or group, which this library does not do.
    func refusal(expecting block: HandshakeExtensionTypes) -> SrtRejectReason? {
        guard let message = extensions[block], message.count >= 12 else { return .rogue }
        guard let version = srtVersion, version >= Self.minimumPeerVersion else { return .rogue }
        if SrtHandshakeFlags(rawValue: srtFlags ?? 0).contains(.stream) { return .messageApi }
        if extensions[.congestionControl] != nil, congestionControl != "live" { return .congestion }
        if extensions[.filterControl] != nil { return .filter }
        if extensions[.groupControl] != nil { return .group }
        return nil
    }
}

/// Latency both ways, as libsrt settles it in the handshake: what we receive
/// with, and what the peer receives with.
struct NegotiatedLatency: Equatable {
    var receive: UInt16
    var peer: UInt16

    /// SRTO_LATENCY's default.
    static let defaultMilliseconds: UInt16 = 120

    /// Before a handshake has said otherwise: our own latency both ways.
    init(own: UInt16) {
        receive = own
        peer = own
    }

    init(receive: UInt16, peer: UInt16) {
        self.receive = receive
        self.peer = peer
    }

    /// The responder's side, libsrt's processSrtMsg_HSREQ: each direction
    /// takes the larger of our latency and what the initiator declared for
    /// it. Its SND is what it sends with, so what we receive with; its RCV is
    /// what it receives with.
    static func responding(own: UInt16, to request: SrtHandshake) -> NegotiatedLatency {
        NegotiatedLatency(receive: max(own, request.senderTsbpdDelay ?? 0),
                          peer: max(own, request.receiverTsbpdDelay ?? 0))
    }

    /// The initiator's side, processSrtMsg_HSRSP: the responder's answer
    /// stands. Its RCV is what it receives with; its SND is what we do.
    static func initiating(own: UInt16, from response: SrtHandshake) -> NegotiatedLatency {
        NegotiatedLatency(receive: response.senderTsbpdDelay ?? own,
                          peer: response.receiverTsbpdDelay ?? own)
    }
}
