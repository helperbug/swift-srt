//
//  SrtListenerActiveState.swift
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

struct SrtListenerActiveState: SrtListenerState {
    
    let name: SrtListenerStates = .active

    /// The connection is established and this machine is done. A repeated
    /// conclusion request never reaches it: the connection answers it from
    /// the socket's stored response. A late induction request is a replay and
    /// may not roll the connection back or build a second socket.
    func handleHandshake(_ context: SrtListenerContext, handshake: SrtHandshake) { }
    
}
