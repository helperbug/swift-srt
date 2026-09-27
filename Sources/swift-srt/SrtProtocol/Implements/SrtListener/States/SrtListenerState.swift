//
//  SrtListenerState.swift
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

// MARK: Listener State Protocol

protocol SrtListenerState {
    
    var name: SrtListenerStates { get }
    
    func handleHandshake(_ context: SrtListenerContext, handshake: SrtHandshake) -> Void
    func auto(_ context: SrtListenerContext) -> Void
    
}

// MARK: Defaults

extension SrtListenerState {

    /// Most states have nothing to do on entry.
    func auto(_ context: SrtListenerContext) { }

    /// Handshakes arrive from the network, so an unexpected one in any state is
    /// a packet to drop -- never a reason to trap.
    func handleHandshake(_ context: SrtListenerContext, handshake: SrtHandshake) {

    }
    
}
