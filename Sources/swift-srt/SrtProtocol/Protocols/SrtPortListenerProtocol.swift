//
//  SrtPortListenerProtocol.swift
//  swift-srt
//
//  Created by Ben Waidhofer on 5/25/2024.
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

public protocol SrtPortListenerProtocol: AnyObject, Sendable {

    /// The one local address listened on, or nil for every address.
    var localAddress: String? { get }
    var port: NWEndpoint.Port { get }
    var states: AsyncStream<SrtPortListenerStates> { get }
    /// The state now: `.ready` once the port is bound.
    var listenerState: SrtPortListenerStates { get }

    func close()

}
