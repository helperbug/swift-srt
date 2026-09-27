//
//  NWEndpoint+SRT.swift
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

extension NWEndpoint {

    /// True for an IPv4 or IPv6 address and port, not a name.
    var isAddress: Bool {
        guard case .hostPort(let host, _) = self else { return false }
        return host.addressBytes != nil
    }

    /// An IPv4 peer reached through an IPv6 socket, as plain IPv4, so the
    /// same peer is described the same way whichever socket it came in on.
    var unmapped: NWEndpoint {
        guard case .hostPort(let host, let port) = self else { return self }
        return .hostPort(host: host.unmapped, port: port)
    }

    /// The host part, as a handshake carries it.
    var handshakeAddress: Data {
        guard case .hostPort(let host, _) = self else { return Data(count: 16) }
        return host.handshakeAddress
    }

    /// Both address and port, raw, for hashing.
    var cookieBytes: Data {
        guard case .hostPort(let host, let port) = self else { return Data("\(self)".utf8) }
        var bytes = host.addressBytes ?? Data("\(host)".utf8)
        withUnsafeBytes(of: port.rawValue.bigEndian) { bytes.append(contentsOf: $0) }
        return bytes
    }
}

extension NWEndpoint.Host {

    /// A host as given by a user: a name, an IPv4 address, or an IPv6
    /// address with or without the brackets a URL puts around it.
    init(userText text: String) {
        if text.hasPrefix("["), text.hasSuffix("]") {
            self.init(String(text.dropFirst().dropLast()))
        } else {
            self.init(text)
        }
    }

    var addressBytes: Data? {
        switch self {
        case .ipv4(let address): address.rawValue
        case .ipv6(let address): address.rawValue
        default: nil
        }
    }

    var isIPv6: Bool {
        if case .ipv6 = self { true } else { false }
    }

    var unmapped: NWEndpoint.Host {
        guard case .ipv6(let address) = self, address.isIPv4Mapped, let ipv4 = address.asIPv4 else { return self }
        return .ipv4(ipv4)
    }

    /// The handshake's peer address field: 16 bytes, an IPv4 address in the
    /// first four and zeros after, each 32-bit word with its bytes reversed.
    /// That is libsrt's CIPAddress::ntop followed by the network-order
    /// conversion of the whole handshake.
    var handshakeAddress: Data {
        var bytes = addressBytes ?? Data()
        bytes.append(Data(count: 16 - bytes.count))
        var field = Data(capacity: 16)
        for word in stride(from: 0, to: 16, by: 4) {
            field.append(contentsOf: bytes[word..<word + 4].reversed())
        }
        return field
    }
}
