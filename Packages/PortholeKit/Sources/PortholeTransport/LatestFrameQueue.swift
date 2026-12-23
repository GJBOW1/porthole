import Foundation
import PortholeProtocol
import Synchronization

/// Low-latency outbound media transmitter that:
/// 1. Never drops `VideoFormatInfo` parameter-set updates.
/// 2. Bounds queued video latency to at most 1 unsent frame.
/// 3. Whenever an unsent encoded frame must be dropped due to network backpressure, discards dependent P-frames
///    and immediately requests a fresh IDR keyframe via `onDroppedKeyframe` so the decoder never receives
///    broken-reference P-frames or multi-frame lag bursts.
public final class LatestFrameQueue: Sendable {
    private struct State {
        var pending: [PortholeMessage] = []
        var awaitingFreshKeyframe: Bool = false
        var isDraining: Bool = false
        var isShutdown: Bool = false
        var idleWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let stateMutex = Mutex(State())
    private let onDroppedKeyframe: @Sendable () -> Void
    private let sendHandler: @Sendable (PortholeMessage) async throws -> Void

    public init(
        onDroppedKeyframe: @Sendable @escaping () -> Void,
        sendHandler: @Sendable @escaping (PortholeMessage) async throws -> Void
    ) {
        self.onDroppedKeyframe = onDroppedKeyframe
        self.sendHandler = sendHandler
    }

    public func enqueueFormat(_ format: VideoFormatInfo) {
        let shouldStartDrain = stateMutex.withLock { state -> Bool in
            guard !state.isShutdown else { return false }
            // Drop any unsent frames belonging to the old format before appending the new format.
            state.pending.removeAll { msg in
                if case .videoFrame = msg { return true }
                return false
            }
            state.pending.append(.videoFormat(format))
            guard !state.isDraining else { return false }
            state.isDraining = true
            return true
        }

        if shouldStartDrain {
            Task { [weak self] in
                await self?.drainLoop()
            }
        }
    }

    public func enqueueFrame(_ frame: VideoFramePacket) {
        let outcome = stateMutex.withLock { state -> (startDrain: Bool, triggerKeyframeRequest: Bool) in
            guard !state.isShutdown else { return (false, false) }

            var requestIDR = false

            if frame.isKeyframe {
                // A fresh keyframe supersedes any unsent older video frame cleanly without breaking references.
                state.awaitingFreshKeyframe = false
                if let lastIdx = state.pending.lastIndex(where: {
                    if case .videoFrame = $0 { return true }
                    return false
                }) {
                    state.pending.remove(at: lastIdx)
                }
                state.pending.append(.videoFrame(frame))
            } else {
                // P-frame: if we already dropped a reference frame, skip P-frames until the requested IDR arrives.
                if state.awaitingFreshKeyframe {
                    return (false, false)
                }
                if let lastIdx = state.pending.lastIndex(where: {
                    if case .videoFrame = $0 { return true }
                    return false
                }) {
                    // Network backed up while a previous frame was still waiting to transmit:
                    // drop both the stale unsent frame and this dependent P-frame, and request an immediate IDR.
                    state.pending.remove(at: lastIdx)
                    state.awaitingFreshKeyframe = true
                    requestIDR = true
                } else {
                    state.pending.append(.videoFrame(frame))
                }
            }

            let startDrain: Bool
            if !state.isDraining && !state.pending.isEmpty {
                state.isDraining = true
                startDrain = true
            } else {
                startDrain = false
            }
            return (startDrain, requestIDR)
        }

        if outcome.triggerKeyframeRequest {
            onDroppedKeyframe()
        }
        if outcome.startDrain {
            Task { [weak self] in
                await self?.drainLoop()
            }
        }
    }

    public func flushAndWait() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let alreadyIdle = stateMutex.withLock { state -> Bool in
                if !state.isDraining && state.pending.isEmpty {
                    return true
                }
                state.idleWaiters.append(cont)
                return false
            }
            if alreadyIdle {
                cont.resume()
            }
        }
    }

    public func shutdown() async {
        stateMutex.withLock { state in
            state.isShutdown = true
            state.pending.removeAll()
        }
        await flushAndWait()
    }

    private func drainLoop() async {
        while true {
            let step: (next: PortholeMessage?, waitersToResume: [CheckedContinuation<Void, Never>]) = stateMutex.withLock { state in
                if state.isShutdown || state.pending.isEmpty {
                    state.pending.removeAll(keepingCapacity: true)
                    state.isDraining = false
                    let waiters = state.idleWaiters
                    state.idleWaiters.removeAll()
                    return (nil, waiters)
                }
                let next = state.pending.removeFirst()
                return (next, [])
            }

            if !step.waitersToResume.isEmpty {
                for waiter in step.waitersToResume {
                    waiter.resume()
                }
            }

            guard let message = step.next else {
                return
            }

            try? await sendHandler(message)
        }
    }
}
