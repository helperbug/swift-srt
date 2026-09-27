//
//  ConnectionReadyState.swift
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

struct ConnectionReadyState: ConnectionState {

    let name: ConnectionStates = .ready

    func onStateChanged(_ confined: inout ConnectionContext.Confined, _ context: ConnectionContext, state: NWConnection.State) -> SrtSocket? {

        switch state {
        case .failed(let error):
            context.log(.error, "Connection failed: \(error)")
            confined.closeReason = .transportFailed(error)
            return confined.set(.failed).auto(&confined, context)

        case .cancelled:
            context.log(.debug, "Connection cancelled")
            return confined.set(.cancelled).auto(&confined, context)

        default:
            context.log(.debug, "Unexpected change while ready: \(state)")
            return nil
        }
    }

    func auto(_ confined: inout ConnectionContext.Confined, _ context: ConnectionContext) -> SrtSocket? {
        context.receiveNextMessage()
        confined.ticker = context.makeTicker()
        /// Every flow starts with a handshake to finish, whichever side began it.
        confined.handshakeDeadline = .now + context.handshakeTimeout

        /// A caller or rendezvous asked to start before the socket was up: go now.
        switch confined.pendingStart {
        case .call(let streamId): return context.beginCallerHandshake(streamId: streamId, &confined)
        case .rendezvous(let streamId): return context.beginRendezvous(streamId: streamId, &confined)
        case nil: return nil
        }
    }
}
