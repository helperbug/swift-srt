import Foundation
import Synchronization

/// One consumer, with both count and byte limits. Evicting compressed media
/// marks the next retained unit on that PID as damaged, so codec recovery is
/// the same for local overload as for a transport discontinuity.
public final class AccessUnitStream: AsyncSequence, Sendable {
    public typealias Element = AccessUnit
    public typealias Failure = Never
    private struct State {
        var units: [AccessUnit] = []
        var bytes = 0
        var lostHeads: Set<UInt16> = []
        var lostTails: Set<UInt16> = []
        var finished = false
    }
    private let state = Mutex(State())
    private let capacity: Int
    private let byteCapacity: Int
    private let signals: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let onCancel: @Sendable () -> Void

    init(capacity: Int, byteCapacity: Int, onCancel: @escaping @Sendable () -> Void = {}) {
        self.capacity = Swift.max(1, capacity)
        self.byteCapacity = Swift.max(1, byteCapacity)
        self.onCancel = onCancel
        let (signals, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.signals = signals
        self.continuation = continuation
        continuation.onTermination = { termination in
            if case .cancelled = termination { onCancel() }
        }
    }

    /// Returns the number of units discarded, including an oversized input.
    @discardableResult
    func yield(_ unit: AccessUnit) -> Int {
        let dropped = state.withLock { state in
            guard !state.finished else { return 0 }
            guard unit.data.count <= byteCapacity else {
                state.lostTails.insert(unit.pid)
                return 1
            }
            var dropped = 0
            while state.units.count >= capacity || state.bytes > byteCapacity - unit.data.count {
                let old = state.units.removeFirst()
                state.bytes -= old.data.count
                state.lostHeads.insert(old.pid)
                dropped += 1
            }
            let next = state.lostTails.remove(unit.pid) != nil ? unit.markingLoss() : unit
            state.units.append(next)
            state.bytes += next.data.count
            return dropped
        }
        continuation.yield(())
        return dropped
    }

    func finish() {
        state.withLock { $0.finished = true }
        continuation.finish()
    }

    var bufferedBytes: Int { state.withLock { $0.bytes } }

    private func pop() -> AccessUnit? {
        state.withLock { state in
            guard !state.units.isEmpty else { return nil }
            let unit = state.units.removeFirst()
            state.bytes -= unit.data.count
            return state.lostHeads.remove(unit.pid) != nil ? unit.markingLoss() : unit
        }
    }

    public func makeAsyncIterator() -> Iterator { Iterator(source: self, signals: signals.makeAsyncIterator()) }
    public struct Iterator: AsyncIteratorProtocol {
        let source: AccessUnitStream
        var signals: AsyncStream<Void>.Iterator
        public mutating func next(isolation actor: isolated (any Actor)?) async -> AccessUnit? {
            while !Task.isCancelled {
                if let unit = source.pop() { return unit }
                guard await signals.next(isolation: actor) != nil else { return nil }
            }
            source.onCancel()
            return nil
        }
        public mutating func next() async -> AccessUnit? { await next(isolation: nil) }
    }
}

extension AccessUnit {
    func markingLoss() -> AccessUnit {
        AccessUnit(pid: pid, streamType: streamType, presentationTimeStamp: presentationTimeStamp,
                   decodeTimeStamp: decodeTimeStamp, data: data, followsLoss: true)
    }
}
