import XCTest
@testable import SwiftSrt

/// The srt:// address form, in and out.
final class SrtURLTests: XCTestCase {

    func testCallerWithOptions() throws {
        let url = try SrtURL("srt://10.0.0.5:9000?streamid=camera-2&passphrase=correct-horse-battery&pbkeylen=32&latency=200")
        XCTAssertEqual(url.mode, .caller)
        XCTAssertEqual(url.host, "10.0.0.5")
        XCTAssertEqual(url.port, 9000)
        XCTAssertEqual(url.options.streamId, "camera-2")
        XCTAssertEqual(url.options.passphrase, "correct-horse-battery")
        XCTAssertEqual(url.options.keyLength, .aes256)
        XCTAssertEqual(url.options.latency, .milliseconds(200))
        XCTAssertEqual(url.description, "srt://10.0.0.5:9000?streamid=camera-2&passphrase=correct-horse-battery&pbkeylen=32&latency=200")
        XCTAssertEqual(url.redacted, "srt://10.0.0.5:9000?streamid=camera-2&passphrase=•••••&pbkeylen=32&latency=200")
    }

    func testNoHostIsAListener() throws {
        for text in ["srt://:9000", "srt://0.0.0.0:9000", "srt://10.0.0.5:9000?mode=listener"] {
            let url = try SrtURL(text)
            XCTAssertEqual(url.mode, .listener, text)
            XCTAssertEqual(url.host, "", text)
            XCTAssertEqual(url.port, 9000, text)
        }
        XCTAssertEqual(try SrtURL("srt://:9000").description, "srt://:9000")
        XCTAssertEqual(try SrtURL("srt://:9000?adapter=192.168.1.4").localAddress, "192.168.1.4")
    }

    func testRendezvousBindsItsOwnPort() throws {
        let url = try SrtURL("srt://10.0.0.7:9300?mode=rendezvous&port=9301")
        XCTAssertEqual(url.mode, .rendezvous)
        XCTAssertEqual(url.localPort, 9301)
        XCTAssertEqual(url.description, "srt://10.0.0.7:9300?mode=rendezvous&port=9301")
    }

    func testIPv6HostKeepsItsBrackets() throws {
        let url = try SrtURL("srt://[::1]:9000?streamid=a")
        XCTAssertEqual(url.host, "::1")
        XCTAssertEqual(url.description, "srt://[::1]:9000?streamid=a")
    }

    func testLibsrtLatencyKnobsTakeTheLarger() throws {
        XCTAssertEqual(try SrtURL("srt://h:1?rcvlatency=300&peerlatency=120").options.latency, .milliseconds(300))
        XCTAssertEqual(try SrtURL("srt://h:1?conntimeo=5000&peeridletimeo=8000&payloadsize=1316&kmrefreshrate=4096&kmpreannounce=1024").options.connectTimeout, .seconds(5))
    }

    func testRejectsWhatItCannotRead() {
        for text in ["http://10.0.0.5:9000", "srt://10.0.0.5", "srt://10.0.0.5:9000?mode=sideways", "srt://10.0.0.5:9000?pbkeylen=20",
                     "srt://10.0.0.5:9000?latency=soon", "srt://10.0.0.5:9000?colour=blue", "srt://:9000?mode=caller"] {
            XCTAssertThrowsError(try SrtURL(text), text) { error in
                guard case .invalidURL = error as? SrtError else { return XCTFail("\(text): \(error)") }
            }
        }
    }

    func testEscapesWhatItWrites() throws {
        var url = SrtURL(mode: .caller, host: "cam.local", port: 9000)
        url.options.streamId = "#!::r=live/a&b"
        let text = url.description
        XCTAssertEqual(text, "srt://cam.local:9000?streamid=%23!::r=live/a%26b".replacingOccurrences(of: "r=live", with: "r%3Dlive"))
        XCTAssertEqual(try SrtURL(text).options.streamId, "#!::r=live/a&b")
    }
}
