import Foundation

/// Collects per-process network throughput (bytes/sec) using macOS `/usr/bin/nettop`.
public final class ProcessNetworkMonitor {
    private var previousTotals: [Int32: UInt64] = [:]
    private var previousSampleDate: Date?

    public init() {}

    /// Call instead of `sample()` while nobody looks at per-app traffic: forgets the old
    /// totals so the next real sample does not report a burst built up over minutes.
    public func idle() -> [Int32: Double] {
        previousTotals = [:]
        previousSampleDate = nil
        lastRun = nil
        lastRates = [:]
        return [:]
    }

    /// nettop costs ~90 ms per run: `sample()` runs it at most this often.
    static let minRunInterval: TimeInterval = 3
    /// A nettop that has not finished by then is killed, so it cannot stall the sampler queue.
    static let runTimeout: TimeInterval = 2

    private var lastRun: Date?
    private var lastRates: [Int32: Double] = [:]

    /// Between runs the previous result is returned unchanged.
    public func sample() -> [Int32: Double] {
        #if os(macOS)
        let now = Date()
        guard NetworkThrottle.isDue(now: now, last: lastRun, interval: Self.minRunInterval) else {
            return lastRates
        }
        lastRun = now
        guard let data = Self.runCapturingOutput(
            executable: "/usr/bin/nettop",
            arguments: ["-P", "-L", "1", "-n", "-J", "bytes_in,bytes_out"],
            timeout: Self.runTimeout
        ), let text = String(data: data, encoding: .utf8) else {
            lastRates = [:]
            return [:]
        }
        lastRates = parseAndComputeRates(csv: text, now: Date())
        return lastRates
        #else
        return [:]
        #endif
    }

    #if os(macOS)
    /// Runs a tool and returns its standard output, or nil when it cannot start or has not
    /// finished after `timeout` seconds (it is terminated then).
    static func runCapturingOutput(executable: String, arguments: [String], timeout: TimeInterval) -> Data? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return nil
        }

        let lock = NSLock()
        var timedOut = false
        let watchdog = DispatchWorkItem {
            lock.lock()
            defer { lock.unlock() }
            if proc.isRunning {
                timedOut = true
                proc.terminate()
            }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        watchdog.cancel()

        lock.lock()
        defer { lock.unlock() }
        return timedOut ? nil : data
    }
    #endif

    /// Parses `nettop -P -L 1 -n -J bytes_in,bytes_out` output into per-PID bytes/sec deltas.
    public func parseAndComputeRates(csv: String, now: Date) -> [Int32: Double] {
        var currentTotals: [Int32: UInt64] = [:]
        for line in csv.split(whereSeparator: \.isNewline) {
            let cols = line.split(separator: ",", omittingEmptySubsequences: false)
            guard cols.count >= 3 else { continue }
            let procCol = String(cols[0]).trimmingCharacters(in: .whitespaces)
            guard let dotIdx = procCol.lastIndex(of: "."),
                  let pid = Int32(procCol[procCol.index(after: dotIdx)...]) else {
                continue
            }
            let bytesIn = UInt64(cols[1].trimmingCharacters(in: .whitespaces)) ?? 0
            let bytesOut = UInt64(cols[2].trimmingCharacters(in: .whitespaces)) ?? 0
            currentTotals[pid, default: 0] += (bytesIn + bytesOut)
        }

        var rates: [Int32: Double] = [:]
        if let prevDate = previousSampleDate {
            let dt = max(0.001, now.timeIntervalSince(prevDate))
            for (pid, total) in currentTotals {
                if let prev = previousTotals[pid], total >= prev {
                    let rate = Double(total - prev) / dt
                    if rate > 0 {
                        rates[pid] = rate
                    }
                }
            }
        }
        previousTotals = currentTotals
        previousSampleDate = now
        return rates
    }
}
