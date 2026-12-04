//
//  RewindBuffer.swift
//  swift-srt
//
//  The last so many seconds of a video stream, kept compressed, so a player
//  can pause, step and scrub behind the live edge. Entries are kept in
//  arrival order, which is decode order, and let go a whole keyframe group
//  at a time, so the oldest entry is always one a decoder can start from.
//

import Foundation

public struct RewindBuffer: Sendable {

    /// One access unit as kept: what it is, when it is shown, and its place
    /// in the order it arrived. Ordinals count up for the life of the buffer
    /// and are never reused, so a cursor stays valid as entries fall off.
    public struct Entry: Sendable {
        public let ordinal: Int
        public let unit: AccessUnit
        /// A picture a decoder can start from.
        public let isKeyframe: Bool
        /// Carries a picture. Units of nothing but parameter sets do not.
        public let isPicture: Bool
        /// Presentation time in 90 kHz ticks, on the demuxer's extended
        /// timeline; a unit without one takes the time of the unit before it.
        public let time: Int64

        public var bytes: Int { unit.data.count }
    }

    /// How far back the buffer reaches at least, measured from the newest
    /// picture; up to one keyframe group further.
    public let window: Duration
    /// The most it holds, in bytes of compressed video.
    public let capacity: Int

    public private(set) var entries: [Entry] = []
    public private(set) var bytes = 0
    /// Entries let go to make room, over the life of the buffer.
    public private(set) var evicted = 0
    /// Units not kept because nothing before the first keyframe can be decoded.
    public private(set) var skipped = 0
    /// Goes up each time the timeline restarts and the buffer starts over.
    public private(set) var generation = 0

    private var nextOrdinal = 0
    /// The latest presentation time seen: the live edge.
    private var latestTime: Int64?
    private let windowTicks: Int64

    /// A backwards jump larger than this is a new timeline, not reordering.
    private static let restartThreshold: Int64 = 90_000

    public init(window: Duration = .seconds(60), capacity: Int = 192 << 20) {
        self.window = max(.zero, window)
        self.capacity = max(0, capacity)
        windowTicks = Int64(min(max(0, window.seconds * 90_000), Double(Int64.max / 2)).rounded())
    }

    public var isEmpty: Bool { entries.isEmpty }
    public var count: Int { entries.count }
    /// The oldest entry: always a keyframe.
    public var first: Entry? { entries.first }
    public var last: Entry? { entries.last }

    /// The time of the oldest picture that can be shown: the first entry is
    /// always a keyframe.
    public var startTime: Int64? { entries.first?.time }
    /// The time of the newest picture: the live edge.
    public var endTime: Int64? { latestTime }

    /// From the oldest keyframe to the live edge.
    public var duration: Duration {
        guard let start = startTime, let end = endTime, end > start else { return .zero }
        return .microseconds((end - start) * 100 / 9)
    }

    /// Keeps `unit` if it is video, and says how it was kept. Units before
    /// the first keyframe are not kept. A unit whose time is well before the
    /// live edge starts a new timeline: the buffer is emptied first.
    @discardableResult
    public mutating func append(_ unit: AccessUnit) -> Entry? {
        guard unit.streamType.isVideo else { return nil }
        let description = VideoSampleBuilder.describe(unit)

        guard let time = unit.presentationTimeStamp ?? entries.last?.time else {
            skipped += 1
            return nil
        }

        if let latestTime, latestTime - time > Self.restartThreshold {
            removeAll()
            generation += 1
        }

        if entries.isEmpty, !description.keyframe {
            skipped += 1
            return nil
        }

        let entry = Entry(ordinal: nextOrdinal, unit: unit, isKeyframe: description.keyframe,
                          isPicture: description.picture, time: time)
        nextOrdinal += 1
        entries.append(entry)
        bytes += entry.bytes
        if description.picture { latestTime = max(latestTime ?? time, time) }

        trim()
        // If even the newest group cannot fit, discard it as a whole and
        // wait for a fresh keyframe. capacity is a hard byte ceiling.
        if bytes > capacity {
            evicted += entries.count
            removeAll()
            return nil
        }
        return entry
    }

    /// Lets the oldest keyframe group go while what is left still reaches
    /// the whole window back, so the buffer holds at least the window and
    /// at most one group more; and whatever the window, while it holds more
    /// than its capacity. append discards an oversized final group when no
    /// complete older group remains to evict.
    private mutating func trim() {
        guard let latestTime else { return }
        while let cut = entries.dropFirst().firstIndex(where: \.isKeyframe),
              latestTime - entries[cut].time >= windowTicks || bytes > capacity {
            for entry in entries[..<cut] { bytes -= entry.bytes }
            evicted += cut
            entries.removeFirst(cut)
        }
    }

    /// Drops everything; the next unit kept must be a keyframe.
    public mutating func removeAll() {
        entries.removeAll(keepingCapacity: true)
        bytes = 0
        latestTime = nil
    }

    // MARK: Lookup

    private func index(of ordinal: Int) -> Int? {
        guard let first = entries.first?.ordinal else { return nil }
        let index = ordinal - first
        return entries.indices.contains(index) ? index : nil
    }

    public func entry(ordinal: Int) -> Entry? {
        index(of: ordinal).map { entries[$0] }
    }

    /// The entries from `from` through `through`, by ordinal, in decode order.
    public func entries(from: Int, through: Int) -> ArraySlice<Entry> {
        guard let start = index(of: from), let end = index(of: through), start <= end else { return [] }
        return entries[start...end]
    }

    /// The last keyframe at or before `ordinal`: where decoding has to start
    /// to show that entry.
    public func keyframe(atOrBefore ordinal: Int) -> Entry? {
        guard let index = index(of: ordinal) else { return nil }
        return entries[...index].last(where: \.isKeyframe)
    }

    /// The picture shown at `time`: the latest one at or before it. Nil for
    /// a time before the oldest picture.
    public func picture(atOrBefore time: Int64) -> Entry? {
        var best: Entry?
        for entry in entries where entry.isPicture && entry.time <= time {
            if best.map({ entry.time > $0.time }) ?? true { best = entry }
        }
        return best
    }

    /// The next picture after `time` in presentation order.
    public func picture(after time: Int64) -> Entry? {
        var best: Entry?
        for entry in entries where entry.isPicture && entry.time > time {
            if best.map({ entry.time < $0.time }) ?? true { best = entry }
        }
        return best
    }

    /// The picture before `time` in presentation order.
    public func picture(before time: Int64) -> Entry? {
        var best: Entry?
        for entry in entries where entry.isPicture && entry.time < time {
            if best.map({ entry.time > $0.time }) ?? true { best = entry }
        }
        return best
    }

    /// How many pictures are kept.
    public var pictureCount: Int { entries.lazy.filter(\.isPicture).count }
}
