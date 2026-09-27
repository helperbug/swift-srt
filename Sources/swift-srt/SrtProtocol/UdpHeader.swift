//
//  UdpHeader.swift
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

/// The two ends of one UDP flow, the same way round in every role: `local`
/// is this machine and `remote` the peer. The manager keys its flows by it.
public struct UdpHeader: Hashable, Sendable {
    public let local: NWEndpoint
    public let remote: NWEndpoint

    public init(local: NWEndpoint, remote: NWEndpoint) {
        self.local = local
        self.remote = remote
    }

    /// The SYN cookie a listener hands this flow: the 64-second time bucket,
    /// and a hash of both ends and the bucket, as libsrt's bake() makes it.
    var cookie: UInt32 {
        let bucket = UInt8((UInt32(Date().timeIntervalSince1970) / 64) % 32)
        let mss: UInt32 = 5

        var bytes = Data()
        bytes.append(local.cookieBytes)
        bytes.append(remote.cookieBytes)
        bytes.append(bucket)

        let hash = SHA256.hash(data: bytes).prefix(3).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return UInt32(bucket) << 27 | mss << 24 | hash
    }

    public static var blank: UdpHeader {
        let nowhere = NWEndpoint.hostPort(host: .ipv4(.any), port: 0)
        return UdpHeader(local: nowhere, remote: nowhere)
    }
}
