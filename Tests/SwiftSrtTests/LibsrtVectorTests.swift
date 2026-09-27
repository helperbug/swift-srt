import XCTest
@testable import SwiftSrt

/// Bytes captured from srt-live-transmit 1.5.7, as a caller with the
/// passphrase below, through a UDP relay into srt-receive: its handshake key
/// material at AES-128 and at AES-256 (pbkeylen=32), a data packet sealed
/// under the even key, a refresh with both keys (kmrefreshrate=100), and a
/// data packet sealed under the new odd key. Each payload is 32 bytes the
/// feeder wrote: "libsrt 1.5.7 vector NNNN " padded with dots.
final class LibsrtVectorTests: XCTestCase {

    private let passphrase = "correct-horse-battery"

    /// KMREQ from the conclusion request, AES-128: 16 bytes of header, the
    /// 16-byte salt, the 16-byte key wrapped to 24.
    private let keyMaterial128 = hex(
        "12202901 00000000 02000200 00000404 4a31dede 75e3150d f22d9178 b3237911" +
        "dcb43dac 790e50d2 811228f7 87d48eb1 c4ccaf4f 95f37cb6"
    )

    /// The same at pbkeylen=32: the key wrapped to 40 bytes.
    private let keyMaterial256 = hex(
        "12202901 00000000 02000200 00000408 803955b6 5e791bf9 85539d24 421563bd" +
        "95735b32 49dcdef7 0014f51a c3dd1cbc 2be08b9b b19b0e57 3479648b e74228c0" +
        "f407502c fd83bbdb"
    )

    /// Data packet 462115844, the first of the stream, KK = even.
    private let evenPacket = hex(
        "1b8b5404 c8000001 000fd144 14e79efa bfa7dd32 a45b383f 8cc8aea4 223dbfd9" +
        "b476e574 c4bd7990 fda06c47 dc622625"
    )

    /// The key refresh libsrt sent after 100 packets: both keys, even first.
    private let refreshKeyMaterial = hex(
        "12202903 00000000 02000200 00000404 4a31dede 75e3150d f22d9178 b3237911" +
        "4adc37f1 b99ad244 508d3cb7 21177f84 36ad2bb9 977d4e7d ce827cc7 65b5a2f6" +
        "61095e32 daa610d2"
    )

    /// Data packet 100 of the stream, the first sealed under the odd key.
    private let oddPacket = hex(
        "1b8b5468 d0000065 00179083 14e79efa 212f9ee1 4d7ae8b0 ca1445f2 61a9beb0" +
        "4e650340 00823970 40a6f45a 67407c68"
    )

    private func refusal(_ result: Result<SrtEncryption, SrtEncryptionError>) -> SrtEncryptionError? {
        if case .failure(let error) = result { return error }
        return nil
    }

    private func plaintext(_ index: Int) -> Data {
        var text = Data(String(format: "libsrt 1.5.7 vector %04d ", index).utf8)
        text.append(Data(repeating: UInt8(ascii: "."), count: 32 - text.count))
        return text
    }

    func testHandshakeKeyMaterialOpensLibsrtData() throws {
        XCTAssertEqual(keyMaterial128.count, 56)
        let receiver = try SrtEncryption.respond(toKeyMaterial: keyMaterial128, passphrase: passphrase).get()
        XCTAssertEqual(receiver.keyLength, 16)
        XCTAssertEqual(receiver.encryptionField, 2)

        let packet = try XCTUnwrap(DataPacketFrame(evenPacket))
        XCTAssertEqual(packet.packetSequenceNumber, 462115844)
        XCTAssertEqual(packet.encryptionFlags, KeyMaterialFrame.KeyFlags.even.rawValue)
        XCTAssertEqual(receiver.decrypt(packet.payload, sequence: packet.packetSequenceNumber, keyFlags: .even), plaintext(0))
    }

    func testWrongPassphraseIsABadSecret() {
        XCTAssertEqual(refusal(SrtEncryption.respond(toKeyMaterial: keyMaterial128, passphrase: "not the passphrase")), .badSecret)
        XCTAssertEqual(refusal(SrtEncryption.respond(toKeyMaterial: keyMaterial128, passphrase: nil)), .noSecret)
    }

    func testAes256KeyMaterial() throws {
        XCTAssertEqual(keyMaterial256.count, 72)
        let receiver = try SrtEncryption.respond(toKeyMaterial: keyMaterial256, passphrase: passphrase).get()
        XCTAssertEqual(receiver.keyLength, 32)
        XCTAssertEqual(receiver.encryptionField, 4)
    }

    /// The refresh installs on the receive side; the packet under the new
    /// odd key opens, and the one under the old even key still does.
    func testRefreshFromLibsrtIsInstalled() throws {
        let receiver = try SrtEncryption.respond(toKeyMaterial: keyMaterial128, passphrase: passphrase).get()

        XCTAssertEqual(refreshKeyMaterial.count, 72)
        XCTAssertEqual(refreshKeyMaterial[3] & 0x03, 0b11, "both keys")
        XCTAssertEqual(receiver.install(keyMaterial: refreshKeyMaterial), .success(refreshKeyMaterial), "echoed as the KMRSP")

        let odd = try XCTUnwrap(DataPacketFrame(oddPacket))
        XCTAssertEqual(odd.encryptionFlags, KeyMaterialFrame.KeyFlags.odd.rawValue)
        XCTAssertEqual(receiver.decrypt(odd.payload, sequence: odd.packetSequenceNumber, keyFlags: .odd), plaintext(100))

        let even = try XCTUnwrap(DataPacketFrame(evenPacket))
        XCTAssertEqual(receiver.decrypt(even.payload, sequence: even.packetSequenceNumber, keyFlags: .even), plaintext(0))
    }
}

/// Hexadecimal as a capture prints it; spaces are for the eye.
private func hex(_ text: String) -> Data {
    let digits = Array(text.filter { !$0.isWhitespace })
    precondition(digits.count % 2 == 0, "an odd number of digits is a typing error")
    return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...$0 + 1]), radix: 16)! })
}
