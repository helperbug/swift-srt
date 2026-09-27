//
//  SrtListenerInductionRespondingState.swift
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

struct SrtListenerInductionRespondingState: SrtListenerState {
    
    let name: SrtListenerStates = .inductionResponding
    
    func handleHandshake(_ context: SrtListenerContext, handshake: SrtHandshake) {

        /// A repeated induction request means our response was lost in flight.
        if handshake.isInductionRequest {

            context.set(newState: .induced).auto(context)
            return

        }

        guard handshake.isConclusionRequest(synCookie: context.synCookie) else {

            /// A mismatched cookie is a forged or stale packet. Drop it and stay
            /// put; tearing the listener down here would let any peer cancel a
            /// handshake in progress.
            return

        }

        guard handshake.hasUsableTransmissionParameters else {
            return

        }

        /// A peer libsrt would not take is refused, and told why.
        if let reason = handshake.refusal(expecting: .handshakeRequest) {
            context.refuse(reason)
            return
        }

        context.apply(handshake: handshake)

        /// The application decides, knowing the stream ID, before any keys
        /// are looked at -- libsrt runs its listen callback at the same point.
        if let accept = context.accept {
            let request = SrtConnectionRequest(streamId: handshake.streamId, remoteEndpoint: context.remoteEndpoint)
            switch accept(request) {
            case .accept(let passphrase):
                context.use(passphrase: passphrase)
            case .reject(let reason):
                context.refuse(reason)
                return
            }
        }

        /// Key exchange, as libsrt's enforced encryption: a caller must offer
        /// keys exactly when we require them, and they must unwrap. Otherwise
        /// it is refused on the wire -- 1011 for a passphrase on one side
        /// only, 1010 for a wrong one.
        if let request = handshake.keyMaterialRequest {
            switch SrtEncryption.respond(toKeyMaterial: request, passphrase: context.passphrase) {
            case .success(let encryption):
                context.install(encryption: encryption)
            case .failure(let error):
                context.refuse(SrtRejectReason(error))
                return
            }
        } else if context.passphrase != nil {
            context.refuse(.unsecure)
            return
        }

        context.set(newState: .inducted).auto(context)
        
    }
    
}
