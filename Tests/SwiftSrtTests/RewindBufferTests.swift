import XCTest
@testable import SwiftSrtMedia

/// The rewind buffer with made-up pictures: what it keeps, what it lets go,
/// and which picture answers for a time.
final class RewindBufferTests: XCTestCase {

    private let sps: [UInt8] = [0x67, 0x64, 0x00, 0x1E, 0xAC, 0xB4, 0x05, 0x01, 0x7F, 0xCB, 0x80, 0x88, 0x00, 0x00, 0x03,
                                0x00, 0x08, 0x00, 0x00, 0x03, 0x01, 0xE4, 0x78, 0xB1, 0x75]
    private let pps: [UInt8] = [0x68, 0xEF, 0x0F, 0xCB]
    private let idr: [UInt8] = [0x65, 0x88, 0x80, 0x10]
    private let slice: [UInt8] = [0x41, 0x9A, 0x01, 0x02]

    /// One picture at `frame`, 30 a second, a keyframe where asked, padded
    /// to `bytes`.
    private func picture(_ frame: Int, keyframe: Bool = false, bytes: Int = 0, dts: Int? = nil) -> AccessUnit {
        var nals: [[UInt8]] = keyframe ? [sps, pps, idr] : [slice]
        if bytes > 0 { nals[nals.count - 1] += [UInt8](repeating: 0xAB, count: bytes) }
        return AccessUnit(pid: 0x100, streamType: .h264, presentationTimeStamp: Int64(frame) * 3_000,
                          decodeTimeStamp: dts.map { Int64($0) * 3_000 }, data: Data(nals.flatMap { [0, 0, 0, 1] + $0 }))
    }

    /// `seconds` of 30 fps video with a keyframe every `gop` pictures.
    private func fill(_ buffer: inout RewindBuffer, frames: Int, gop: Int = 30, bytes: Int = 0) {
        for frame in 0..<frames {
            buffer.append(picture(frame, keyframe: frame % gop == 0, bytes: bytes))
        }
    }

    // MARK: Keeping

    func testStartsAtAKeyframe() {
        var buffer = RewindBuffer()
        XCTAssertNil(buffer.append(picture(0)), "nothing before a keyframe can be decoded")
        XCTAssertEqual(buffer.skipped, 1)
        let first = buffer.append(picture(1, keyframe: true))
        XCTAssertEqual(first?.ordinal, 0)
        XCTAssertEqual(first?.isKeyframe, true)
        XCTAssertNotNil(buffer.append(picture(2)))
        XCTAssertEqual(buffer.count, 2)
        XCTAssertEqual(buffer.startTime, 3_000)
        XCTAssertEqual(buffer.endTime, 6_000)
    }

    func testAudioAndUnitsWithoutATimeAreNotKept() {
        var buffer = RewindBuffer()
        XCTAssertNil(buffer.append(AccessUnit(pid: 0x101, streamType: .adtsAac, presentationTimeStamp: 0, decodeTimeStamp: nil,
                                              data: Data([0xFF, 0xF1]))))
        XCTAssertNil(buffer.append(AccessUnit(pid: 0x100, streamType: .h264, presentationTimeStamp: nil, decodeTimeStamp: nil,
                                              data: Data([0, 0, 0, 1] + idr))))
        XCTAssertTrue(buffer.isEmpty)
    }

    /// Ten seconds of window, a keyframe a second: the oldest group goes
    /// only once the rest reaches the whole ten seconds back, so the buffer
    /// holds between ten and eleven seconds, and never a part of a group.
    func testTrimsWholeKeyframeGroupsToTheWindow() {
        var buffer = RewindBuffer(window: .seconds(10))
        fill(&buffer, frames: 330)
        XCTAssertEqual(buffer.count, 330, "11 seconds less a frame: the first group is still needed")
        XCTAssertEqual(buffer.evicted, 0)

        buffer.append(picture(330))
        XCTAssertEqual(buffer.first?.isKeyframe, true)
        XCTAssertEqual(buffer.startTime, 30 * 3_000, "the first second went, whole")
        XCTAssertEqual(buffer.endTime, 330 * 3_000)
        XCTAssertEqual(buffer.evicted, 30)
        XCTAssertEqual(buffer.count, 301)
        XCTAssertEqual(buffer.duration, .seconds(10))
    }

    func testTrimsToCapacity() {
        var buffer = RewindBuffer(window: .seconds(600), capacity: 150_000)
        fill(&buffer, frames: 90, bytes: 2_000)
        XCTAssertLessThanOrEqual(buffer.bytes, 150_000)
        XCTAssertEqual(buffer.first?.isKeyframe, true)
        XCTAssertEqual(buffer.first?.time, 30 * 3_000, "the oldest group went")
        XCTAssertEqual(buffer.evicted, 30)
    }

    /// One group alone can be as long as it likes.
    func testTheNewestGroupAlwaysStays() {
        var buffer = RewindBuffer(window: .seconds(1))
        fill(&buffer, frames: 300, gop: 300)
        XCTAssertEqual(buffer.count, 300)
        XCTAssertEqual(buffer.evicted, 0)
    }

    /// The time jumps back a second or more: a loop or a restart. The buffer
    /// starts over, and says so with its generation.
    func testABackwardsJumpStartsANewTimeline() {
        var buffer = RewindBuffer()
        fill(&buffer, frames: 60)
        XCTAssertEqual(buffer.generation, 0)
        XCTAssertNotNil(buffer.append(picture(0, keyframe: true)))
        XCTAssertEqual(buffer.generation, 1)
        XCTAssertEqual(buffer.count, 1)
        XCTAssertEqual(buffer.startTime, 0)
        XCTAssertEqual(buffer.endTime, 0)
        XCTAssertEqual(buffer.first?.ordinal, 60, "ordinals never start over")
    }

    /// B-frames: a picture a few frames earlier than the last is reordering,
    /// not a restart.
    func testReorderingIsNotARestart() {
        var buffer = RewindBuffer()
        buffer.append(picture(0, keyframe: true))
        buffer.append(picture(3, dts: 1))
        buffer.append(picture(1, dts: 2))
        buffer.append(picture(2, dts: 3))
        XCTAssertEqual(buffer.generation, 0)
        XCTAssertEqual(buffer.count, 4)
        XCTAssertEqual(buffer.endTime, 3 * 3_000, "the live edge is the latest time, not the last unit's")
    }

    // MARK: Lookup

    func testEntriesByOrdinalAfterTrimming() throws {
        var buffer = RewindBuffer(window: .seconds(2))
        fill(&buffer, frames: 100)
        XCTAssertEqual(buffer.evicted, 30, "frames 0 to 29 went once 30 to 99 covered the two seconds")
        let first = try XCTUnwrap(buffer.first)
        XCTAssertEqual(first.ordinal, 30)
        XCTAssertNil(buffer.entry(ordinal: 29))
        XCTAssertEqual(buffer.entry(ordinal: 45)?.time, 45 * 3_000)
        XCTAssertEqual(buffer.entries(from: 40, through: 42).map(\.ordinal), [40, 41, 42])
        XCTAssertTrue(buffer.entries(from: 42, through: 40).isEmpty)
        XCTAssertTrue(buffer.entries(from: 100, through: 101).isEmpty)
        XCTAssertEqual(buffer.keyframe(atOrBefore: 59)?.ordinal, 30)
        XCTAssertEqual(buffer.keyframe(atOrBefore: 60)?.ordinal, 60)
        XCTAssertEqual(buffer.keyframe(atOrBefore: 99)?.ordinal, 90)
    }

    func testPictureForATime() {
        var buffer = RewindBuffer()
        fill(&buffer, frames: 60)
        XCTAssertEqual(buffer.picture(atOrBefore: 10 * 3_000)?.time, 10 * 3_000)
        XCTAssertEqual(buffer.picture(atOrBefore: 10 * 3_000 + 1_500)?.time, 10 * 3_000, "between two pictures, the earlier one is on screen")
        XCTAssertNil(buffer.picture(atOrBefore: -1))
        XCTAssertEqual(buffer.picture(atOrBefore: 1_000_000)?.time, 59 * 3_000)
        XCTAssertEqual(buffer.picture(after: 10 * 3_000)?.time, 11 * 3_000)
        XCTAssertEqual(buffer.picture(after: 10 * 3_000 + 1)?.time, 11 * 3_000)
        XCTAssertNil(buffer.picture(after: 59 * 3_000))
        XCTAssertEqual(buffer.picture(before: 10 * 3_000)?.time, 9 * 3_000)
        XCTAssertNil(buffer.picture(before: 0))
    }

    /// With B-frames the next picture to show can come earlier in decode
    /// order than the one on screen; lookups go by time, not order.
    func testStepsFollowPresentationOrderWithBFrames() {
        var buffer = RewindBuffer()
        buffer.append(picture(0, keyframe: true))
        buffer.append(picture(3, dts: 1))
        buffer.append(picture(1, dts: 2))
        buffer.append(picture(2, dts: 3))
        buffer.append(picture(6, dts: 4))
        buffer.append(picture(4, dts: 5))
        buffer.append(picture(5, dts: 6))
        XCTAssertEqual(buffer.picture(after: 2 * 3_000)?.ordinal, 1, "picture 3 was decoded second")
        XCTAssertEqual(buffer.picture(after: 3 * 3_000)?.ordinal, 5)
        XCTAssertEqual(buffer.picture(before: 3 * 3_000)?.ordinal, 3)
        XCTAssertEqual(buffer.pictureCount, 7)
    }

    func testDurationAndRemoveAll() {
        var buffer = RewindBuffer()
        XCTAssertEqual(buffer.duration, .zero)
        fill(&buffer, frames: 31)
        XCTAssertEqual(buffer.duration, .seconds(1))
        buffer.removeAll()
        XCTAssertTrue(buffer.isEmpty)
        XCTAssertEqual(buffer.bytes, 0)
        XCTAssertNil(buffer.startTime)
        XCTAssertNil(buffer.endTime)
    }
}
