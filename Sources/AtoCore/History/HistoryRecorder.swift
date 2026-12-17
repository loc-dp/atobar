import Combine
import Foundation
import SettingsKit

/// Feeds normal-mode ticks into one-minute buckets and hands each finished minute to the store.
/// The store does all disk work; the recorder only queues writes behind each other so they land in order.
@MainActor
public final class HistoryRecorder: ObservableObject {
    /// Seconds between the extra samples that cover modules nobody is looking at.
    public static let extraSampleInterval: TimeInterval = 10

    /// Mirrors `settings.history.keepHistory`. While false, ticks are ignored; turning it off
    /// writes the open minute, and turning it on again starts empty (nothing is back-filled).
    public var isEnabled: Bool = true {
        didSet {
            if oldValue && !isEnabled { flushPartial() }
        }
    }

    /// Seconds a loaded series stays fresh before the next read starts a reload.
    public static let cacheLifetime: TimeInterval = 30

    /// One persistent range's slots for every metric, as of `loadedAt`.
    private struct CachedRange {
        let slots: [HistoryMetric: [Double?]]
        /// The apps behind each of the range's `maxChartMarks` marks.
        let apps: [AppUsageKind: [[AppUsage]]]
        let loadedAt: Date
        /// The newest bucket the slots were aligned to.
        let end: Date
    }

    private let store: HistoryStoring?
    private let now: () -> Date
    private var accumulator = HistoryAccumulator()
    /// The last queued write; each new one waits for it. Detached, so quitting never needs the main actor.
    private var writeChain: Task<Void, Never>?
    private var cache: [HistoryRange: CachedRange] = [:]
    private var loads: [HistoryRange: Task<Void, Never>] = [:]
    private struct MarksKey: Hashable {
        let range: HistoryRange
        let metric: HistoryMetric
        let maxMarks: Int
    }
    /// Downsampled marks per (range, metric, budget); dropped when that range's slots are replaced.
    private var marksCache: [MarksKey: [Double?]] = [:]
    /// How many times marks were computed rather than served from `marksCache`; a test seam.
    private(set) var marksComputeCount = 0
    /// Bumped by `deleteAll` so a load that started earlier cannot put old rows back.
    private var cacheGeneration = 0

    public init(store: HistoryStoring?, now: @escaping () -> Date = { AppClock.now }) {
        self.store = store
        self.now = now
    }

    /// Normal-mode ticks only. Writes a finished minute through the store (async, off main).
    /// `usage` is what each app used, on the ticks that measured it.
    public func record(
        _ s: TelemetrySnapshot, sampled: Set<ModuleID>, pingRecordable: Bool, usage: AppUsageLists? = nil
    ) {
        guard isEnabled, store != nil else { return }
        let values = HistoryMetric.values(from: s, sampled: sampled, pingRecordable: pingRecordable)
        if let finished = accumulator.add(values, usage: usage, at: now()) {
            enqueueWrite(finished)
        }
    }

    /// Writes the open partial minute (mode leaves normal, history turned off).
    public func flushPartial() {
        if let partial = accumulator.drain() {
            enqueueWrite(partial)
        }
    }

    /// Blocks up to 2 s: writes the partial minute and closes the store. App quit only.
    public func flushForQuit() {
        guard let store else { return }
        let partial = accumulator.drain()
        let pending = writeChain
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await pending?.value
            if let partial { await store.write([partial]) }
            await store.close()
            done.signal()
        }
        _ = done.wait(timeout: .now() + 2)
    }

    /// Cached slots (empty array before the first load). Starts a background load when the entry is
    /// missing or older than `cacheLifetime`; publishes `objectWillChange` when it lands. Never blocks.
    /// Live ranges are not stored here and give an empty array.
    public func series(_ metric: HistoryMetric, range: HistoryRange) -> [Double?] {
        guard let tier = range.tier, let store else { return [] }
        let entry = cache[range]
        let stale = entry.map { now().timeIntervalSince($0.loadedAt) >= Self.cacheLifetime } ?? true
        if stale, loads[range] == nil {
            startLoad(range, tier: tier, store: store)
        }
        return entry?.slots[metric] ?? []
    }

    /// `series` thinned to at most `maxMarks` marks for drawing. The result is cached until that
    /// range's next load lands, so a chart redrawn every second does not re-thin up to 2016 slots.
    public func marks(_ metric: HistoryMetric, range: HistoryRange, maxMarks: Int) -> [Double?] {
        let slots = series(metric, range: range)
        guard !slots.isEmpty else { return [] }
        let key = MarksKey(range: range, metric: metric, maxMarks: maxMarks)
        if let cached = marksCache[key] { return cached }
        marksCache[key] = HistorySlots.downsample(slots, maxMarks: maxMarks)
        marksComputeCount += 1
        return marksCache[key] ?? []
    }

    /// The apps behind each mark of `marks(_:range:maxMarks:)` at `HistorySlots.maxChartMarks`,
    /// highest first. Empty before the first load and for live ranges. It starts no load: the
    /// chart's own `marks` call does.
    public func topApps(_ kind: AppUsageKind, range: HistoryRange) -> [[AppUsage]] {
        cache[range]?.apps[kind] ?? []
    }

    /// The newest bucket of a persistent range's cached slots; nil before the first load lands.
    /// Hover times are counted back from it, not from the present.
    public func windowEnd(range: HistoryRange) -> Date? {
        cache[range]?.end
    }

    /// When a persistent range was last read; nil before the first load lands.
    public func loadedAt(range: HistoryRange) -> Date? {
        cache[range]?.loadedAt
    }

    /// Rows for export: 1h is the last 60 tier-1 rows; day/week/month their tier's window.
    /// The live 1m and 5m windows have no stored counterpart and give nothing.
    public func exportRows(range: HistoryRange) async -> [HistoryRow] {
        guard let store else { return [] }
        let tier: HistoryTier
        let count: Int
        switch range {
        case .minute, .fiveMinutes: return []
        case .hour: (tier, count) = (.minute, 60)
        case .day, .week, .month:
            guard let t = range.tier else { return [] }
            (tier, count) = (t, range.slotCount)
        }
        let (from, through) = Self.window(tier: tier, count: count, now: now())
        return await store.rows(tier: tier, from: from, through: through)
    }

    /// Resolves once every started series load has landed.
    func waitForPendingLoads() async {
        while let load = loads.values.first {
            await load.value
        }
    }

    private static func window(tier: HistoryTier, count: Int, now: Date) -> (from: Int, through: Int) {
        let through = tier.align(Int(now.timeIntervalSince1970.rounded(.down)))
        return (through - (count - 1) * tier.bucketSeconds, through)
    }

    private func startLoad(_ range: HistoryRange, tier: HistoryTier, store: HistoryStoring) {
        let startedAt = now()
        let generation = cacheGeneration
        let count = range.slotCount
        let end = HistorySlots.windowEnd(
            now: startedAt, tier: tier,
            group: HistorySlots.groupSize(count: count, maxMarks: HistorySlots.maxChartMarks))
        let (from, through) = Self.window(tier: tier, count: count, now: end)
        // The store is an actor, so the read and the slot alignment both run off the main actor.
        loads[range] = Task {
            let (slots, apps) = await Task.detached { () -> ([HistoryMetric: [Double?]], [AppUsageKind: [[AppUsage]]]) in
                let rows = await store.rows(tier: tier, from: from, through: through)
                var out: [HistoryMetric: [Double?]] = [:]
                for metric in HistoryMetric.allCases {
                    out[metric] = HistorySlots.align(rows: rows, metric: metric, tier: tier, slotCount: count, now: end)
                }
                let usage = await store.appUsage(tier: tier, from: from, through: through)
                let apps = HistorySlots.appMarks(
                    usage, tier: tier, slotCount: count, maxMarks: HistorySlots.maxChartMarks, now: end)
                return (out, apps)
            }.value
            self.finishLoad(range, slots: slots, apps: apps, loadedAt: startedAt, end: end, generation: generation)
        }
    }

    private func finishLoad(
        _ range: HistoryRange, slots: [HistoryMetric: [Double?]], apps: [AppUsageKind: [[AppUsage]]],
        loadedAt: Date, end: Date, generation: Int
    ) {
        loads[range] = nil
        guard generation == cacheGeneration else { return }
        objectWillChange.send()
        cache[range] = CachedRange(slots: slots, apps: apps, loadedAt: loadedAt, end: end)
        marksCache = marksCache.filter { $0.key.range != range }
    }

    /// Drops the open minute and everything stored.
    public func deleteAll() async {
        // Before the cache goes, so open charts redraw empty right away.
        objectWillChange.send()
        accumulator = HistoryAccumulator()
        dropCache()
        let pending = writeChain
        await pending?.value
        await store?.deleteAll()
        // A redraw during the wait may have started a load that read rows before the store was wiped;
        // that load carries the generation bumped above, so drop whatever it landed.
        dropCache()
        objectWillChange.send()
    }

    private func dropCache() {
        cacheGeneration += 1
        cache = [:]
        marksCache = [:]
    }

    /// Resolves once every queued write has finished.
    func waitForPendingWrites() async {
        await writeChain?.value
    }

    private func enqueueWrite(_ bucket: MetricBucket) {
        guard let store else { return }
        let previous = writeChain
        writeChain = Task.detached {
            await previous?.value
            await store.write([bucket])
        }
    }
}
