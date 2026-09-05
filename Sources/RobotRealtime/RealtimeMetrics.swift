import Darwin
import Foundation
import RobotKit

/// What the realtime loop actually achieved, as opposed to what it was configured for.
///
/// "Real-time" is a claim about measured latency, and a system that has not measured it has not
/// earned the word. Every stage is timed separately because the answer to "why is it slow" is
/// almost never the one you would guess: capture, downscale, and the processors have completely
/// different cost curves, and only one of them is usually the problem.
///
/// Percentiles rather than averages. A loop that averages 8 ms and spikes to 90 ms every second
/// is not a 120 Hz loop, and an average says it is.
public struct RealtimeMetrics: Sendable, Hashable, Codable {
    public var framesCaptured: Int
    public var framesProcessed: Int
    /// Frames that were delivered and deliberately declined, because the pipeline was still busy
    /// with the previous one. Declining is correct — a frame from 200ms ago has no value — and
    /// counting it is how the loop reports that it is not keeping up.
    public var framesDropped: Int
    /// Frames the capture engine produced that were identical to the previous one.
    ///
    /// Not a failure and not work avoided by the pipeline: it is the compositor saying the screen
    /// did not change. A still screen producing no new frames is the capture engine working
    /// correctly, and a benchmark that cannot tell that from "the pipeline stalled" is useless.
    public var framesIdentical: Int
    /// What the capture was configured for, so the shortfall is visible without doing arithmetic.
    public var configuredFPS: Int
    public var duration: Double

    public var captureMilliseconds: Statistics
    public var downscaleMilliseconds: Statistics
    public var processingMilliseconds: Statistics
    /// Capture to world-state-updated. The number that matters.
    public var endToEndMilliseconds: Statistics
    /// Per processor, so a slow one is identifiable rather than hidden in the total.
    public var processorMilliseconds: [String: Statistics]

    public var peakResidentMegabytes: Double
    /// This process's CPU across the session, where 100 is one core saturated.
    public var averageCPUPercent: Double

    public init(
        framesCaptured: Int = 0,
        framesProcessed: Int = 0,
        framesDropped: Int = 0,
        framesIdentical: Int = 0,
        configuredFPS: Int = 0,
        duration: Double = 0,
        captureMilliseconds: Statistics = Statistics(),
        downscaleMilliseconds: Statistics = Statistics(),
        processingMilliseconds: Statistics = Statistics(),
        endToEndMilliseconds: Statistics = Statistics(),
        processorMilliseconds: [String: Statistics] = [:],
        peakResidentMegabytes: Double = 0,
        averageCPUPercent: Double = 0
    ) {
        self.framesCaptured = framesCaptured
        self.framesProcessed = framesProcessed
        self.framesDropped = framesDropped
        self.framesIdentical = framesIdentical
        self.configuredFPS = configuredFPS
        self.duration = duration
        self.captureMilliseconds = captureMilliseconds
        self.downscaleMilliseconds = downscaleMilliseconds
        self.processingMilliseconds = processingMilliseconds
        self.endToEndMilliseconds = endToEndMilliseconds
        self.processorMilliseconds = processorMilliseconds
        self.peakResidentMegabytes = peakResidentMegabytes
        self.averageCPUPercent = averageCPUPercent
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            framesCaptured: try container.decode(Int.self, forKey: .framesCaptured, default: 0),
            framesProcessed: try container.decode(Int.self, forKey: .framesProcessed, default: 0),
            framesDropped: try container.decode(Int.self, forKey: .framesDropped, default: 0),
            framesIdentical: try container.decode(Int.self, forKey: .framesIdentical, default: 0),
            configuredFPS: try container.decode(Int.self, forKey: .configuredFPS, default: 0),
            duration: try container.decode(Double.self, forKey: .duration, default: 0),
            captureMilliseconds: try container.decode(Statistics.self, forKey: .captureMilliseconds, default: Statistics()),
            downscaleMilliseconds: try container.decode(Statistics.self, forKey: .downscaleMilliseconds, default: Statistics()),
            processingMilliseconds: try container.decode(Statistics.self, forKey: .processingMilliseconds, default: Statistics()),
            endToEndMilliseconds: try container.decode(Statistics.self, forKey: .endToEndMilliseconds, default: Statistics()),
            processorMilliseconds: try container.decode([String: Statistics].self, forKey: .processorMilliseconds, default: [:]),
            peakResidentMegabytes: try container.decode(Double.self, forKey: .peakResidentMegabytes, default: 0),
            averageCPUPercent: try container.decode(Double.self, forKey: .averageCPUPercent, default: 0)
        )
    }

    /// Frames per second actually delivered to the processors.
    public var achievedFPS: Double {
        duration > 0 ? Double(framesProcessed) / duration : 0
    }

    /// Fraction of delivered frames that were skipped.
    public var dropRate: Double {
        framesCaptured > 0 ? Double(framesDropped) / Double(framesCaptured) : 0
    }

    /// Frames the capture engine never delivered at all, inferred from the configured rate.
    ///
    /// A separate number from `framesDropped`, and a different problem: this one is the window
    /// server or the compositor failing to produce, not the pipeline failing to consume. Reported
    /// rather than folded together, because the fixes are different.
    public var estimatedUndelivered: Int {
        guard configuredFPS > 0, duration > 0 else { return 0 }
        let expected = Int(Double(configuredFPS) * duration)
        return Swift.max(0, expected - framesCaptured - framesIdentical)
    }

    /// Frames per second the pipeline handled, counting the ones it correctly did not need to.
    ///
    /// The honest headline for a still screen: nothing to do is not the same as too slow.
    public var deliveredFPS: Double {
        duration > 0 ? Double(framesCaptured + framesIdentical) / duration : 0
    }

    /// A distribution, kept as the numbers a person actually asks for.
    public struct Statistics: Sendable, Hashable, Codable {
        public var count: Int
        public var mean: Double
        public var p50: Double
        public var p95: Double
        public var p99: Double
        public var max: Double

        public init(
            count: Int = 0, mean: Double = 0, p50: Double = 0,
            p95: Double = 0, p99: Double = 0, max: Double = 0
        ) {
            self.count = count
            self.mean = mean
            self.p50 = p50
            self.p95 = p95
            self.p99 = p99
            self.max = max
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                count: try container.decode(Int.self, forKey: .count, default: 0),
                mean: try container.decode(Double.self, forKey: .mean, default: 0),
                p50: try container.decode(Double.self, forKey: .p50, default: 0),
                p95: try container.decode(Double.self, forKey: .p95, default: 0),
                p99: try container.decode(Double.self, forKey: .p99, default: 0),
                max: try container.decode(Double.self, forKey: .max, default: 0)
            )
        }

        public init(samples: [Double]) {
            guard !samples.isEmpty else { self.init(); return }
            let sorted = samples.sorted()
            func percentile(_ fraction: Double) -> Double {
                let index = Swift.min(sorted.count - 1, Swift.max(0, Int((Double(sorted.count) * fraction).rounded(.down))))
                return sorted[index]
            }
            self.init(
                count: samples.count,
                mean: samples.reduce(0, +) / Double(samples.count),
                p50: percentile(0.50),
                p95: percentile(0.95),
                p99: percentile(0.99),
                max: sorted.last ?? 0
            )
        }

        public var describedText: String {
            String(format: "p50 %.2fms  p95 %.2fms  p99 %.2fms  max %.2fms", p50, p95, p99, max)
        }
    }
}

/// Accumulates timings while a session runs.
///
/// Records raw samples rather than a running summary: percentiles cannot be computed from a mean,
/// and a session is bounded, so keeping a few thousand doubles costs nothing worth optimising.
final class MetricsRecorder: @unchecked Sendable {

    private let lock = NSLock()
    private var capture: [Double] = []
    private var downscale: [Double] = []
    private var processing: [Double] = []
    private var endToEnd: [Double] = []
    private var perProcessor: [String: [Double]] = [:]
    private var captured = 0
    private var processed = 0
    private var dropped = 0
    private var identical = 0
    private var started = ContinuousClock.now
    private var configuredFPS = 0
    private var peakResident: Double = 0
    private var startCPUSeconds: Double = 0

    func begin(configuredFPS: Int = 0) {
        lock.lock(); defer { lock.unlock() }
        self.configuredFPS = configuredFPS
        capture.removeAll(); downscale.removeAll(); processing.removeAll(); endToEnd.removeAll()
        perProcessor.removeAll()
        captured = 0; processed = 0; dropped = 0; identical = 0
        peakResident = 0
        started = .now
        startCPUSeconds = Self.processCPUSeconds()
    }

    func recordCapture(_ milliseconds: Double) {
        lock.lock(); defer { lock.unlock() }
        captured += 1
        capture.append(milliseconds)
    }

    func recordIdentical() {
        lock.lock(); defer { lock.unlock() }
        identical += 1
    }

    func recordDropped(_ count: Int = 1) {
        lock.lock(); defer { lock.unlock() }
        dropped += count
    }

    func recordFrame(
        downscale downscaleMilliseconds: Double,
        processing processingMilliseconds: Double,
        endToEnd endToEndMilliseconds: Double,
        perProcessor timings: [String: Double]
    ) {
        lock.lock(); defer { lock.unlock() }
        processed += 1
        downscale.append(downscaleMilliseconds)
        processing.append(processingMilliseconds)
        endToEnd.append(endToEndMilliseconds)
        for (name, value) in timings { perProcessor[name, default: []].append(value) }
        peakResident = Swift.max(peakResident, Self.residentMegabytes())
    }

    func snapshot() -> RealtimeMetrics {
        lock.lock(); defer { lock.unlock() }
        let duration = started.duration(to: .now).seconds
        let cpuSeconds = Self.processCPUSeconds() - startCPUSeconds
        return RealtimeMetrics(
            framesCaptured: captured,
            framesProcessed: processed,
            framesDropped: dropped,
            framesIdentical: identical,
            configuredFPS: configuredFPS,
            duration: duration,
            captureMilliseconds: .init(samples: capture),
            downscaleMilliseconds: .init(samples: downscale),
            processingMilliseconds: .init(samples: processing),
            endToEndMilliseconds: .init(samples: endToEnd),
            processorMilliseconds: perProcessor.mapValues { .init(samples: $0) },
            peakResidentMegabytes: peakResident,
            averageCPUPercent: duration > 0 ? (cpuSeconds / duration) * 100 : 0
        )
    }

    /// Resident memory, in megabytes.
    static func residentMegabytes() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / (1024 * 1024)
    }

    /// CPU seconds this process has consumed, user plus system, across all threads.
    static func processCPUSeconds() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
        let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
        return user + system
    }
}

extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
    var milliseconds: Double { seconds * 1000 }
}
