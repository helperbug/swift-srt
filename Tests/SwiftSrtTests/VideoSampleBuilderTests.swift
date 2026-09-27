import XCTest
import CoreMedia
@testable import SwiftSrtMedia

/// The sample builder with real parameter sets and made-up slices: CoreMedia
/// reads the parameter sets to describe the format and does not parse the
/// slice data, so no decoder is needed.
final class VideoSampleBuilderTests: XCTestCase {

    // MARK: Fixtures

    /// H.264 High profile, 640x360, from an x264 encode.
    private let sps360: [UInt8] = [0x67, 0x64, 0x00, 0x1E, 0xAC, 0xB4, 0x05, 0x01, 0x7F, 0xCB, 0x80, 0x88, 0x00, 0x00, 0x03,
                                   0x00, 0x08, 0x00, 0x00, 0x03, 0x01, 0xE4, 0x78, 0xB1, 0x75]
    /// The same encoder at 1280x720.
    private let sps720: [UInt8] = [0x67, 0x64, 0x00, 0x1F, 0xAC, 0xB4, 0x02, 0x80, 0x2D, 0xD8, 0x08, 0x80, 0x00, 0x00, 0x03,
                                   0x00, 0x80, 0x00, 0x00, 0x1E, 0x47, 0x8C, 0x19, 0x50]
    private let pps: [UInt8] = [0x68, 0xEF, 0x0F, 0xCB]
    private let aud: [UInt8] = [0x09, 0xF0]
    private let idr: [UInt8] = [0x65, 0x88, 0x80, 0x10]
    private let slice: [UInt8] = [0x41, 0x9A, 0x01, 0x02]

    /// HEVC Main, 64x64, from a libx265 encode.
    private let vps: [UInt8] = [0x40, 0x01, 0x0C, 0x01, 0xFF, 0xFF, 0x01, 0x60, 0x00, 0x00, 0x03, 0x00, 0x90, 0x00, 0x00, 0x03,
                                0x00, 0x00, 0x03, 0x00, 0x1E, 0x92, 0x80, 0x90]
    private let hevcSps: [UInt8] = [0x42, 0x01, 0x01, 0x01, 0x60, 0x00, 0x00, 0x03, 0x00, 0x90, 0x00, 0x00, 0x03, 0x00, 0x00,
                                    0x03, 0x00, 0x1E, 0xA0, 0x20, 0x81, 0x05, 0x96, 0x4A, 0x92, 0x4C, 0xAF, 0x01, 0x68, 0x08,
                                    0x00, 0x00, 0x03, 0x00, 0x08, 0x00, 0x00, 0x03, 0x00, 0xF0, 0x40]
    private let hevcPps: [UInt8] = [0x44, 0x01, 0xC1, 0x72, 0xB4, 0x22, 0x40]
    /// Slices by type: IDR_N_LP 20, CRA 21, RASL_N 8, TRAIL_R 1.
    private let hevcIdr: [UInt8] = [0x28, 0x01, 0xAF, 0x08]
    private let cra: [UInt8] = [0x2A, 0x01, 0xAF, 0x08]
    private let rasl: [UInt8] = [0x10, 0x01, 0xD0, 0x09]
    private let trail: [UInt8] = [0x02, 0x01, 0xD0, 0x09]

    /// Annex B: each NAL unit after a four-byte start code.
    private func annexB(_ units: [UInt8]...) -> Data {
        Data(units.flatMap { [0, 0, 0, 1] + $0 })
    }

    private func unit(_ data: Data, _ type: ElementaryStreamType = .h264, pts: Int64? = 6_000, dts: Int64? = 3_000,
                      followsLoss: Bool = false) -> AccessUnit {
        AccessUnit(pid: 0x100, streamType: type, presentationTimeStamp: pts, decodeTimeStamp: dts, data: data, followsLoss: followsLoss)
    }

    private func notSync(_ sample: CMSampleBuffer?) -> Bool? {
        sample?.sampleAttachments.first?[.notSync] as? Bool
    }

    // MARK: Splitting

    func testSplitsOnThreeAndFourByteStartCodes() {
        let data = Data([0, 0, 1, 0x67, 0xAA, 0, 0, 0, 1, 0x68, 0xBB, 0xCC, 0, 0, 1, 0x65])
        XCTAssertEqual(VideoSampleBuilder.nalUnits(in: data), [Data([0x67, 0xAA]), Data([0x68, 0xBB, 0xCC]), Data([0x65])],
                       "the last unit runs to the end with no start code after it")
    }

    func testLeavesEmulationPreventionBytes() {
        let data = Data([0, 0, 0, 1, 0x65, 0x00, 0x00, 0x03, 0x01, 0x42])
        XCTAssertEqual(VideoSampleBuilder.nalUnits(in: data), [Data([0x65, 0x00, 0x00, 0x03, 0x01, 0x42])])
    }

    func testNoStartCodeIsNoUnits() {
        XCTAssertTrue(VideoSampleBuilder.nalUnits(in: Data([0x65, 0x88, 0x80])).isEmpty)
    }

    // MARK: H.264

    func testPredictedPictureBeforeAKeyframeIsHeldBack() throws {
        let builder = VideoSampleBuilder()
        XCTAssertNil(try builder.sampleBuffer(for: unit(annexB(sps360, pps, slice))))
        XCTAssertFalse(builder.hasKeyframe)
    }

    /// The delimiter and parameter sets are left out of the sample; the
    /// slice goes in with its length ahead of it; the times carry over.
    func testKeyframeMakesASyncSample() throws {
        let builder = VideoSampleBuilder()
        let sample = try XCTUnwrap(try builder.sampleBuffer(for: unit(annexB(aud, sps360, pps, idr))))

        let format = try XCTUnwrap(sample.formatDescription)
        XCTAssertEqual(format.dimensions.width, 640)
        XCTAssertEqual(format.dimensions.height, 360)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(format), kCMVideoCodecType_H264)

        XCTAssertEqual(sample.totalSampleSize, 4 + idr.count)
        XCTAssertEqual(Array(try XCTUnwrap(sample.dataBuffer).dataBytes()), [0, 0, 0, 4] + idr)
        XCTAssertEqual(sample.presentationTimeStamp, CMTime(value: 6_000, timescale: 90_000))
        XCTAssertEqual(sample.decodeTimeStamp, CMTime(value: 3_000, timescale: 90_000))
        XCTAssertEqual(notSync(sample), false)

        let next = try builder.sampleBuffer(for: unit(annexB(slice), pts: 9_000, dts: 6_000))
        XCTAssertEqual(notSync(next), true, "a predicted picture cannot be started from")
    }

    func testTwoSlicesMakeOneSample() throws {
        let builder = VideoSampleBuilder()
        let sample = try XCTUnwrap(try builder.sampleBuffer(for: unit(annexB(sps360, pps, idr, idr))))
        XCTAssertEqual(sample.numSamples, 1)
        XCTAssertEqual(sample.totalSampleSize, 2 * (4 + idr.count))
    }

    func testNewSequenceParameterSetChangesTheFormat() throws {
        let builder = VideoSampleBuilder()
        _ = try builder.sampleBuffer(for: unit(annexB(sps360, pps, idr)))
        let sample = try XCTUnwrap(try builder.sampleBuffer(for: unit(annexB(sps720, pps, idr))))
        XCTAssertEqual(sample.formatDescription?.dimensions.width, 1280)
        XCTAssertEqual(sample.formatDescription?.dimensions.height, 720)
    }

    func testAudioIsNotVideo() throws {
        let builder = VideoSampleBuilder()
        _ = try builder.sampleBuffer(for: unit(annexB(sps360, pps, idr)))
        XCTAssertNil(try builder.sampleBuffer(for: unit(Data([0xFF, 0xF1, 0x50]), .adtsAac)))
        XCTAssertEqual(builder.codec, .h264, "audio leaves the video state alone")
        XCTAssertNotNil(try builder.sampleBuffer(for: unit(annexB(slice))))
    }

    // MARK: Loss

    /// Under the default policy a loss holds pictures back until the next
    /// keyframe; a flush does too, under either policy.
    func testLossClosesTheGateUntilTheNextKeyframe() throws {
        let builder = VideoSampleBuilder()
        XCTAssertNotNil(try builder.sampleBuffer(for: unit(annexB(sps360, pps, idr))))
        XCTAssertNotNil(try builder.sampleBuffer(for: unit(annexB(slice))))
        XCTAssertNil(try builder.sampleBuffer(for: unit(annexB(slice), followsLoss: true)))
        XCTAssertNil(try builder.sampleBuffer(for: unit(annexB(slice))))
        XCTAssertNotNil(try builder.sampleBuffer(for: unit(annexB(idr))))
        XCTAssertNotNil(try builder.sampleBuffer(for: unit(annexB(slice))))

        builder.requireKeyframe()
        XCTAssertNil(try builder.sampleBuffer(for: unit(annexB(slice))))
        XCTAssertNotNil(try builder.sampleBuffer(for: unit(annexB(idr))))
    }

    func testDecodeThroughKeepsGoing() throws {
        let builder = VideoSampleBuilder(lossRecovery: .decodeThrough)
        XCTAssertNotNil(try builder.sampleBuffer(for: unit(annexB(sps360, pps, idr))))
        XCTAssertNotNil(try builder.sampleBuffer(for: unit(annexB(slice), followsLoss: true)))
        XCTAssertNotNil(try builder.sampleBuffer(for: unit(annexB(slice))))
    }

    // MARK: HEVC

    func testHevcKeyframeMakesAnHvc1Sample() throws {
        let builder = VideoSampleBuilder()
        XCTAssertNil(try builder.sampleBuffer(for: unit(annexB(vps, hevcSps, hevcPps, trail), .hevc)), "no keyframe yet")

        let sample = try XCTUnwrap(try builder.sampleBuffer(for: unit(annexB(vps, hevcSps, hevcPps, hevcIdr), .hevc)))
        let format = try XCTUnwrap(sample.formatDescription)
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(format), kCMVideoCodecType_HEVC)
        XCTAssertEqual(format.dimensions.width, 64)
        XCTAssertEqual(format.dimensions.height, 64)
        XCTAssertEqual(Array(try XCTUnwrap(sample.dataBuffer).dataBytes()), [0, 0, 0, 4] + hevcIdr, "parameter sets left out")
        XCTAssertEqual(notSync(sample), false)

        XCTAssertEqual(notSync(try builder.sampleBuffer(for: unit(annexB(trail), .hevc))), true)
    }

    /// Joining at a CRA: it starts playback, the leading pictures that refer
    /// to what came before it are dropped, and the first picture that is not
    /// one of them goes through.
    func testJoiningAtACraDropsItsLeadingPictures() throws {
        let builder = VideoSampleBuilder()
        let start = try builder.sampleBuffer(for: unit(annexB(vps, hevcSps, hevcPps, cra), .hevc))
        XCTAssertEqual(notSync(start), false, "a CRA is a keyframe")
        XCTAssertNil(try builder.sampleBuffer(for: unit(annexB(rasl), .hevc)))
        XCTAssertNil(try builder.sampleBuffer(for: unit(annexB(rasl), .hevc)))
        XCTAssertNotNil(try builder.sampleBuffer(for: unit(annexB(trail), .hevc)))
        XCTAssertNotNil(try builder.sampleBuffer(for: unit(annexB(rasl), .hevc)), "once going, leading pictures decode")
    }

    /// A camera switched between codecs starts over from its parameter sets.
    func testCodecChangeStartsOver() throws {
        let builder = VideoSampleBuilder()
        XCTAssertNotNil(try builder.sampleBuffer(for: unit(annexB(sps360, pps, idr))))
        XCTAssertNil(try builder.sampleBuffer(for: unit(annexB(trail), .hevc)))
        XCTAssertNil(builder.formatDescription)
        XCTAssertNotNil(try builder.sampleBuffer(for: unit(annexB(vps, hevcSps, hevcPps, hevcIdr), .hevc)))
        XCTAssertEqual(builder.codec, .hevc)
    }
}
