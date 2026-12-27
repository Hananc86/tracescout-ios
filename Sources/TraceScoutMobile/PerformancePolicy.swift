import Foundation

public enum PerformancePolicy {
    public enum Unit: String, CaseIterable {
        case ms, percent, mb, bps, count, fps
        case enumValue = "enum"
    }

    public enum Metric: String, CaseIterable {
        case coldStart = "cold_start"
        case warmStart = "warm_start"
        case hotStart = "hot_start"
        case cpuPercent = "cpu_percent"
        case memoryMb = "memory_mb"
        case networkThroughputBps = "network_throughput_bps"
        case slowFrames = "slow_frames"
        case frozenFrames = "frozen_frames"
        case frameRate = "frame_rate"
        case batteryPercent = "battery_percent"

        case thermalState = "thermal_state"
        case sdkOverheadCpuPercent = "sdk_overhead_cpu_percent"
        case sdkOverheadBytesPerSec = "sdk_overhead_bytes_per_sec"

        public var rule: Rule { PerformancePolicy.rules[self]! }
    }

    public struct Rule: Equatable {
        public let unit: Unit
        public let min: Double
        public let max: Double
        public let integerOnly: Bool
    }

    static let rules: [Metric: Rule] = [
        .coldStart: Rule(unit: .ms, min: 0, max: 600_000, integerOnly: false),
        .warmStart: Rule(unit: .ms, min: 0, max: 600_000, integerOnly: false),
        .hotStart: Rule(unit: .ms, min: 0, max: 600_000, integerOnly: false),
        .cpuPercent: Rule(unit: .percent, min: 0, max: 6_400, integerOnly: false),
        .memoryMb: Rule(unit: .mb, min: 0, max: 1_048_576, integerOnly: false),
        .networkThroughputBps: Rule(unit: .bps, min: 0, max: 1e11, integerOnly: false),
        .slowFrames: Rule(unit: .count, min: 0, max: 1_000_000, integerOnly: true),
        .frozenFrames: Rule(unit: .count, min: 0, max: 1_000_000, integerOnly: true),
        .frameRate: Rule(unit: .fps, min: 0, max: 1_000, integerOnly: false),
        .batteryPercent: Rule(unit: .percent, min: 0, max: 100, integerOnly: false),
        .thermalState: Rule(unit: .enumValue, min: 0, max: 6, integerOnly: true),
        .sdkOverheadCpuPercent: Rule(unit: .percent, min: 0, max: 6_400, integerOnly: false),
        .sdkOverheadBytesPerSec: Rule(unit: .bps, min: 0, max: 1e11, integerOnly: false),
    ]

    /// Maximum sample interval in milliseconds.
    public static let windowMsMax: Int64 = 3_600_000

    static func refusal(for metric: Metric, value: Double) -> String? {
        guard value.isFinite else { return "value_not_finite" }
        let r = metric.rule
        guard value >= r.min, value <= r.max else { return "value_out_of_range" }
        if r.integerOnly, value.rounded(.towardZero) != value { return "value_not_integer" }
        return nil
    }
}
