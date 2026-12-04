//
//  ConnectionContext.swift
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

/// One UDP flow with the SRT framer attached. Reads every datagram on the
/// connection's queue, routes it by destination socket ID into that socket's
/// stream, and runs the handshake for packets that have no socket yet.
///
/// Mutable state lives in `Confined` behind a mutex. The lock is uncontended
/// on the hot path -- only the connection's own queue takes it -- and is held
/// for one lookup and one yield per data packet.
final class ConnectionContext: SrtConnectionProtocol, Sendable {

    let udpHeader: UdpHeader
    let connection: NWConnection
    let queue: DispatchQueue

    /// Timestamps on everything this connection sends, and RTT for its sockets.
    let clock = SrtClock()

    /// `UdpHeader.cookie` mixes in the wall clock at one-minute accuracy, so
    /// reading it twice can yield two different cookies. Mint it once.
    let synCookie: UInt32

    /// How the flow was set up; the values below are read from it.
    let options: SrtOptions
    /// Required of every peer on this flow when set.
    let passphrase: String?
    /// Our latency in milliseconds, and the key length to offer or require.
    let latency: UInt16
    let keyLength: SrtKeyLength?
    /// How long a handshake may take before the flow gives up on it, as
    /// SRTO_CONNTIMEO; rendezvous gets ten times as long, as libsrt gives it.
    let handshakeTimeout: Duration
    /// How long a socket may hear nothing from its peer before it is closed,
    /// as SRTO_PEERIDLETIMEO; in microseconds of our clock.
    let peerIdleTimeout: UInt32
    /// The listening port that accepted this flow; nil for a caller or a
    /// rendezvous flow, which we started.
    let listenerPort: UInt16?
    /// The listener's accept closure, for flows a listener accepted.
    let accept: (@Sendable (SrtConnectionRequest) -> SrtAcceptDecision)?
    /// Who gets a socket that comes up here, and who hears of a handshake
    /// that fails: the listener's handler, or the connect call waiting.
    let onSocket: @Sendable (sending SrtSocket) -> Void
    let onFailure: (@Sendable (SrtRejectReason) -> Void)?

    private let logService: LogServiceProtocol
    private let managerService: SrtPortManagerService

    /// Everything that changes after init.
    struct Confined {
        var sockets: [UInt32: SocketRoute] = [:]
        var pendingListener: SrtListenerContext?
        var pendingCaller: SrtCallerContext?
        var pendingRendezvous: SrtRendezvousContext?
        /// When the handshake in progress must be done by.
        var handshakeDeadline: ContinuousClock.Instant?
        /// A handshake that failed, for `finish` to report outside the lock,
        /// and whether a refusal is still on its way out.
        var failure: SrtRejectReason?
        var failureAwaitsSend = false
        /// Why the flow's sockets are closing, for those it closes together.
        var closeReason: SrtCloseReason?
        /// Torn down: sockets closed, peer told. Nothing more is routed.
        var closed = false

        /// Sockets that have heard nothing from their peer for longer than
        /// `timeout`, on our clock.
        func idleSockets(now: UInt32, timeout: UInt32) -> [UInt32] {
            sockets.filter { SrtClock.elapsed(from: $0.value.lastHeard, to: now) > timeout }.map(\.key)
        }
        var state: ConnectionState = ConnectionSetupState()

        /// A call or a rendezvous requested before the connection was ready.
        var pendingStart: PendingStart?

        /// Fires every SYN interval on the connection queue and ticks every socket.
        var ticker: DispatchSourceTimer?

        @discardableResult
        mutating func set(_ newState: ConnectionStates) -> ConnectionState {
            state = newState.state
            return state
        }
    }

    /// What a flow we started was asked to do once it is up.
    enum PendingStart {
        case call(streamId: String?)
        case rendezvous(streamId: String?)
    }

    private let confined = Mutex(Confined())

    init(udpHeader: UdpHeader,
         connection: NWConnection,
         queue: DispatchQueue? = nil,
         options: SrtOptions = SrtOptions(),
         listenerPort: UInt16? = nil,
         accept: (@Sendable (SrtConnectionRequest) -> SrtAcceptDecision)? = nil,
         onSocket: @escaping @Sendable (sending SrtSocket) -> Void,
         onFailure: (@Sendable (SrtRejectReason) -> Void)? = nil,
         logService: LogServiceProtocol,
         managerService: SrtPortManagerService) {
        self.onSocket = onSocket
        self.onFailure = onFailure
        self.accept = accept
        self.listenerPort = listenerPort
        self.options = options
        self.latency = options.latencyMilliseconds
        self.keyLength = options.keyLength
        self.handshakeTimeout = options.connectTimeout
        let idle = options.peerIdleTimeout.components
        self.peerIdleTimeout = UInt32(clamping: idle.seconds * 1_000_000 + idle.attoseconds / 1_000_000_000_000)

        self.connection = connection
        self.queue = queue ?? DispatchQueue(label: "srt.connection.\(udpHeader.remote)", qos: .userInitiated)
        self.udpHeader = udpHeader
        self.synCookie = udpHeader.cookie
        self.passphrase = options.passphrase
        self.logService = logService
        self.managerService = managerService
    }

    static func make(_ connection: NWConnection,
                            queue: DispatchQueue? = nil,
                            options: SrtOptions = SrtOptions(),
                            listenerPort: UInt16? = nil,
                            accept: (@Sendable (SrtConnectionRequest) -> SrtAcceptDecision)? = nil,
                            onSocket: @escaping @Sendable (sending SrtSocket) -> Void,
                            onFailure: (@Sendable (SrtRejectReason) -> Void)? = nil,
                            logService: LogServiceProtocol,
                            managerService: SrtPortManagerService) -> ConnectionContext? {

        guard let udpHeader = connection.makeUdpHeader() else {
            return nil
        }

        let context = ConnectionContext(udpHeader: udpHeader,
                                        connection: connection,
                                        queue: queue,
                                        options: options,
                                        listenerPort: listenerPort,
                                        accept: accept,
                                        onSocket: onSocket,
                                        onFailure: onFailure,
                                        logService: logService,
                                        managerService: managerService)

        /// Delivered on `queue`, since that is what the connection is started on.
        connection.stateUpdateHandler = { [weak context] state in
            context?.onStateChanged(state)
        }

        return context
    }

    // MARK: Public (take the lock)

    func start() {
        let handoff: SrtSocket? = confined.withLock { confined in
            log(.debug, "Starting Connection")
            guard confined.state.name == .setup else { return nil }
            let state = confined.state
            return state.auto(&confined, self)
        }
        finish(handoff)
    }

    /// Begins a caller handshake toward the flow's remote end. If the
    /// connection is not up yet the request waits and the ready state starts it.
    func handshake(streamId: String? = nil) {
        let handoff: SrtSocket? = confined.withLock { confined in
            guard confined.pendingCaller == nil else { return nil }

            guard confined.state.name == .ready else {
                confined.pendingStart = .call(streamId: streamId)
                return nil
            }

            return beginCallerHandshake(streamId: streamId, &confined)
        }

        finish(handoff)
    }

    /// Begins a rendezvous with the flow's remote end; both sides do this at once.
    func rendezvous(streamId: String? = nil) {
        let handoff: SrtSocket? = confined.withLock { confined in
            guard confined.pendingRendezvous == nil else { return nil }
            guard confined.state.name == .ready else {
                confined.pendingStart = .rendezvous(streamId: streamId)
                return nil
            }
            return beginRendezvous(streamId: streamId, &confined)
        }
        finish(handoff)
    }

    func beginRendezvous(streamId: String?, _ confined: inout Confined) -> SrtSocket? {

        /// libsrt refuses a handshake whose initial sequence number is
        /// 0x7FFFFFFF, so that one is never picked.
        let rendezvous = SrtRendezvousContext(
            srtSocketID: UInt32.random(in: 1...UInt32.max),
            initialPacketSequenceNumber: UInt32.random(in: 0..<SrtSequence.maximum),
            peerIpAddress: udpHeader.remote.handshakeAddress,
            passphrase: passphrase,
            streamId: streamId,
            latency: latency,
            keyLength: keyLength
        )
        confined.pendingRendezvous = rendezvous
        confined.pendingStart = nil
        confined.handshakeDeadline = .now + handshakeTimeout * 10
        scheduleHandshakeRetry()
        return apply(rendezvous.start(), to: &confined, clearingCaller: false)
    }

    /// A caller's or a rendezvous side's last handshake packet goes again
    /// every 250 ms until it is answered, as libsrt's startConnect sends it:
    /// one lost datagram must not end the attempt. The deadline does that.
    private func scheduleHandshakeRetry() {
        queue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
            guard let self else { return }
            let handoff: SrtSocket? = confined.withLock { confined in
                if let rendezvous = confined.pendingRendezvous {
                    scheduleHandshakeRetry()
                    return apply(rendezvous.retry(), to: &confined, clearingCaller: false)
                }
                if let caller = confined.pendingCaller {
                    scheduleHandshakeRetry()
                    return apply(caller.retry(), to: &confined, clearingCaller: true)
                }
                return nil
            }
            finish(handoff)
        }
    }

    /// Adopts a connection that was started elsewhere and is already ready --
    /// the caller path, where the local endpoint is only known after connect.
    func adoptReady() {
        connection.stateUpdateHandler = { [weak self] state in
            self?.onStateChanged(state)
        }
        let handoff: SrtSocket? = confined.withLock { confined in
            confined.set(.ready).auto(&confined, self)
        }
        finish(handoff)
    }

    /// Closes the flow the one way there is: see `shutdown`.
    func cancel() {
        shutdown()
    }

    var isClosed: Bool {
        confined.withLock { $0.closed }
    }

    /// Stops the transport at once. For callers that hold the lock and have
    /// already said what they had to say.
    func cancelTransport() {
        guard connection.state != .cancelled else { return }
        connection.forceCancel()
    }

    /// Closes one socket from this side, as libsrt's srt_close: a SHUTDOWN
    /// to its peer, its stream ended, and the flow let go once it carries no
    /// socket. The transport is cancelled only after the SHUTDOWN has left.
    /// Never call it with the lock held.
    func close(socketId: UInt32) {
        confined.withLock { confined in
            guard let route = confined.sockets.removeValue(forKey: socketId) else { return }
            route.close(.localClose)
            let last = confined.sockets.isEmpty
            if last { confined.closeReason = confined.closeReason ?? .localClose }
            sayGoodbye(to: [route.peerSocketId], thenCancel: last)
            if last { notifyClosed(&confined) }
        }
    }

    /// A SHUTDOWN to each peer socket and, when asked, a graceful cancel of
    /// the transport once the last one has gone out.
    private func sayGoodbye(to peers: [UInt32], thenCancel cancelling: Bool) {
        let peers = peers.filter { $0 != 0 }
        guard !peers.isEmpty else {
            if cancelling { cancelTransport() }
            return
        }
        for (index, peer) in peers.enumerated() {
            let packet = SrtPacket(field1: ControlTypes.shutdown.asField, socketID: peer, contents: Data())
            if cancelling, index == peers.count - 1 {
                send(header: packet, contents: Data()) { [connection] in connection.cancel() }
            } else {
                send(header: packet, contents: Data())
            }
        }
    }

    /// Closes the whole flow: every socket's peer is told with a SHUTDOWN,
    /// every socket's stream ends with `.closed(.localClose)`, any handshake
    /// in progress is dropped, and the transport is cancelled once the last
    /// SHUTDOWN has left -- a cancel discards whatever is still queued.
    /// Closing twice does nothing more.
    func shutdown() {
        confined.withLock { confined in
            guard !confined.closed else { return }
            confined.pendingCaller = nil
            confined.pendingListener = nil
            confined.pendingRendezvous = nil
            confined.handshakeDeadline = nil
            confined.closeReason = confined.closeReason ?? .localClose
            sayGoodbye(to: confined.sockets.values.map(\.peerSocketId), thenCancel: true)
            notifyClosed(&confined)
        }
    }

    var connectionState: ConnectionStates {
        confined.withLock { $0.state.name }
    }

    var socketIds: [UInt32] {
        confined.withLock { Array($0.sockets.keys) }
    }

    // MARK: Queue callbacks (take the lock)

    func onStateChanged(_ state: NWConnection.State) {
        let handoff: SrtSocket? = confined.withLock { confined in
            let current = confined.state
            return current.onStateChanged(&confined, self, state: state)
        }
        finish(handoff)
    }

    /// The largest packet a peer may send at the MSS we announce: 1500 bytes
    /// less the 28 of the IPv4 and UDP headers. libsrt's own limit is as fixed
    /// as this one and does not follow the negotiated MSS. It is 16 bytes
    /// more, because libsrt reads the SRT header into a buffer of its own:
    /// srt-live-transmit 1.5.7 answers a datagram of 1488 bytes and not one
    /// of 1489.
    static let maximumPacketSize = 1500 - 28

    /// Hot path. A packet for a known socket is one lookup and one yield; the
    /// socket's owner does everything else.
    private func route(_ packet: SrtPacket) {

        /// One datagram is one packet. A longer one than any peer may send
        /// is dropped whole, as libsrt drops what does not fit its buffer.
        guard packet.data.count <= Self.maximumPacketSize else {
            log(.warning, "Dropping oversized datagram, \(packet.data.count) bytes, dst \(packet.destinationSocketID)")
            return
        }

        let handoff: SrtSocket? = confined.withLock { confined in

            guard !confined.closed else { return nil }

            if let route = confined.sockets[packet.destinationSocketID] {

                /// A handshake to a socket that exists is the peer repeating
                /// itself: it missed the answer that made the socket. It gets
                /// that answer again; the socket never sees it.
                if !packet.isData, let control = ControlPacketFrame(packet.data),
                   control.controlType == ControlTypes.handshake.rawValue {
                    if let reply = route.handshakeReply, let handshake = SrtHandshake(data: packet.contents),
                       handshake.handshakeType != .agreement {
                        send(header: reply.header, contents: reply.body)
                    }
                    return nil
                }

                /// Shutdown changes the socket table, which lives here.
                if !packet.isData, let control = ControlPacketFrame(packet.data),
                   control.controlType == ControlTypes.shutdown.rawValue {
                    closeSocket(id: packet.destinationSocketID, reason: .peerShutdown, &confined)
                    return nil
                }

                confined.sockets[packet.destinationSocketID]?.lastHeard = clock.now
                route.inbox.yield(.packet(packet))
                return nil
            }

            /// No socket: only a handshake is meaningful. Anything else addressed
            /// to an unknown socket is dropped, so a stray packet cannot touch a
            /// stream it was not sent to.
            guard !packet.isData,
                  let control = ControlPacketFrame(packet.data),
                  control.controlType == ControlTypes.handshake.rawValue else {
                return nil
            }

            guard let handshake = SrtHandshake(data: packet.contents) else {
                log(.warning, "Dropping unparseable handshake, \(packet.contents.count) bytes, dst \(packet.destinationSocketID)")
                return nil
            }

            log(.debug, "Handshake in: \(handshake.handshakeType) v\(handshake.hsVersion.rawValue) ext 0x\(String(handshake.extensionField, radix: 16)) from socket \(handshake.srtSocketID) to \(packet.destinationSocketID), cookie \(handshake.synCookie), exts \(handshake.extensions.keys.map(\.label))")

            return handleHandshake(handshake, to: packet.destinationSocketID, &confined)
        }

        /// The subscriber's handler runs outside the lock. The route was
        /// registered inside it, and the queue is serial, so the first data
        /// packet cannot overtake this.
        finish(handoff)
    }

    // MARK: Lock-free (safe to call while the lock is held)

    /// `NWConnection` is thread-safe and nothing here touches confined state.
    ///
    /// Only the first 16 bytes of `header` go on the wire, so a frame that
    /// carries its own payload cannot send it twice. Control packets get a
    /// body of at least four bytes, aligned to four: libsrt pads its own
    /// "empty" control packets that way and rejects ones that are not.
    /// `sent`, when given, runs once the datagram has left, or at once when
    /// the connection cannot send.
    func send(header: SrtPacket, contents: Data, sent: (@Sendable () -> Void)? = nil) {

        guard connection.state == .ready else {
            log(.debug, "ignoring send in state \(connection.state)")
            sent?()
            return
        }

        let stamped = SrtPacket(data: header.data.prefix(16)).stampedForWire(clock.now)

        var body = contents
        if !stamped.isData {
            let padded = max(4, (body.count + 3) / 4 * 4)
            if padded > body.count {
                body.append(Data(repeating: 0, count: padded - body.count))
            }
        }

        let message = NWProtocolFramer.Message(srtPacket: stamped)
        let context = NWConnection.ContentContext(identifier: "srt", metadata: [message])

        let completion: NWConnection.SendCompletion = sent.map { sent in .contentProcessed { _ in sent() } } ?? .idempotent
        connection.send(content: body, contentContext: context, isComplete: true, completion: completion)
    }

    /// Re-armed after every message. The completion runs later on `queue`, so
    /// it takes the lock fresh; it is never re-entered.
    ///
    /// A receive error ends the flow. One empty datagram from the peer's
    /// address and port is enough to cause one, and Network.framework then
    /// fails every later read the same way, so reading again only spins and
    /// returning leaves the sockets open and deaf. Failing the connection
    /// finishes every socket's stream and releases the flow. Behind a
    /// listener the peer's next datagram then arrives as a new connection.
    ///
    /// Our own cancel is not such an error, though it arrives as one. It
    /// ends the pending read with ECANCELED before the connection reports
    /// `.cancelled`, while the connection and this flow both still read
    /// ready, so the state cannot tell the two apart and the error code has
    /// to. The `.cancelled` update that follows closes the flow as cancelled.
    func receiveNextMessage() {

        connection.receiveMessage { [weak self] data, context, _, error in

            guard let self else { return }

            if let error {
                if case .posix(.ECANCELED) = error { return }

                self.log(.error, "receive failed: \(error)")

                /// A flow that already failed or was cancelled has been torn
                /// down by that, and is not torn down again.
                self.confined.withLock { confined in
                    guard confined.state.name == .ready else { return }
                    confined.closeReason = .transportFailed(error)
                    _ = confined.set(.failed).auto(&confined, self)
                }
                return
            }

            if let context,
               let message = context.protocolMetadata(definition: SrtProtocolFramer.definition) as? NWProtocolFramer.Message,
               let packet = message.srtPacket,
               data != nil {
                self.route(packet)
            }

            self.receiveNextMessage()
        }
    }

    func log(_ level: LogLevel, _ message: @autoclosure () -> String) {
        logService.log(level, "Connection", message())
    }

    /// The SYN-interval timer. Runs on the connection queue, takes the lock
    /// only when it fires, and ticks every registered socket. The tick says
    /// only that the timer fired; the socket reads the clock when it gets
    /// to it.
    func makeTicker() -> DispatchSourceTimer {
        /// Strict: without it the system coalesces a 10 ms timer to about 100 ms.
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        let interval = options.maximumBandwidth == nil ? 10 : 1
        timer.schedule(deadline: .now() + .milliseconds(interval), repeating: .milliseconds(interval), leeway: .microseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = clock.now
            let expired = confined.withLock { confined in
                /// A socket whose peer has said nothing for the idle timeout
                /// is closed, as libsrt's checkExpTimer breaks it. The peer
                /// is told, in case it is only its packets that are lost.
                for id in confined.idleSockets(now: now, timeout: peerIdleTimeout) {
                    if let route = confined.sockets[id] {
                        send(header: SrtPacket(field1: ControlTypes.shutdown.asField, socketID: route.peerSocketId, contents: Data()),
                             contents: Data())
                    }
                    log(.info, "Socket \(id): nothing from the peer for \(peerIdleTimeout / 1000) ms, closing")
                    closeSocket(id: id, reason: .peerIdleTimeout, &confined)
                }
                for route in confined.sockets.values {
                    route.inbox.yield(.tick)
                }
                return handshakeExpired(&confined)
            }
            if expired { finish(nil) }
        }
        timer.resume()
        return timer
    }

    // MARK: Confined (call only with the lock held)

    /// Tells the manager this flow is gone. The manager owns the registry, and
    /// it lives on the main actor.
    ///
    /// The manager is given the connection and not only its header. Once this
    /// flow is cancelled the listener accepts a new one from the same peer
    /// address and port, which has the same header, and a removal that arrives
    /// late must not take that one down.
    func notifyClosed(_ confined: inout Confined) {
        confined.closed = true
        confined.ticker?.cancel()
        confined.ticker = nil
        let reason = confined.closeReason ?? .localClose
        for route in confined.sockets.values {
            route.close(reason)
        }
        confined.sockets.removeAll()

        let header = udpHeader
        let manager = managerService
        Task { @MainActor in manager.removeConnection(header: header, connection: self) }
    }

    /// A handshake past its deadline, with no socket on the flow, fails as
    /// libsrt's does: SRT_REJ_TIMEOUT.
    private func handshakeExpired(_ confined: inout Confined) -> Bool {
        guard let deadline = confined.handshakeDeadline, ContinuousClock.now >= deadline else { return false }
        confined.handshakeDeadline = nil
        guard confined.sockets.isEmpty else { return false }
        log(.info, "Handshake timed out")
        recordFailure(.timeout, awaitingSend: false, &confined)
        return true
    }

    /// Forgets every handshake in progress and keeps the reason for `finish`.
    private func recordFailure(_ reason: SrtRejectReason, awaitingSend: Bool, _ confined: inout Confined) {
        confined.pendingCaller = nil
        confined.pendingListener = nil
        confined.pendingRendezvous = nil
        confined.handshakeDeadline = nil
        confined.failure = reason
        confined.failureAwaitsSend = awaitingSend
    }

    /// What has to happen outside the lock once the confined state has
    /// moved: a socket that came up goes to its subscriber, and a handshake
    /// that failed is reported and, once any refusal has left, lets the
    /// flow go.
    private func finish(_ handoff: sending SrtSocket?) {
        if let handoff { onSocket(handoff) }

        let failed: (reason: SrtRejectReason, awaitingSend: Bool)? = confined.withLock { confined in
            guard let reason = confined.failure else { return nil }
            confined.failure = nil
            return (reason, confined.failureAwaitsSend)
        }
        guard let failed else { return }

        onFailure?(failed.reason)
        if !failed.awaitingSend { closeAfterFailure() }
    }

    /// A failed handshake leaves nothing on the flow worth keeping, unless a
    /// socket came up on it after all.
    private func closeAfterFailure() {
        confined.withLock { confined in
            guard confined.sockets.isEmpty else { return }
            cancelTransport()
            notifyClosed(&confined)
        }
    }

    private func closeSocket(id: UInt32, reason: SrtCloseReason, _ confined: inout Confined) {
        confined.sockets[id]?.close(reason)
        confined.sockets[id] = nil

        if confined.sockets.isEmpty {
            log(.debug, "All sockets closed, cancelling connection")
            cancelTransport()
            notifyClosed(&confined)
        } else {
            log(.info, "Socket \(id) shutdown, remaining sockets: \(confined.sockets.count)")
        }
    }

    func beginCallerHandshake(streamId: String?, _ confined: inout Confined) -> SrtSocket? {

        /// Socket ID 0 is reserved to mean "connection request", so never pick it.
        /// libsrt refuses a handshake whose initial sequence number is
        /// 0x7FFFFFFF, so that one is never picked either.
        let caller = SrtCallerContext(
            srtSocketID: UInt32.random(in: 1...UInt32.max),
            initialPacketSequenceNumber: UInt32.random(in: 0..<SrtSequence.maximum),
            synCookie: 0,
            peerIpAddress: udpHeader.remote.handshakeAddress,
            encrypted: passphrase != nil,
            passphrase: passphrase,
            streamId: streamId,
            latency: latency,
            keyLength: keyLength
        )

        /// Assign before starting: the response can arrive as soon as the
        /// request goes out, and it has to find the caller here.
        confined.pendingCaller = caller
        confined.pendingStart = nil
        scheduleHandshakeRetry()
        return apply(caller.start(), to: &confined, clearingCaller: true)
    }

    private func handleHandshake(_ handshake: SrtHandshake, to destination: UInt32, _ confined: inout Confined) -> SrtSocket? {

        /// A handshake is taken by the socket it is addressed to and by no
        /// other. A listener is addressed as socket 0, which means a
        /// connection request; a caller by its own ID; a rendezvous socket
        /// by either, since the peer learns our ID only from our first
        /// packet. libsrt sends its handshakes that way and drops what is
        /// addressed otherwise (queue.cpp, CRendezvousQueue::retrieve), so a
        /// stale or forged handshake cannot steer a negotiation it was not
        /// sent to. It gets no reply and changes nothing.
        /// The conclusion that made a socket, sent again: the peer missed our
        /// answer. It gets the answer again and nothing else, as libsrt's
        /// processConnectRequest does, and no second socket is built.
        if handshake.handshakeType == .conclusion,
           let route = confined.sockets.values.first(where: {
               $0.peerSocketId == handshake.srtSocketID && $0.peerInitialSequence == handshake.initialPacketSequenceNumber
           }) {
            let fromCaller = handshake.extensions[.handshakeRequest] != nil
            if let reply = route.handshakeReply, !fromCaller || handshake.synCookie == synCookie {
                send(header: reply.header, contents: reply.body)
            }
            return nil
        }

        let expected: Bool
        if let rendezvous = confined.pendingRendezvous {
            expected = destination == 0 || destination == rendezvous.srtSocketID
        } else if confined.pendingListener != nil {
            expected = destination == 0
        } else if let pendingCaller = confined.pendingCaller {
            expected = destination == pendingCaller.srtSocketID
        } else {
            expected = destination == 0
        }

        guard expected else {
            log(.warning, "Dropping handshake addressed to socket \(destination), which is not the one negotiating here")
            return nil
        }

        /// A machine that has finished, one way or the other, is let go once
        /// it has had its say.
        if let rendezvous = confined.pendingRendezvous {
            let handoff = apply(rendezvous.handleHandshake(handshake: handshake), to: &confined, clearingCaller: false)
            if rendezvous.state == .active || rendezvous.state == .shutdown {
                confined.pendingRendezvous = nil
            }
            return handoff
        }

        if let pendingListener = confined.pendingListener {
            /// An induction from another caller socket, or to a listener that
            /// has given up, starts over with a listener of its own.
            if handshake.isInductionRequest,
               handshake.srtSocketID != pendingListener.peerSocketID || pendingListener.state == .shutdown {
                confined.pendingListener = nil
            } else {
                let handoff = apply(pendingListener.handleHandshake(handshake: handshake), to: &confined, clearingCaller: false)
                if pendingListener.state == .shutdown { confined.pendingListener = nil }
                return handoff
            }
        }

        if let pendingCaller = confined.pendingCaller {
            let handoff = apply(pendingCaller.handleHandshake(handshake: handshake), to: &confined, clearingCaller: true)
            if pendingCaller.state == .shutdown || pendingCaller.state == .error { confined.pendingCaller = nil }
            return handoff
        }

        guard handshake.isInductionRequest else {
            log(.warning, "Unexpected handshake with no negotiation in progress")
            return nil
        }

        /// The listener answers with a socket ID of its own; the caller's ID
        /// from the induction request becomes the destination for everything
        /// we send back.
        /// Our ISN goes in our responses; the peer's arrives with its conclusion.
        /// libsrt refuses a handshake whose initial sequence number is
        /// 0x7FFFFFFF, so that one is never picked.
        let listener = SrtListenerContext(
            srtSocketID: UInt32.random(in: 1...UInt32.max),
            peerSocketID: handshake.srtSocketID,
            initialPacketSequenceNumber: UInt32.random(in: 0..<SrtSequence.maximum),
            synCookie: synCookie,
            peerIpAddress: udpHeader.remote.handshakeAddress,
            encrypted: passphrase != nil,
            passphrase: passphrase,
            accept: accept,
            remoteEndpoint: udpHeader.remote,
            latency: latency,
            keyLength: keyLength
        )

        /// Assign before starting, so the conclusion request finds it here.
        confined.pendingListener = listener
        return apply(listener.start(), to: &confined, clearingCaller: false)
    }

    /// Carries out what a handshake machine asked for. A completed handshake
    /// registers its route here and returns the socket for handoff.
    private func apply(_ actions: [HandshakeAction], to confined: inout Confined, clearingCaller: Bool) -> SrtSocket? {

        var handoff: SrtSocket?

        /// A failure lets the flow go, but not before its last packet -- a
        /// refusal, usually -- has left: a cancel drops what is still queued.
        let failing = actions.contains { if case .failed = $0 { return true } else { return false } }
        let lastSend = actions.lastIndex { if case .send = $0 { return true } else { return false } }

        for (index, action) in actions.enumerated() {
            switch action {
            case .send(let packet, let contents):
                /// Parsed again only when the trace is wanted.
                log(.debug, SrtHandshake(data: contents).map { handshake in
                    "Handshake out: \(handshake.handshakeType) v\(handshake.hsVersion.rawValue) enc \(handshake.encryptionField) ext 0x\(String(handshake.extensionField, radix: 16)) as socket \(handshake.srtSocketID) to \(packet.destinationSocketID), cookie \(handshake.synCookie), exts \(handshake.extensions.keys.sorted { $0.rawValue < $1.rawValue }.map { "\($0.label)(\(handshake.extensions[$0]!.count))" })"
                } ?? "Handshake out: unparseable")
                if failing, index == lastSend {
                    send(header: packet, contents: contents) { [self] in closeAfterFailure() }
                } else {
                    send(header: packet, contents: contents)
                }

            case .failed(let reason):
                log(.info, "Handshake failed: \(reason)")
                recordFailure(reason, awaitingSend: lastSend != nil, &confined)

            case .socketCreated(let engine, let reply):
                let (events, continuation) = AsyncStream<SrtSocketEvent>.makeStream()
                let id = engine.socketId
                /// An owner that stops listening -- its task cancelled, or the
                /// socket dropped -- closes the socket. The handler can run
                /// with the lock held, so the close goes through the queue.
                continuation.onTermination = { [weak self, queue] termination in
                    guard case .cancelled = termination, let context = self else { return }
                    queue.async { context.close(socketId: id) }
                }
                let inbox = SocketInbox(continuation, byteCapacity: options.sendQueueBytes, maximumMessageSize: options.maximumMessageSize)

                engine.payloadSize = min(engine.payloadSize, options.payloadSize)
                engine.setKeyRefresh(rate: options.keyRefreshRate, preAnnounce: options.keyPreAnnounce)
                engine.maximumBandwidth = options.maximumBandwidth
                engine.activate(now: clock.now)

                let socket = SrtSocket(
                    engine: engine,
                    clock: clock,
                    header: udpHeader,
                    events: events,
                    inbox: inbox,
                    send: { [weak self] in self?.send(header: $0, contents: $1) },
                    close: { [weak self] in self?.close(socketId: id) }
                )

                confined.sockets[socket.socketId] = SocketRoute(peerSocketId: socket.peerSocketId,
                                                                lastHeard: clock.now,
                                                                peerInitialSequence: engine.initialPacketSequenceNumber,
                                                                handshakeReply: reply.map { HandshakeReply(header: $0.0, body: $0.1) },
                                                                inbox: inbox)
                confined.handshakeDeadline = nil
                /// Registered first: the peer may send data the moment this lands.
                if let reply { send(header: reply.0, contents: reply.1) }

                if clearingCaller {
                    confined.pendingCaller = nil
                } else {
                    confined.pendingListener = nil
                }

                handoff = socket
            }
        }

        return handoff
    }
}
