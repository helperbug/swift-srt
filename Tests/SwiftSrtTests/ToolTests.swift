import XCTest
import Network
import Synchronization
@testable import SwiftSrt

/// Runs srt-send and srt-receive the way a script does, and goes by what a
/// script can see of them: the exit status and the output. Scripts/interop.sh
/// relies on both.
///
/// The tools are the ones built next to the test bundle. Every test has its
/// own ports, so they can run in parallel.
final class ToolTests: XCTestCase {

    // MARK: The command line

    /// A flag the tool does not know was skipped without a word, and the run
    /// went on with the defaults.
    @MainActor
    func testUnknownFlagPrintsUsageAndFails() async throws {
        for name in ["srt-send", "srt-receive"] {
            let tool = try start(name, ["--bogus"])
            defer { tool.stop() }

            let status = try await exitStatus(of: tool, within: 5)
            XCTAssertEqual(status, 1, name)
            XCTAssertTrue(tool.output.contains("unknown flag --bogus"), tool.output)
            XCTAssertTrue(tool.output.contains("usage: \(name)"), tool.output)
        }
    }

    /// So was a value the flag cannot take, and a flag with no value at all.
    @MainActor
    func testUnparsableValuePrintsUsageAndFails() async throws {
        let commandLines: [(name: String, arguments: [String], complaint: String)] = [
            ("srt-send", ["--from", "abc", "--listen", "23068"], "--from cannot take abc"),
            ("srt-send", ["--listen", "70000"], "--listen cannot take 70000"),
            ("srt-send", ["--to", "127.0.0.1"], "--to needs a host and a port"),
            ("srt-send", ["--to", "::1:23068"], "--to needs an IPv6 address in brackets"),
            ("srt-send", ["--listen", "23068", "--seconds"], "--seconds needs a value"),
            ("srt-receive", ["--port", "abc"], "--port cannot take abc"),
            ("srt-receive", ["--to", ":23068"], "--to needs a host and a port"),
            ("srt-receive", ["--relay", "127.0.0.1"], "--relay needs a host and a port"),
            ("srt-receive", ["--seconds", "soon"], "--seconds cannot take soon"),
            ("srt-receive", ["--seconds", "0"], "--seconds needs a time above zero"),
            ("srt-receive", ["--streamid"], "--streamid needs a value")
        ]

        for commandLine in commandLines {
            let tool = try start(commandLine.name, commandLine.arguments)
            defer { tool.stop() }

            let status = try await exitStatus(of: tool, within: 5)
            XCTAssertEqual(status, 1, "\(commandLine.arguments)")
            XCTAssertTrue(tool.output.contains(commandLine.complaint), tool.output)
            XCTAssertTrue(tool.output.contains("usage: \(commandLine.name)"), tool.output)
        }
    }

    /// srt-send has to be told how it meets its peer.
    @MainActor
    func testSendWithoutAPeerPrintsUsageAndFails() async throws {
        let tool = try start("srt-send", ["--from", "23068"])
        defer { tool.stop() }

        let status = try await exitStatus(of: tool, within: 5)
        XCTAssertEqual(status, 1)
        XCTAssertTrue(tool.output.contains("usage: srt-send"), tool.output)
    }

    // MARK: The exit status

    /// Nobody listens on the port that is called, so the handshake is never
    /// answered. That run exited 0; now the call fails at the connect
    /// timeout, three seconds as libsrt's, and says so.
    @MainActor
    func testSendFailsWhenNoSocketCameUp() async throws {
        let tool = try start("srt-send", ["--from", "23060", "--to", "127.0.0.1:23061", "--seconds", "1"])
        defer { tool.stop() }

        let status = try await exitStatus(of: tool, within: 6)
        XCTAssertEqual(status, 3, tool.output)
        XCTAssertTrue(tool.output.contains("srt-send: connect timeout"), tool.output)
    }

    /// A UDP port that is taken does not fail the listener's initializer; the
    /// listener reports it afterwards. srt-send did not ask, ran its time
    /// with nothing coming in, and exited 0.
    @MainActor
    func testSendFailsWhenItsSourcePortIsTaken() async throws {
        let taken = try UdpSocket(boundTo: 23062)

        let tool = try start("srt-send", ["--from", "23062", "--listen", "23063", "--seconds", "20"])
        defer { tool.stop() }

        let status = try await exitStatus(of: tool, within: 5)
        XCTAssertEqual(status, 1, "srt-send must leave at once, not after its 20 s: \(tool.output)")
        XCTAssertTrue(tool.output.contains("cannot listen on UDP port 23062"), tool.output)
        XCTAssertTrue(tool.output.contains("Address already in use"), tool.output)

        withExtendedLifetime(taken) { }
    }

    /// What a tool has printed must be in its log when it is killed, or
    /// crashes. Written to a file, standard output is buffered by the block
    /// unless the tool asks for lines.
    @MainActor
    func testKilledReceiveLeavesItsLog() async throws {
        let tool = try start("srt-receive", ["--port", "23064", "--seconds", "20"])
        defer { tool.stop() }

        /// It prints where it listens before anything else.
        try await Task.sleep(for: .seconds(1))
        kill(tool.process.processIdentifier, SIGKILL)

        let status = try await exitStatus(of: tool, within: 5)
        XCTAssertEqual(status, SIGKILL)
        XCTAssertTrue(tool.output.contains("Listening for SRT on port 23064"), "the log has \(tool.output.count) characters")
    }

    // MARK: Calling, the stream ID, and leaving with the peer

    /// srt-receive calls a listener, presents its stream ID, writes what it
    /// is sent, and with `--once` leaves when the listener shuts the socket
    /// down instead of running out its 20 seconds.
    @MainActor
    func testReceiveCallsAndLeavesWhenThePeerCloses() async throws {
        let port: UInt16 = 23065
        let link = Link()
        let manager = makeManager()
        try await startListener(manager, port: port) { socket in own(socket, link) }
        defer { manager.removeListener(port: port) }

        let capture = FileManager.default.temporaryDirectory.appendingPathComponent("capture-\(UUID().uuidString).ts")
        defer { try? FileManager.default.removeItem(at: capture) }

        let tool = try start("srt-receive", ["--to", "127.0.0.1:\(port)", "--streamid", "input/live/test",
                                             "--out", capture.path, "--once", "--seconds", "20"])
        defer { tool.stop() }

        let up = try await poll(seconds: 5) { link.seen.withLock { $0.up } }
        XCTAssertTrue(up, "srt-receive must call the listener: \(tool.output)")
        XCTAssertEqual(link.seen.withLock { $0.streamId }, "input/live/test")

        let datagrams = makeDatagrams(20)
        let sent = datagrams.reduce(Data(), +)
        let outbound = try XCTUnwrap(link.seen.withLock { $0.outbound })
        for datagram in datagrams {
            outbound.send(datagram)
            try await Task.sleep(for: .milliseconds(5))
        }

        /// The receiver holds every payload for its latency before it
        /// delivers it, and a socket that is shut down delivers no more.
        let written = try await poll(seconds: 5) { (try? Data(contentsOf: capture))?.count == sent.count }
        XCTAssertTrue(written, "srt-receive must write what it was sent: \(tool.output)")

        try shutDown(link, manager)

        let status = try await exitStatus(of: tool, within: 5)
        XCTAssertEqual(status, 0, "srt-receive must leave with the peer, not after its 20 s: \(tool.output)")
        XCTAssertEqual(try Data(contentsOf: capture), sent)
    }

    /// The same for srt-send: it calls, presents its stream ID, forwards the
    /// datagrams it is given, and leaves when the listener shuts down.
    @MainActor
    func testSendCallsAndLeavesWhenThePeerCloses() async throws {
        let port: UInt16 = 23066
        let sourcePort: UInt16 = 23067
        let link = Link()
        let manager = makeManager()
        try await startListener(manager, port: port) { socket in own(socket, link) }
        defer { manager.removeListener(port: port) }

        let tool = try start("srt-send", ["--from", "\(sourcePort)", "--to", "127.0.0.1:\(port)", "--streamid", "input/live/test",
                                          "--once", "--seconds", "20"])
        defer { tool.stop() }

        let up = try await poll(seconds: 5) { link.seen.withLock { $0.up } }
        XCTAssertTrue(up, "srt-send must call the listener: \(tool.output)")
        XCTAssertEqual(link.seen.withLock { $0.streamId }, "input/live/test")

        let datagrams = makeDatagrams(20)
        let sent = datagrams.reduce(Data(), +)
        let source = try UdpSocket()
        for datagram in datagrams {
            XCTAssertEqual(source.send(datagram, toPort: sourcePort), datagram.count)
            try await Task.sleep(for: .milliseconds(5))
        }

        let arrived = try await poll(seconds: 5) { link.seen.withLock { $0.payload.count } == sent.count }
        XCTAssertTrue(arrived, "srt-send must forward what it was given: \(tool.output)")
        XCTAssertEqual(link.seen.withLock { $0.payload }, sent)

        try shutDown(link, manager)

        let status = try await exitStatus(of: tool, within: 5)
        XCTAssertEqual(status, 0, "srt-send must leave with the peer, not after its 20 s: \(tool.output)")
        XCTAssertTrue(tool.output.contains("forwarded 20"), tool.output)
    }

    // MARK: The interop script

    /// Without the reference peer nothing can be tested, and that is neither
    /// a pass nor a failure. 77 is the exit status that says skipped.
    @MainActor
    func testInteropScriptSkipsWithoutTheReferencePeer() async throws {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Scripts/interop.sh")

        /// srt-live-transmit is installed by Homebrew, which is not on this path.
        let tool = try start(URL(fileURLWithPath: "/bin/bash"), [script.path], environment: ["PATH": "/usr/bin:/bin"])
        defer { tool.stop() }

        let status = try await exitStatus(of: tool, within: 10)
        XCTAssertEqual(status, 77, tool.output)
        XCTAssertTrue(tool.output.hasPrefix("SKIP"), tool.output)
    }

    // MARK: Helpers

    /// Starts one of the package's tools.
    @MainActor
    private func start(_ name: String, _ arguments: [String]) throws -> RunningTool {
        let products = Bundle(for: ToolTests.self).bundleURL.deletingLastPathComponent()
        let executable = products.appendingPathComponent(name)

        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw XCTSkip("\(name) is not built next to the tests, at \(executable.path)")
        }

        return try start(executable, arguments)
    }

    @MainActor
    private func start(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil) throws -> RunningTool {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("tool-\(UUID().uuidString).log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let handle = try FileHandle(forWritingTo: log)

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment ?? ProcessInfo.processInfo.environment
        process.standardOutput = handle
        process.standardError = handle
        try process.run()

        return RunningTool(process: process, log: log)
    }

    /// The exit status once the tool has left, or nil when it is still
    /// running after `seconds`. A tool that was killed has the signal's number.
    @MainActor
    private func exitStatus(of tool: RunningTool, within seconds: Double) async throws -> Int32? {
        let left = try await poll(seconds: seconds) { !tool.process.isRunning }
        return left ? tool.process.terminationStatus : nil
    }

    /// Tells the tool that its peer has shut the socket down, with the control
    /// packet libsrt sends when it closes: type 5 and four bytes of padding
    /// (packet.cpp, CPacket::pack, UMSG_SHUTDOWN).
    ///
    /// It is sent on the flow, and the flow stays up until the test is over.
    /// `shutdown()` on the connection sends the same packet and releases the
    /// flow at once, and the packet does not always get out before that.
    @MainActor
    private func shutDown(_ link: Link, _ manager: SrtPortManagerService) throws {
        let flow = try XCTUnwrap(manager.connections.values.first as? ConnectionContext)
        let peerSocketId = try XCTUnwrap(link.seen.withLock { $0.peerSocketId })
        let packet = SrtPacket(field1: ControlTypes.shutdown.asField, socketID: peerSocketId, contents: Data())
        flow.send(header: packet, contents: Data())
    }

    /// Seven transport stream packets to a datagram, each with its sync byte
    /// and no two datagrams alike.
    private func makeDatagrams(_ count: Int) -> [Data] {
        (0..<count).map { index in
            var datagram = Data()
            for packet in 0..<7 {
                datagram.append(contentsOf: [0x47, UInt8(index), UInt8(packet)])
                datagram.append(Data(repeating: UInt8(index &+ packet), count: 185))
            }
            return datagram
        }
    }

    @MainActor
    private func makeManager() -> SrtPortManagerService {
        let logService = LogService()
        return SrtPortManagerService(logService: logService)
    }

    /// Returns once the listener is bound, so the tool's first datagram is not lost.
    @MainActor
    private func startListener(_ manager: SrtPortManagerService, port: UInt16,
                               onSocket: @escaping @Sendable (sending SrtSocket) -> Void) async throws {
        try manager.addListener(port: port, onSocket: onSocket)

        let listener = try XCTUnwrap(manager.listeners[port])
        let ready = try await poll(seconds: 3) { listener.listenerState == .ready }
        XCTAssertTrue(ready, "the listener must bind port \(port)")
    }

    /// Checks `condition` every 10 ms until it holds or the deadline passes.
    @MainActor
    private func poll(seconds: Double, _ condition: () -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(seconds)

        while ContinuousClock.now < deadline {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(10))
        }

        return condition()
    }
}

/// A tool that has been started. Everything it prints goes to a file, as it
/// does when a script redirects it.
private struct RunningTool {

    let process: Process
    let log: URL

    var output: String {
        (try? String(contentsOf: log, encoding: .utf8)) ?? ""
    }

    func stop() {
        if process.isRunning { process.terminate() }
        try? FileManager.default.removeItem(at: log)
    }
}

/// What the test's end of the link has seen. The task that owns the socket
/// writes it and the test reads it.
private final class Link: Sendable {

    struct Seen {
        var up = false
        var streamId: String?
        var peerSocketId: UInt32?
        var outbound: SrtSocketOutbound?
        var payload = Data()
    }

    let seen = Mutex(Seen())
}

/// Owns the socket as an application does: one task pulls its events and
/// calls `process`.
private nonisolated func own(_ socket: sending SrtSocket, _ link: Link) {
    let streamId = socket.streamId
    let peerSocketId = socket.peerSocketId
    let outbound = socket.outbound

    link.seen.withLock {
        $0.up = true
        $0.streamId = streamId
        $0.peerSocketId = peerSocketId
        $0.outbound = outbound
    }

    Task.detached {
        for await event in socket.events {
            for frame in socket.process(event) {
                link.seen.withLock { $0.payload.append(frame.payload) }
            }
        }
    }
}

/// A UDP socket, to hold a port or to send to one on the loopback interface.
private final class UdpSocket {

    private let descriptor: Int32

    init() throws {
        descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// Takes `port` on every interface, as the tools do.
    convenience init(boundTo port: UInt16) throws {
        try self.init()
        var address = Self.address(INADDR_ANY, port)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    deinit {
        close(descriptor)
    }

    /// Returns the number of bytes sent, or -1.
    func send(_ data: Data, toPort port: UInt16) -> Int {
        var address = Self.address(INADDR_LOOPBACK, port)
        return data.withUnsafeBytes { bytes in
            withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(descriptor, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private static func address(_ host: UInt32, _ port: UInt16) -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = host.bigEndian
        return address
    }
}
