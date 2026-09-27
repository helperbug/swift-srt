//
//  SrtPortListenerContext.swift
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
import Synchronization

/// Owns the NWListener for one UDP port, and hands each flow it accepts to
/// a ConnectionContext of its own.
final class SrtPortListenerContext: SrtPortListenerProtocol, Sendable {

    /// The one local address listened on, or nil for every address, IPv4
    /// and IPv6.
    let localAddress: String?
    let port: NWEndpoint.Port
    let states: AsyncStream<SrtPortListenerStates>
    let options: SrtOptions
    let accept: (@Sendable (SrtConnectionRequest) -> SrtAcceptDecision)?
    /// Every socket a caller brings up here goes to this.
    let onSocket: @Sendable (sending SrtSocket) -> Void

    let queue: DispatchQueue
    let logService: LogServiceProtocol
    let managerService: SrtPortManagerService

    private let stateContinuation: AsyncStream<SrtPortListenerStates>.Continuation

    struct Confined {
        var listener: NWListener?
        var state: SrtPortListenerState = SrtPortListenerNoneState()
        /// Set by close; a retry scheduled before it does nothing.
        var closed = false
    }

    private let confined = Mutex(Confined())

    static var parameters: NWParameters {
        let srtProtocol = NWProtocolFramer.Options(definition: SrtProtocolFramer.definition)
        let parameters = NWParameters(dtls: nil, udp: NWProtocolUDP.Options())
        parameters.defaultProtocolStack.applicationProtocols.insert(srtProtocol, at: 0)
        return parameters
    }

    /// A listener on every local address, or on `localAddress` alone.
    func makeListener() throws -> NWListener {
        let parameters = Self.parameters
        guard let localAddress else {
            return try NWListener(using: parameters, on: port)
        }
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(userText: localAddress), port: port)
        parameters.allowLocalEndpointReuse = true
        return try NWListener(using: parameters)
    }

    init(localAddress: String? = nil,
                port: NWEndpoint.Port,
                options: SrtOptions = SrtOptions(),
                accept: (@Sendable (SrtConnectionRequest) -> SrtAcceptDecision)? = nil,
                onSocket: @escaping @Sendable (sending SrtSocket) -> Void,
                logService: LogServiceProtocol,
                managerService: SrtPortManagerService) {

        self.localAddress = localAddress
        self.port = port
        self.options = options
        self.accept = accept
        self.onSocket = onSocket
        self.queue = DispatchQueue(label: "srt.listener.\(port)", qos: .userInitiated)
        self.logService = logService
        self.managerService = managerService

        (states, stateContinuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(16))

        queue.async { [self] in
            confined.withLock { confined in
                let state = confined.state
                state.auto(&confined, self)
            }
        }
    }

    var listenerState: SrtPortListenerStates {
        confined.withLock { $0.state.name }
    }

    /// Stops listening for good: the port is released, no retry brings the
    /// listener back, and `states` ends.
    func close() {
        confined.withLock { confined in
            confined.listener?.cancel()
            confined.listener = nil
            confined.closed = true
            transition(&confined, to: .none)
        }
        stateContinuation.finish()
    }

    deinit {
        confined.withLock { $0.listener?.cancel() }
    }

    // MARK: Queue callbacks (take the lock)

    func onStateChanged(_ state: NWListener.State) {
        confined.withLock { confined in
            let current = confined.state
            current.onStateChanged(&confined, self, state: state)
        }
    }

    /// Back to the none state and re-arm; used by the error state's retry.
    func restart() {
        confined.withLock { confined in
            guard !confined.closed, confined.state.name == .error else { return }
            transition(&confined, to: .none).auto(&confined, self)
        }
    }

    // MARK: Lock-free

    func accept(_ connection: NWConnection) {

        guard let context = ConnectionContext.make(connection,
                                                   options: options,
                                                   listenerPort: port.rawValue,
                                                   accept: accept,
                                                   onSocket: onSocket,
                                                   logService: logService,
                                                   managerService: managerService) else {
            log(.error, "Could not describe accepted connection from \(connection.endpoint)")
            connection.cancel()
            return
        }

        context.start()

        let manager = managerService
        let header = context.udpHeader
        Task { @MainActor in manager.addConnection(header: header, connection: context) }
    }

    func log(_ level: LogLevel, _ message: @autoclosure () -> String) {
        logService.log(level, "Listener", message())
    }

    // MARK: Confined (call only with the lock held)

    @discardableResult
    func transition(_ confined: inout Confined, to state: SrtPortListenerStates) -> SrtPortListenerState {

        let newState: SrtPortListenerState

        switch state {
        case .ready: newState = SrtPortListenerReadyState()
        case .error: newState = SrtPortListenerErrorState()
        case .none: newState = SrtPortListenerNoneState()
        }

        confined.state = newState
        stateContinuation.yield(state)

        /// The error state schedules its own retry back into .none. The
        /// listener that failed is let go first, so it holds nothing.
        if state == .error {
            confined.listener?.cancel()
            confined.listener = nil
            newState.auto(&confined, self)
        }

        return newState
    }
}
