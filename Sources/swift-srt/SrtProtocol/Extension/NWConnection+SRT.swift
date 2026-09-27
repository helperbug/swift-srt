//
//  NWConnection+SRT.swift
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

import Network

extension NWConnection {

    /// This flow's two ends, once its path is known. A peer called by name
    /// is read from the path, which has the address it resolved to. Nil
    /// while either end is not yet an IPv4 or IPv6 address.
    func makeUdpHeader() -> UdpHeader? {
        guard let path = currentPath, let local = path.localEndpoint?.unmapped, local.isAddress else { return nil }
        let remote = (path.remoteEndpoint ?? endpoint).unmapped
        guard remote.isAddress else { return nil }
        return UdpHeader(local: local, remote: remote)
    }
}
