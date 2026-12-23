import Foundation
import PortholeProtocol
import Synchronization

/// Coalesces high-frequency `pointerMove` and `scroll` deltas while an outbound TCP send is in flight,
/// eliminating unstructured `Task` backlogs and post-swipe cursor drift while strictly preserving
/// causal ordering around clicks, key presses, and commands.
public final class CoalescingInputSender: Sendable {
    private struct State {
        var queue: [PortholeMessage] = []
        var isDraining: Bool = false
        var isShutdown: Bool = false
        var idleWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let stateMutex = Mutex(State())
    private let sendHandler: @Sendable (PortholeMessage) async throws -> Void

    public init(sendHandler: @Sendable @escaping (PortholeMessage) async throws -> Void) {
        self.sendHandler = sendHandler
    }

    public func enqueue(_ message: PortholeMessage) {
        let shouldStartDrain = stateMutex.withLock { state -> Bool in
            guard !state.isShutdown else { return false }

            switch (state.queue.last, message) {
            case (.some(.pointerMove(let prevDX, let prevDY)), .pointerMove(let dx, let dy)):
                state.queue[state.queue.count - 1] = .pointerMove(dx: prevDX + dx, dy: prevDY + dy)
            case (.some(.pointerAbsolute), .pointerAbsolute):
                state.queue[state.queue.count - 1] = message
            case (.some(.scroll(let prevDX, let prevDY)), .scroll(let dx, let dy)):
                state.queue[state.queue.count - 1] = .scroll(dx: prevDX + dx, dy: prevDY + dy)
            default:
                state.queue.append(message)
            }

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

    public func flushAndWait() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let alreadyIdle = stateMutex.withLock { state -> Bool in
                if !state.isDraining && state.queue.isEmpty {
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
            state.queue.removeAll()
        }
        await flushAndWait()
    }

    private func drainLoop() async {
        while true {
            let step: (next: PortholeMessage?, waitersToResume: [CheckedContinuation<Void, Never>]) = stateMutex.withLock { state in
                if state.isShutdown || state.queue.isEmpty {
                    state.queue.removeAll(keepingCapacity: true)
                    state.isDraining = false
                    let waiters = state.idleWaiters
                    state.idleWaiters.removeAll()
                    return (nil, waiters)
                }
                let next = state.queue.removeFirst()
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
