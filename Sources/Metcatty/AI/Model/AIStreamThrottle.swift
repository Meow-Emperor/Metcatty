// Metcatty — GPL-3.0-or-later.
// Stream throttle (docs/ai/netcatty-catty-spec.md §9.4; spec-appendix-ui.md
// §6.3): deltas go into a non-observed buffer and are written to the message
// every 60 ms; the first delta is written at once; `flush()` writes the rest
// immediately (end, error, stop, tool call, text/thinking switch).
import Foundation

@MainActor
final class AIStreamThrottle {
    private var pending = ""
    private var timer: Task<Void, Never>?
    private var hasFlushedOnce = false
    private let interval: Duration
    private let sink: (String) -> Void
    /// Number of writes to the observed message (acceptance check: ≈ duration / 60 ms).
    private(set) var writes = 0

    init(interval: Duration = .milliseconds(60), sink: @escaping (String) -> Void) {
        self.interval = interval
        self.sink = sink
    }

    func append(_ delta: String) {
        guard !delta.isEmpty else { return }
        pending += delta
        if !hasFlushedOnce { flush(); return }
        guard timer == nil else { return }
        timer = Task { [weak self, interval] in
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    func flush() {
        timer?.cancel()
        timer = nil
        guard !pending.isEmpty else { return }
        let chunk = pending
        pending = ""
        hasFlushedOnce = true
        writes += 1
        sink(chunk)
    }

    /// Drops buffered text (the target message is gone).
    func cancel() {
        timer?.cancel()
        timer = nil
        pending = ""
    }
}
