//
//  VideoSampleBuilder.swift
//  swift-srt
//
//  Turns H.264 and HEVC access units carried in Annex B form into
//  CMSampleBuffers that AVSampleBufferDisplayLayer can decode and present.
//

import CoreMedia
import Foundation

/// What the builder does with the pictures that follow lost packets.
public enum LossRecovery: Sendable, Equatable {
    /// Hold back every picture until the next keyframe, so a damaged one is
    /// never shown. The picture freezes for up to one keyframe interval. A
    /// source with no periodic keyframe -- intra refresh -- never resumes
    /// under this policy and needs `.decodeThrough`.
    case waitForKeyframe
    /// Keep decoding: the picture carries on at once, damaged until the
    /// next keyframe.
    case decodeThrough
}

/// Accumulates parameter sets and builds decodable samples from access units.
///
/// Transport streams carry video in Annex B form, with NAL units separated by
/// start codes. VideoToolbox wants each NAL unit prefixed by its length, with
/// the parameter sets hoisted into a format description.
public final class VideoSampleBuilder {

    /// 90 kHz, the timescale MPEG-TS presentation timestamps are expressed in.
    public static let timescale: CMTimeScale = 90_000

    public var lossRecovery: LossRecovery

    /// The codec of the units seen last. A change starts everything over.
    private(set) public var codec: ElementaryStreamType?
    private(set) public var formatDescription: CMVideoFormatDescription?

    /// Set by a keyframe, cleared by `requireKeyframe` and, under
    /// `.waitForKeyframe`, by a loss. Predicted pictures with no keyframe
    /// before them decode to nothing but errors or garbage.
    private(set) public var hasKeyframe = false

    /// Parameter sets by NAL unit type.
    private var parameterSets: [UInt8: Data] = [:]

    /// Playback began at an HEVC keyframe that is not an IDR. The leading
    /// pictures that follow it refer to pictures from before it, which the
    /// decoder never had, until the first picture that is not one of them.
    private var skippingLeadingPictures = false

    public init(lossRecovery: LossRecovery = .waitForKeyframe) {
        self.lossRecovery = lossRecovery
    }

    /// Holds back pictures until the next keyframe: after a decoder flush,
    /// which leaves it with no reference to build on.
    public func requireKeyframe() {
        hasKeyframe = false
    }

    /// Splits an Annex B buffer into its NAL units, without copying start codes.
    public static func nalUnits(in data: Data) -> [Data] {

        var units: [Data] = []
        let bytes = [UInt8](data)
        let count = bytes.count

        /// Offsets where a start code begins, and how long that start code is.
        var starts: [(offset: Int, length: Int)] = []
        var index = 0

        while index + 3 <= count {
            if bytes[index] == 0x00, bytes[index + 1] == 0x00 {
                if bytes[index + 2] == 0x01 {
                    starts.append((index, 3))
                    index += 3
                    continue
                }
                if index + 4 <= count, bytes[index + 2] == 0x00, bytes[index + 3] == 0x01 {
                    starts.append((index, 4))
                    index += 4
                    continue
                }
            }
            index += 1
        }

        for (position, start) in starts.enumerated() {
            let payloadStart = start.offset + start.length
            let payloadEnd = position + 1 < starts.count ? starts[position + 1].offset : count

            guard payloadStart < payloadEnd else { continue }

            units.append(Data(bytes[payloadStart..<payloadEnd]))
        }

        return units
    }

    /// What one NAL unit is, as far as building a sample goes.
    private struct Nal {
        var parameterSet = false
        var picture = false
        var keyframe = false
        var idr = false
        var leading = false
    }

    /// H.264: the type is the low five bits. Parameter sets are hoisted, the
    /// delimiter and SEI are left out, and everything else goes in the sample.
    private static func h264(_ unit: Data) -> (type: UInt8, Nal)? {
        guard let first = unit.first else { return nil }
        let type = first & 0x1F
        switch type {
        case 7, 8: return (type, Nal(parameterSet: true))
        case 6, 9: return (type, Nal())
        case 5: return (type, Nal(picture: true, keyframe: true, idr: true))
        default: return (type, Nal(picture: true))
        }
    }

    /// HEVC: the type is six bits after the first. VPS, SPS and PPS are
    /// hoisted; only picture data, types 0 to 31, goes in the sample. Types
    /// 16 to 23 are keyframes, 19 and 20 of them IDRs; 8 and 9 are the
    /// leading pictures that can refer to pictures before a keyframe.
    private static func hevc(_ unit: Data) -> (type: UInt8, Nal)? {
        guard unit.count >= 2, let first = unit.first else { return nil }
        let type = (first >> 1) & 0x3F
        switch type {
        case 32, 33, 34: return (type, Nal(parameterSet: true))
        case 0...31:
            return (type, Nal(picture: true, keyframe: (16...23).contains(type), idr: type == 19 || type == 20,
                              leading: type == 8 || type == 9))
        default: return (type, Nal())
        }
    }

    /// What an access unit carries, read without touching any state: whether
    /// a picture, whether one a decoder can start from, whether parameter sets.
    public struct Description: Sendable, Equatable {
        public var picture = false
        public var keyframe = false
        public var parameterSets = false
    }

    public static func describe(_ accessUnit: AccessUnit) -> Description {
        var description = Description()
        guard accessUnit.streamType.isVideo else { return description }
        let classify = accessUnit.streamType == .hevc ? Self.hevc : Self.h264
        for unit in nalUnits(in: accessUnit.data) {
            guard let (_, nal) = classify(unit) else { continue }
            description.picture = description.picture || nal.picture
            description.keyframe = description.keyframe || nal.keyframe
            description.parameterSets = description.parameterSets || nal.parameterSet
        }
        return description
    }

    /// Feeds one access unit and returns a sample buffer when it can build one.
    ///
    /// Parameter sets are absorbed rather than emitted, and units before the
    /// first keyframe return nil, as do units that are not video.
    ///
    /// A sample built with `displaying` false is decoded and never shown:
    /// what a seek feeds the decoder on its way from a keyframe to the
    /// picture it wants. One built with `immediately` is shown as soon as
    /// it is decoded, whatever the clock says: the picture a seek wants,
    /// while the clock stands still.
    public func sampleBuffer(for accessUnit: AccessUnit, displaying: Bool = true, immediately: Bool = false) throws -> CMSampleBuffer? {

        guard accessUnit.streamType.isVideo else { return nil }

        if accessUnit.streamType != codec {
            codec = accessUnit.streamType
            parameterSets = [:]
            formatDescription = nil
            hasKeyframe = false
            skippingLeadingPictures = false
        }

        let classify = accessUnit.streamType == .hevc ? Self.hevc : Self.h264

        var pictureUnits: [Data] = []
        var keyframe = false
        var idr = false
        var leading = false
        var parameterSetsChanged = false

        for unit in Self.nalUnits(in: accessUnit.data) {

            guard let (type, nal) = classify(unit) else { continue }

            if nal.parameterSet, parameterSets[type] != unit {
                parameterSets[type] = unit
                parameterSetsChanged = true
            }
            if nal.picture { pictureUnits.append(unit) }
            keyframe = keyframe || nal.keyframe
            idr = idr || nal.idr
            leading = leading || nal.leading
        }

        if parameterSetsChanged {
            try rebuildFormatDescription()
        }

        guard let formatDescription, !pictureUnits.isEmpty else { return nil }

        if accessUnit.followsLoss, lossRecovery == .waitForKeyframe {
            hasKeyframe = false
        }

        if keyframe {
            /// Starting again at a keyframe that is not an IDR: its leading
            /// pictures refer to what came before it.
            if !hasKeyframe { skippingLeadingPictures = !idr }
            hasKeyframe = true
        } else if skippingLeadingPictures {
            guard !leading else { return nil }
            skippingLeadingPictures = false
        }

        guard hasKeyframe else { return nil }

        return try makeSampleBuffer(
            pictureUnits: pictureUnits,
            formatDescription: formatDescription,
            presentationTimeStamp: accessUnit.presentationTimeStamp,
            decodeTimeStamp: accessUnit.decodeTimeStamp,
            isKeyframe: keyframe,
            displaying: displaying,
            immediately: immediately
        )
    }

    // MARK: Format description

    /// Rebuilt once every parameter set the codec needs is in; until then
    /// the one that came first waits for the others.
    private func rebuildFormatDescription() throws {
        if codec == .hevc {
            guard let vps = parameterSets[32], let sps = parameterSets[33], let pps = parameterSets[34] else { return }
            formatDescription = try CMVideoFormatDescription(hevcParameterSets: [vps, sps, pps], nalUnitHeaderLength: 4)
        } else {
            guard let sps = parameterSets[7], let pps = parameterSets[8] else { return }
            formatDescription = try CMVideoFormatDescription(h264ParameterSets: [sps, pps], nalUnitHeaderLength: 4)
        }
    }

    // MARK: Sample buffer

    private func makeSampleBuffer(pictureUnits: [Data],
                                  formatDescription: CMVideoFormatDescription,
                                  presentationTimeStamp: Int64?,
                                  decodeTimeStamp: Int64?,
                                  isKeyframe: Bool,
                                  displaying: Bool,
                                  immediately: Bool) throws -> CMSampleBuffer {

        /// Every NAL unit prefixed with its big-endian 32 bit length.
        var sample = Data(capacity: pictureUnits.reduce(0) { $0 + 4 + $1.count })
        for unit in pictureUnits {
            withUnsafeBytes(of: UInt32(unit.count).bigEndian) { sample.append(contentsOf: $0) }
            sample.append(unit)
        }

        /// CoreMedia allocates the block and frees it; the bytes are copied in.
        let block = try CMBlockBuffer(length: sample.count, flags: .assureMemoryNow)
        try sample.withUnsafeBytes { try block.replaceDataBytes(with: $0) }

        func time(_ ticks: Int64?) -> CMTime {
            ticks.map { CMTime(value: $0, timescale: Self.timescale) } ?? .invalid
        }
        let timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: time(presentationTimeStamp),
                                        decodeTimeStamp: time(decodeTimeStamp))

        let buffer = try CMSampleBuffer(dataBuffer: block, formatDescription: formatDescription, numSamples: 1,
                                        sampleTimings: [timing], sampleSizes: [sample.count])

        /// A picture the decoder cannot start from.
        buffer.sampleAttachments[0][.notSync] = !isKeyframe
        /// A picture decoded only for the ones that refer to it.
        if !displaying { buffer.sampleAttachments[0][.doNotDisplay] = true }
        /// A picture shown the moment it is decoded.
        if displaying, immediately { buffer.sampleAttachments[0][.displayImmediately] = true }

        return buffer
    }
}
