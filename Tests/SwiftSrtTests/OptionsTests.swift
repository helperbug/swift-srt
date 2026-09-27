import XCTest
import Network
@testable import SwiftSrt

/// SrtOptions: libsrt's defaults, and the ranges libsrt's socket options
/// enforce, checked before anything goes on the wire.
final class OptionsTests: XCTestCase {

    func testDefaultsAreLibsrts() throws {
        let options = SrtOptions()
        XCTAssertEqual(options.latency, .milliseconds(120))
        XCTAssertNil(options.passphrase)
        XCTAssertNil(options.keyLength)
        XCTAssertEqual(options.payloadSize, 1316)
        XCTAssertEqual(options.connectTimeout, .seconds(3))
        XCTAssertEqual(options.peerIdleTimeout, .seconds(5))
        XCTAssertEqual(options.keyRefreshRate, 1 << 24)
        XCTAssertEqual(options.keyPreAnnounce, 1 << 16)
        XCTAssertNoThrow(try options.validate())
    }

    func testPassphraseIsTenToEightyBytes() {
        for (text, valid) in [(String(repeating: "x", count: 9), false), (String(repeating: "x", count: 10), true),
                              (String(repeating: "x", count: 80), true), (String(repeating: "x", count: 81), false),
                              ("", false), (String(repeating: "€", count: 26), true), (String(repeating: "€", count: 27), false)] {
            var options = SrtOptions()
            options.passphrase = text
            if valid {
                XCTAssertNoThrow(try options.validate(), "\(text.utf8.count) bytes")
            } else {
                XCTAssertThrowsError(try options.validate(), "\(text.utf8.count) bytes")
            }
        }
    }

    func testRanges() {
        func rejects(_ change: (inout SrtOptions) -> Void, _ what: String) {
            var options = SrtOptions()
            change(&options)
            XCTAssertThrowsError(try options.validate(), what) { error in
                guard case SrtError.invalidOptions = error else { return XCTFail("\(what): \(error)") }
            }
        }
        rejects({ $0.latency = .milliseconds(65_536) }, "latency above 65535 ms")
        rejects({ $0.latency = .milliseconds(-1) }, "negative latency")
        rejects({ $0.payloadSize = 0 }, "empty payload")
        rejects({ $0.payloadSize = 1457 }, "payload past 1456")
        rejects({ $0.streamId = String(repeating: "s", count: 513) }, "stream ID past 512 bytes")
        rejects({ $0.connectTimeout = .zero }, "zero connect timeout")
        rejects({ $0.keyRefreshRate = 600; $0.keyPreAnnounce = 300 }, "pre-announce at half the refresh")

        var edge = SrtOptions()
        edge.latency = .milliseconds(65_535)
        edge.payloadSize = 1456
        edge.streamId = String(repeating: "s", count: 512)
        edge.keyRefreshRate = 600
        edge.keyPreAnnounce = 299
        XCTAssertNoThrow(try edge.validate(), "every value at its limit")
    }

    /// Each setup call checks first: nothing is bound, called or registered.
    @MainActor
    func testSetupThrowsBeforeAnythingIsCreated() async {
        let manager = SrtPortManagerService()
        let short = SrtOptions.testing(passphrase: "short")

        XCTAssertThrowsError(try manager.addListener(port: 23201, options: short) { _ in })
        do {
            _ = try await manager.connect(host: "127.0.0.1", port: 23202, options: short)
            XCTFail("connect must refuse the options")
        } catch {
            guard case .invalidOptions = error as? SrtError else { return XCTFail("\(error)") }
        }
        do {
            _ = try await manager.rendezvous(host: "127.0.0.1", port: 23203, localPort: 23204, options: short)
            XCTFail("rendezvous must refuse the options")
        } catch {
            guard case .invalidOptions = error as? SrtError else { return XCTFail("\(error)") }
        }
        XCTAssertTrue(manager.listeners.isEmpty)
        XCTAssertTrue(manager.connections.isEmpty)
    }

    /// The options reach the socket: payload size is the smaller of the
    /// option and what the MSS allows.
    func testPayloadSizeOptionCapsTheSocket() {
        var options = SrtOptions()
        options.payloadSize = 1000
        XCTAssertEqual(min(SrtHandshake.payloadSize(forMss: 1500), options.payloadSize), 1000)
        XCTAssertEqual(min(SrtHandshake.payloadSize(forMss: 1200), options.payloadSize), 1000)
        XCTAssertEqual(min(SrtHandshake.payloadSize(forMss: 1000), options.payloadSize), 956)
    }
}
