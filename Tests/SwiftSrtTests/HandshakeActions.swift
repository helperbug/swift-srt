import Foundation
@testable import SwiftSrt

/// Test-side view of what a handshake machine asked for.
struct Exchanged {
    let destinationSocketID: UInt32
    let handshake: SrtHandshake
}

extension Array where Element == HandshakeAction {

    /// Everything sent, in order, including the reply that goes out with a
    /// new socket.
    var sent: [Exchanged] {
        compactMap { action in
            let packet: SrtPacket, contents: Data
            switch action {
            case .send(let header, let body): (packet, contents) = (header, body)
            case .socketCreated(_, let reply?): (packet, contents) = reply
            default: return nil
            }
            guard let handshake = SrtHandshake(data: contents) else { return nil }
            return Exchanged(destinationSocketID: packet.destinationSocketID, handshake: handshake)
        }
    }

    var failures: [SrtRejectReason] {
        compactMap { action in
            guard case .failed(let reason) = action else { return nil }
            return reason
        }
    }

    var sockets: [SrtSocketContext] {
        compactMap { action in
            guard case .socketCreated(let engine, _) = action else { return nil }
            return engine
        }
    }
}

extension SrtOptions {
    /// Options with the few settings the tests vary.
    static func testing(passphrase: String? = nil, streamId: String? = nil, latency: Duration? = nil) -> SrtOptions {
        var options = SrtOptions()
        options.passphrase = passphrase
        options.streamId = streamId
        if let latency { options.latency = latency }
        return options
    }
}
