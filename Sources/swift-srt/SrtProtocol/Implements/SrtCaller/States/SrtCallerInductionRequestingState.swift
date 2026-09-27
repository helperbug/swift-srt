//
//  SrtCallerInductionRequestingState.swift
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

struct SrtCallerInductionRequestingState: SrtCallerState {
    var name: SrtCallerStates = .inductionRequesting

    func handleHandshake(_ context: SrtCallerContext, handshake: SrtHandshake) {
        
        if let reason = handshake.rejectReason {
            context.fail(reason)
            return
        }
        /// Anything else well formed is a stray or a duplicate: drop it and
        /// keep waiting. Only a refusal ends the attempt.
        guard handshake.isInductionResponse else { return }

        guard handshake.hasUsableTransmissionParameters else {

            context.fail(.rogue)
            return

        }

        /// Carry the cookie and the listener's socket ID into the conclusion phase.
        context.synCookie = handshake.synCookie
        context.peerSocketID = handshake.srtSocketID
        /// A listener with a key length configured says so here; 0 says nothing.
        context.advertisedKeyLength = SrtKeyLength(encryptionField: handshake.encryptionField)

        let state = context.set(newState: .inducted)
        state.auto(context)
        
    }
    
}
