#if DEBUG
    import Foundation

    struct AcceptanceMapMetrics {
        enum Stage: String, CaseIterable {
            case prepared, selected, repeated, skipped, encoded, rtpPackets
        }

        private struct Series {
            var count: Int64 = 0
            var last: Int64?
            var maxSilence: Int64 = 0

            mutating func record(at now: Int64, start: Int64, count increment: Int64, step: Int64 = 0) {
                count += increment
                maxSilence = max(maxSilence, now - (last ?? start))
                if increment > 1 { maxSilence = max(maxSilence, step) }
                let latest = now + (increment - 1) * step
                last = max(last ?? start, latest)
            }
        }

        let start: Int64
        private var series: [Stage: Series] = [:]
        private var skipReasons: [RideMapDiagnostics.Skip: Int64] = [:]
        private var movingAge = [Int64](repeating: 0, count: 501)
        private var movingSelected: Int64 = 0
        private var movingSkipped: Int64 = 0

        init(start: Int64) { self.start = start }

        mutating func record(_ outcome: RideMapDiagnostics.Outcome, profile: DashVideoProfile, at now: Int64) {
            switch outcome {
            case .prepared: record(.prepared, at: now)
            case .frame(let age, let repeated, _):
                record(.selected, at: now)
                if repeated { record(.repeated, at: now) }
                if profile == .moving {
                    let milliseconds = age / .milliseconds(1)
                    let upperBound = min(500, max(0, Int(milliseconds.rounded(.up))))
                    movingAge[upperBound] += 1
                    movingSelected += 1
                }
            case .skipped(let reason, let count):
                record(.skipped, at: now, count: Int64(count))
                skipReasons[reason, default: 0] += Int64(count)
                if profile == .moving { movingSkipped += Int64(count) }
            }
        }

        mutating func recordMissedTicks(first: Int64, count: Int64, step: Int64, profile: DashVideoProfile) {
            series[.skipped, default: Series()].record(at: first, start: start, count: count, step: step)
            skipReasons[.missedWake, default: 0] += count
            if profile == .moving { movingSkipped += count }
        }

        mutating func record(_ stage: Stage, at now: Int64, count: Int64 = 1) {
            series[stage, default: Series()].record(at: now, start: start, count: count)
        }

        func details(at end: Int64, complete: Bool) -> AcceptanceEvent.Details {
            var counts: [String: Int64] = [
                "durationMs": end - start,
                "movingPlanned": movingSelected + movingSkipped,
                "movingSkipped": movingSkipped,
            ]
            for stage in Stage.allCases {
                let values = series[stage] ?? Series()
                counts[stage.rawValue] = values.count
                counts[stage.rawValue + "MaxSilenceMs"] = max(values.maxSilence, end - (values.last ?? start))
            }
            for (reason, count) in skipReasons { counts["skip_" + reason.rawValue] = count }
            if movingSelected > 0 {
                // Nearest rank over ceiling-millisecond bins; skips are reported separately.
                let rank = movingSelected - movingSelected / 20
                var cumulative: Int64 = 0
                for (age, count) in movingAge.enumerated() {
                    cumulative += count
                    if cumulative >= rank {
                        counts["movingP95AgeMs"] = Int64(age)
                        break
                    }
                }
                counts["movingMaxAgeMs"] = movingAge.lastIndex(where: { $0 > 0 }).map(Int64.init)
            }
            return .init(flags: ["complete": complete], counts: counts)
        }
    }
#endif
