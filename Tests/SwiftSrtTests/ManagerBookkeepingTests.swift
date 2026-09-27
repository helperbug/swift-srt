import XCTest
import Network
import Synchronization
@testable import SwiftSrt

/// The manager's registries, with stand-in flows.
final class ManagerBookkeepingTests: XCTestCase {

    /// removeListener closes the flows that listener accepted and no others:
    /// a flow we called out on can have the same port number at its far end.
    @MainActor
    func testRemoveListenerSparesOutboundFlowsToTheSamePortNumber() async throws {
        let log = LogService()
        let manager = SrtPortManagerService(logService: log)
        try manager.addListener(port: 23067) { _ in }

        let accepted = Flow(header: header(port: 50001), listenerPort: 23067)
        let outbound = Flow(header: header(port: 50002), listenerPort: nil)
        manager.addConnection(header: accepted.udpHeader, connection: accepted)
        manager.addConnection(header: outbound.udpHeader, connection: outbound)

        manager.removeListener(port: 23067)
        XCTAssertTrue(accepted.closed, "the accepted flow is closed")
        XCTAssertFalse(outbound.closed, "the outbound flow is not")
        XCTAssertEqual(manager.connections.count, 1)

        manager.shutdown()
        XCTAssertTrue(outbound.closed, "shutdown with no port closes everything")
        XCTAssertTrue(manager.connections.isEmpty)
        XCTAssertTrue(manager.listeners.isEmpty)
    }

    /// Both flows end at remote port 23067, as a caller's flow to a listener
    /// on that port would; only the local port differs.
    private func header(port: UInt16) -> UdpHeader {
        UdpHeader(local: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(integerLiteral: port)),
                  remote: .hostPort(host: "127.0.0.1", port: 23067))
    }
}

private final class Flow: SrtConnectionProtocol {
    let udpHeader: UdpHeader
    let connectionState = ConnectionStates.ready
    let socketIds: [UInt32] = []
    let listenerPort: UInt16?
    private let state = Mutex(false)

    init(header: UdpHeader, listenerPort: UInt16?) {
        self.udpHeader = header
        self.listenerPort = listenerPort
    }

    var closed: Bool { state.withLock { $0 } }
    var isClosed: Bool { closed }
    func cancel() { shutdown() }
    func shutdown() { state.withLock { $0 = true } }
}
