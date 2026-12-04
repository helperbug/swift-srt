import XCTest
@testable import SrtNetem

final class ImpairmentTests: XCTestCase {

    func testSameSeedSameDecisions() {
        var a = Impairment(profile: ImpairmentProfile(loss: 0.3, reorder: 0.1), seed: 7)
        var b = Impairment(profile: ImpairmentProfile(loss: 0.3, reorder: 0.1), seed: 7)

        let first = (0..<1000).map { _ in a.decide() }
        let second = (0..<1000).map { _ in b.decide() }

        XCTAssertEqual(first, second, "a seed must replay exactly")
    }

    func testDifferentSeedsDiffer() {
        var a = Impairment(profile: ImpairmentProfile(loss: 0.3), seed: 1)
        var b = Impairment(profile: ImpairmentProfile(loss: 0.3), seed: 2)

        let first = (0..<1000).map { _ in a.decide() }
        let second = (0..<1000).map { _ in b.decide() }

        XCTAssertNotEqual(first, second)
    }

    func testLossRateMatchesProfile() {
        var impairment = Impairment(profile: ImpairmentProfile(loss: 0.05), seed: 42)
        let count = 100_000
        let dropped = (0..<count).filter { _ in impairment.decide() == .drop }.count
        let rate = Double(dropped) / Double(count)

        XCTAssertEqual(rate, 0.05, accuracy: 0.005, "5% loss should come out near 5%")
    }

    func testZeroNeverDropsAndOneAlwaysDrops() {
        var clean = Impairment(profile: .clean, seed: 3)
        var dead = Impairment(profile: ImpairmentProfile(loss: 1), seed: 3)

        XCTAssertTrue((0..<1000).allSatisfy { _ in clean.decide() == .forward })
        XCTAssertTrue((0..<1000).allSatisfy { _ in dead.decide() == .drop })
    }

    func testProfileClampsToUnitInterval() {
        let profile = ImpairmentProfile(loss: 3, reorder: -1)
        XCTAssertEqual(profile.loss, 1)
        XCTAssertEqual(profile.reorder, 0)
    }

    /// Named drops count first copies of data packets toward the target
    /// only: control packets, copies sent again and the other direction
    /// pass, and nothing random happens to the rest when the loss is zero.
    func testNamedFirstCopiesAreDroppedOnce() {
        var impairment = Impairment(profile: ImpairmentProfile(dropFirstCopies: [1, 3]), seed: 9)

        /// Byte 0 carries the control bit; byte 4 the retransmitted bit.
        func data(retransmitted: Bool = false) -> Data {
            var datagram = Data(repeating: 0, count: 20)
            datagram[4] = retransmitted ? 0x04 : 0
            return datagram
        }
        let control = Data([0x80] + [UInt8](repeating: 0, count: 19))

        XCTAssertEqual(impairment.decide(control, towardTarget: true), .forward, "control packets are not counted")
        XCTAssertEqual(impairment.decide(data(), towardTarget: false), .forward, "the other way is not counted")
        XCTAssertEqual(impairment.decide(data(), towardTarget: true), .drop, "the first data packet")
        XCTAssertEqual(impairment.decide(data(retransmitted: true), towardTarget: true), .forward, "its copy passes")
        XCTAssertEqual(impairment.decide(data(), towardTarget: true), .forward, "the second")
        XCTAssertEqual(impairment.decide(data(), towardTarget: true), .drop, "the third")
        XCTAssertEqual(impairment.decide(data(), towardTarget: true), .forward)
        XCTAssertFalse(Impairment.isFirstCopy(Data(repeating: 0, count: 8)), "too short to be a packet")
    }
}
