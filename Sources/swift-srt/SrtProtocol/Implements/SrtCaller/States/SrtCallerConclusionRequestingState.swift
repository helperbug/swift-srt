//
//  SrtCallerConclusionRequestingState.swift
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

struct SrtCallerConclusionRequestingState: SrtCallerState {
    var name: SrtCallerStates = .conclusionRequesting

    func handleHandshake(_ context: SrtCallerContext, handshake: SrtHandshake) {
        
        /// The listener replies with a conclusion response carrying HSRSP -- not with
        /// another conclusion request.
        if let reason = handshake.rejectReason {
            context.fail(reason)
            return
        }
        /// A repeated induction response, or anything else that is not the
        /// answer, is a stray or a duplicate: drop it and keep waiting.
        guard handshake.isConclusionResponse else { return }

        guard handshake.hasUsableTransmissionParameters else {

            context.fail(.rogue)
            return

        }

        /// Refusing an answer that is otherwise sound is said with a SHUTDOWN
        /// to the listener's new socket, as libsrt's startConnect does.
        if let reason = handshake.refusal(expecting: .handshakeResponse) {
            context.refuse(reason, to: handshake.srtSocketID)
            return
        }

        context.apply(handshake: handshake)

        /// Our key material must come back verbatim; four bytes is a refusal.
        if let encryption = context.encryption {
            guard let response = handshake.keyMaterialResponse else {
                context.refuse(.unsecure, to: handshake.srtSocketID)
                return
            }
            if case .failure(let error) = encryption.accept(keyMaterialResponse: response) {
                context.refuse(SrtRejectReason(error), to: handshake.srtSocketID)
                return
            }
        }

        /// The peer's socket only exists once it accepts, so this response is
        /// the first packet that can carry its real ID. libsrt's induction
        /// response echoes the caller's own ID there, so trusting that would
        /// address every reply to ourselves.
        context.peerSocketID = handshake.srtSocketID

        let state = context.set(newState: .active)
        state.auto(context)
        
    }
}
