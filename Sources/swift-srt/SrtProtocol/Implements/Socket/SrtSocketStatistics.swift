//
//  SrtSocketStatistics.swift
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

/// Everything the receiver reports about one socket.
public struct SrtSocketStatistics: Sendable, Equatable {
    public var buffer = SrtReceiveStatistics()
    /// Events rejected at admission because the socket's owner fell behind.
    public var inboxDropped = 0
    public var send = SrtSendStatistics()
    public var acksReceived = 0
    /// ACKs that arrived and were not applied: a size libsrt refuses, or a
    /// sequence number outside what we have sent.
    public var acksIgnored = 0
    public var naksReceived = 0
    /// NAKs whose loss list was cut short at an entry that cannot be true.
    public var naksIgnored = 0
    public var ackAcksSent = 0
    public var dropRequestsSent = 0
    public var keepAlivesSent = 0
    public var peerRttMicroseconds: UInt32 = 0
    public var peerAvailableBuffer: UInt32 = 0
    public var flowWindowDrops = 0
    /// Actual paced data transmissions, including repairs.
    public var pacedPacketsSent = 0
    public var pacingQueued = 0
    public var pacingExpired = 0
    public var pacingRejected = 0
    /// Packets sent again without a NAK: the tail of a burst the peer had
    /// gone quiet on, which it could not have asked for.
    public var tailRetransmissions = 0
    public var encryptedPackets = 0
    public var decryptedPackets = 0
    public var undecryptablePackets = 0
    public var keyRefreshes = 0
    public var keyMaterialSent = 0
    public var keyMaterialReceived = 0
    public var keyMaterialRejected = 0
    public var rttMicroseconds: UInt32 = 0
    public var rttVarianceMicroseconds: UInt32 = 0
    public var latencyMicroseconds: UInt32 = 0
    public var acksSent = 0
    /// Full ACKs sent again on a copy of a packet already held, so a peer
    /// that missed the first one hears it.
    public var acksRepeated = 0
    public var lightAcksSent = 0
    public var naksSent = 0
    public var ackAcksReceived = 0
    public var keepAlivesReceived = 0
    public var dropRequestsReceived = 0
    public var receiveRatePacketsPerSecond = 0
    public var receiveRateBytesPerSecond = 0
    public var ticks = 0
    public var ticksWithNothingToAck = 0
    public var driftMicroseconds: Int32 = 0
    public var driftCorrections = 0
}

/// What the receive buffer counts: packets in, their fate, and bytes.
public struct SrtReceiveStatistics: Sendable, Equatable {
        public var received = 0
        public var retransmitted = 0
        public var duplicates = 0
        public var belated = 0
        public var overflowed = 0
        public var lost = 0
        public var dropped = 0
        public var delivered = 0
        public var bytesReceived = 0
        public var bytesDelivered = 0
}

/// What the send buffer counts: packets out, retransmitted, acknowledged or
/// dropped, and bytes.
public struct SrtSendStatistics: Sendable, Equatable {
        public var sent = 0
        public var retransmitted = 0
        public var acknowledged = 0
        public var dropped = 0
        public var bytesSent = 0
        public var bytesRetransmitted = 0
        public var nakReferencesUnknown = 0
        public var retransmissionsSuppressed = 0
}
