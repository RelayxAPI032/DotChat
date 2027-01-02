import Foundation
import Observation

/// Presentation only. The transcript, cache and WebSocket cursor always hold the
/// complete server value, even when the last few characters are still drawing.
@MainActor @Observable final class ReplyFlow {
    static let animationLimit = 1536
    private(set) var activeID: String?
    private(set) var visible = ""
    @ObservationIgnored private var target = ""
    @ObservationIgnored private var cursor: String.Index = "".startIndex
    @ObservationIgnored private var remaining = 0
    @ObservationIgnored private var drain: Task<Void, Never>?
    @ObservationIgnored private var lastArrival = ContinuousClock.now
    @ObservationIgnored private var speed = 38.0
    @ObservationIgnored private var carry = 0.0
    @ObservationIgnored private var lastTick = ContinuousClock.now

    func offer(id: String, full: String, previous: String) {
        // Long responses are already coalesced by the transport. Recounting
        // every grapheme and replaying them on each frame can starve input.
        let additional = full.utf8.count - previous.utf8.count
        guard full.utf8.count <= Self.animationLimit, additional <= 768 else {
            if activeID != nil { finish() }
            return
        }
        guard full != previous else { return }
        if activeID != id {
            finish()
            activeID = id
            visible = previous
            speed = 38
            lastArrival = .now
        }
        guard full.hasPrefix(visible), !full.isEmpty else {
            // A corrected snapshot or a Unicode combining sequence may replace
            // the end of a previously displayed grapheme.
            finish()
            return
        }
        let now = ContinuousClock.now
        let delay = seconds(lastArrival.duration(to: now))
        if delay > 0.012, delay < 0.65, additional > 0, full.hasPrefix(previous) {
            let suffix = full.utf8.dropFirst(previous.utf8.count)
            let count = String(decoding:suffix, as:UTF8.self).count
            speed = max(30, min(150, 0.68 * speed + 0.32 * Double(count) / delay))
        }
        lastArrival = now
        target = full
        cursor = target.index(target.startIndex, offsetBy: visible.count)
        remaining = target[cursor...].count
        guard remaining > 0 else { finish(); return }
        guard drain == nil else { return }
        lastTick = now
        drain = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for:.milliseconds(32)) } catch { return }
                guard let self, self.activeID == id else { return }
                self.tick()
                if self.activeID == nil { return }
            }
        }
    }

    private func seconds(_ time: Duration) -> Double {
        let parts = time.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private func tick() {
        let now = ContinuousClock.now
        let interval = min(0.055, seconds(lastTick.duration(to: now)))
        lastTick = now
        // A short answer advances by individual graphemes. If a relay delivers
        // a large burst, follow its pace without building up a long replay.
        let rate = max(speed, Double(remaining) * 3.4)
        carry += interval * rate
        let amount = min(remaining, Int(carry))
        guard amount > 0 else { return }
        carry -= Double(amount)
        let next = target.index(cursor, offsetBy:amount)
        visible.append(contentsOf:target[cursor..<next])
        cursor = next
        remaining -= amount
        if remaining == 0 { finish() }
    }

    func finish() {
        drain?.cancel()
        drain = nil
        activeID = nil
        visible = ""
        target = ""
        cursor = target.startIndex
        remaining = 0
        carry = 0
    }
}
