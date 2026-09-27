//
//  SrtPortManagerService.swift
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
import Observation
import Synchronization

@MainActor
@Observable
public final class SrtPortManagerService {


    @ObservationIgnored private let logService: LogServiceProtocol

    public private(set) var listeners: [UInt16: any SrtPortListenerProtocol] = [:]
    public private(set) var connections: [UdpHeader: any SrtConnectionProtocol] = [:]


    /// Everything the library logs goes to `logService`: the unified log by
    /// default, at info and above.
    public init(logService: LogServiceProtocol = LogService()) {
        self.logService = logService
    }

    nonisolated func log(_ level: LogLevel, _ message: @autoclosure () -> String) {
        logService.log(level, "Port Manager", message())
    }

    /// Listens on `port` for callers: on every local address, IPv4 and IPv6,
    /// or on `localAddress` alone. Throws for options out of range, and for
    /// a port that already has a listener.
    ///
    /// `accept`, when given, sees each caller's stream ID and address and
    /// takes it -- with a passphrase of its own, or none -- or refuses it
    /// with a reason sent on the wire. It runs on the connection's reader
    /// queue: it must return quickly and must not call back into the library.
    ///
    /// Each socket that comes up is handed to `onSocket`, which owns it from
    /// then on: see SrtSocket.
    public func addListener(port: UInt16, localAddress: String? = nil, options: SrtOptions = SrtOptions(),
                            accept: (@Sendable (SrtConnectionRequest) -> SrtAcceptDecision)? = nil,
                            onSocket: @escaping @Sendable (sending SrtSocket) -> Void) throws {
        try options.validate()
        /// One listener per port. A second would fail to bind and leave the
        /// first unreachable; libsrt keeps the first too (SRT_EDUPLISTEN).
        guard listeners[port] == nil else {
            log(.warning, "Already listening on port \(port); call removeListener first")
            throw SrtError.duplicateListener
        }
        listeners[port] = SrtPortListenerContext(
            localAddress: localAddress,
            port: NWEndpoint.Port(integerLiteral: port),
            options: options,
            accept: accept,
            onSocket: onSocket,
            logService: logService,
            managerService: self
        )
    }

    /// Calls a listener and returns the socket once the handshake is done,
    /// the caller's to own. `host` is a name, an IPv4 address or an IPv6
    /// address, with or without brackets. A name is called at the first
    /// address it resolves to, as libsrt does: `localhost` is usually ::1,
    /// which a listener on IPv4 alone never answers.
    ///
    /// Throws `SrtError`: invalid options before anything is sent,
    /// `.rejected` with the reason, `.connectTimeout`, `.transport` -- a
    /// name that does not resolve, among others -- or `.cancelled` when the
    /// calling task is.
    public func connect(host: String, port: UInt16, options: SrtOptions = SrtOptions()) async throws -> sending SrtSocket {
        try await open(.call, host: host, port: port, localPort: nil, options: options, within: options.connectTimeout)
    }

    /// Meets a peer that calls us at the same moment, from `localPort`, and
    /// returns the socket as `connect` does. The timeout is ten times the
    /// connect timeout, as libsrt gives rendezvous.
    public func rendezvous(host: String, port: UInt16, localPort: UInt16, options: SrtOptions = SrtOptions()) async throws -> sending SrtSocket {
        try await open(.rendezvous, host: host, port: port, localPort: localPort, options: options, within: options.connectTimeout * 10)
    }

    private enum Start: String {
        case call = "Caller"
        case rendezvous = "Rendezvous"
    }

    /// One flow to `host`, from `localPort` if given, and the handshake that
    /// `start` asks for once it is up.
    private func open(_ start: Start, host: String, port: UInt16, localPort: UInt16?, options: SrtOptions,
                      within timeout: Duration) async throws -> sending SrtSocket {
        try options.validate()
        guard !host.isEmpty else { throw SrtError.invalidOptions("no host to call") }

        let peer = NWEndpoint.Host(userText: host)
        let parameters = SrtPortListenerContext.parameters
        if let localPort {
            let any: NWEndpoint.Host = peer.isIPv6 ? .ipv6(.any) : .ipv4(.any)
            parameters.requiredLocalEndpoint = .hostPort(host: any, port: NWEndpoint.Port(integerLiteral: localPort))
            parameters.allowLocalEndpointReuse = true
        }

        let connection = NWConnection(host: peer, port: NWEndpoint.Port(integerLiteral: port), using: parameters)
        let queue = DispatchQueue(label: "srt.\(start).\(host):\(port)", qos: .userInitiated)
        let pending = PendingConnect()
        let logService = self.logService
        let source = start.rawValue

        /// The local endpoint, and so the flow's identity, is only known
        /// once the UDP socket is up. Build the context then and adopt it.
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                guard let self else { connection.cancel(); return }
                guard let context = ConnectionContext.make(connection, queue: queue,
                                                           options: options,
                                                           onSocket: { pending.succeed($0) },
                                                           onFailure: { pending.fail(SrtError($0)) },
                                                           logService: logService,
                                                           managerService: self) else {
                    logService.log(.error, source, "could not describe the flow to \(host):\(port), path \(String(describing: connection.currentPath))")
                    pending.fail(.transport(.posix(.EAFNOSUPPORT)))
                    return
                }
                logService.log(.debug, source, "handshaking from \(context.udpHeader.local) to \(context.udpHeader.remote)")
                pending.context = context
                context.adoptReady()
                switch start {
                case .call: context.handshake(streamId: options.streamId)
                case .rendezvous: context.rendezvous(streamId: options.streamId)
                }
                let header = context.udpHeader
                Task { @MainActor in self.addConnection(header: header, connection: context) }

            case .waiting(let error):
                logService.log(.warning, source, "\(host):\(port) waiting: \(error)")
                /// A name that does not resolve is not going to.
                if case .dns = error { pending.fail(.transport(error)) }

            case .failed(let error):
                logService.log(.error, source, "\(host):\(port) failed: \(error)")
                pending.fail(.transport(error))

            default:
                break
            }
        }

        return try await answer(pending, connection: connection, queue: queue, within: timeout)
    }

    /// Waits for the socket or the failure. One deadline for the whole call
    /// covers a flow that never gets ready; the handshake's own deadline,
    /// from when it does, usually answers first. Whatever fails leaves
    /// nothing half made behind.
    private func answer(_ pending: PendingConnect, connection: NWConnection, queue: DispatchQueue,
                        within timeout: Duration) async throws -> sending SrtSocket {
        let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
        do {
            return try await pending.wait {
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + seconds + 0.25) { pending.fail(.connectTimeout) }
            }
        } catch {
            pending.context?.shutdown()
            connection.cancel()
            throw error
        }
    }

    func addConnection(header: UdpHeader, connection: any SrtConnectionProtocol) {
        guard !connection.isClosed else { return }
        connections[header] = connection
    }

    public func removeListener(port: UInt16) {
        guard let listener = listeners[port] else { return }

        /// The flows this listener accepted, and no others: a flow we called
        /// out on can have the same port number at its far end.
        for (header, connection) in connections where connection.listenerPort == port {
            removeConnection(header: header)
        }

        listener.close()
        listeners[port] = nil
    }

    /// Forgets the flow and closes it: its sockets' peers are told, their
    /// streams end.
    func removeConnection(header: UdpHeader) {
        guard let connection = connections.removeValue(forKey: header) else { return }
        connection.shutdown()
    }

    /// Removes `connection` only while it is still the one registered under
    /// `header`. A flow reports its own end from another thread, and by the
    /// time that arrives the listener may have accepted a new flow from the
    /// same peer address and port. That one has the same header and stays.
    func removeConnection(header: UdpHeader, connection: any SrtConnectionProtocol) {
        guard let registered = connections[header], registered === connection else { return }
        removeConnection(header: header)
    }

    /// Closes the listener on `port`, or every listener, and forgets it, so
    /// the port can be listened on again.
    ///
    /// With no port, every connection is closed as well, and both registries
    /// are left empty.
    public func shutdown(port: UInt16? = nil) {
        for (key, listener) in listeners where port == nil || key == port {
            listener.close()
            listeners[key] = nil
        }
        if port == nil {
            for header in connections.keys {
                removeConnection(header: header)
            }
        }
    }

    /// Closes one flow and every socket on it; see `removeConnection`.
    public func closeConnection(header: UdpHeader) {
        removeConnection(header: header)
    }

}
