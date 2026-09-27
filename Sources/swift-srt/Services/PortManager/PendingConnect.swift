//
//  PendingConnect.swift
//  swift-srt
//
//  One connect or rendezvous waiting for its answer: the socket, or why
//  there will be none. The wait begins before the connection starts, so an
//  answer never arrives with no one waiting for it. The first answer wins;
//  a socket that turns up after a failure is closed.
//

import Foundation
import Synchronization

final class PendingConnect: Sendable {

    private struct State {
        var continuation: CheckedContinuation<SrtSocket, any Error>?
        /// A failure that came before the wait began: a cancelled task.
        var error: SrtError?
    }

    private let state = Mutex(State())
    private let flow = Mutex<ConnectionContext?>(nil)

    /// The flow the handshake runs on, once there is one.
    var context: ConnectionContext? {
        get { flow.withLock { $0 } }
        set { flow.withLock { $0 = newValue } }
    }

    /// Waits for the answer. `start` runs once the wait is in place.
    func wait(starting start: @Sendable () -> Void) async throws -> sending SrtSocket {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SrtSocket, any Error>) in
                let early = state.withLock { state -> SrtError? in
                    if let error = state.error { return error }
                    state.continuation = continuation
                    return nil
                }
                if let early {
                    continuation.resume(throwing: early)
                } else {
                    start()
                }
            }
        } onCancel: {
            fail(.cancelled)
        }
    }

    func succeed(_ socket: sending SrtSocket) {
        guard let continuation = state.withLock({ $0.continuation.take() }) else {
            socket.close()
            return
        }
        continuation.resume(returning: socket)
    }

    func fail(_ error: SrtError) {
        let continuation = state.withLock { state -> CheckedContinuation<SrtSocket, any Error>? in
            guard let continuation = state.continuation.take() else {
                state.error = state.error ?? error
                return nil
            }
            return continuation
        }
        continuation?.resume(throwing: error)
    }
}
