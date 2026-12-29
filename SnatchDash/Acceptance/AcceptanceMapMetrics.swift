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

            mutating func record(at now: Int64, start: Int64, count increment: Int64) {
                count += increment
                maxSilence = max(maxSilence, now - (last ?? start))
                last = max(last ?? start, now)
            }
        }

        private struct MissedRun {
            let first: Int64
            let count: Int64
            let step: Int64
        }

        let start: Int64
        private var series: [Stage: Series] = [:]
        private var skipTimes: [Int64] = []
        private var missedRuns: [MissedRun] = []
        private var skipped: Int64 = 0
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
            guard count > 0 else { return }
            let run = MissedRun(first: first, count: count, step: step)
            if let last = missedRuns.last, last.first > first {
                var index = missedRuns.count - 1
                while index > 0, missedRuns[index - 1].first > first { index -= 1 }
                missedRuns.insert(run, at: index)
            } else {
                missedRuns.append(run)
            }
            skipped += count
            skipReasons[.missedWake, default: 0] += count
            if profile == .moving { movingSkipped += count }
        }

        mutating func record(_ stage: Stage, at now: Int64, count: Int64 = 1) {
            if stage == .skipped {
                skipTimes.append(now)
                skipped += count
            } else {
                series[stage, default: Series()].record(at: now, start: start, count: count)
            }
        }

        private func maximumSkipSilence(until end: Int64) -> Int64 {
            var cursor = start
            var maximum: Int64 = 0
            func advance(to time: Int64) {
                maximum = max(maximum, time - cursor)
                cursor = time
            }

            // Callbacks are monotonic under the recorder lock. Late batches describe disjoint runs of deadlines.
            var point = 0
            for run in missedRuns {
                var next = run.first
                var remaining = run.count
                let last = run.first + (run.count - 1) * run.step

                func consume(_ count: Int64) {
                    advance(to: next)
                    if count > 1 { maximum = max(maximum, run.step) }
                    cursor = next + (count - 1) * run.step
                    next = cursor + run.step
                    remaining -= count
                }

                while point < skipTimes.count, skipTimes[point] <= last {
                    let time = skipTimes[point]
                    if next <= time { consume(min(remaining, (time - next) / run.step + 1)) }
                    advance(to: time)
                    point += 1
                }
                if remaining > 0 { consume(remaining) }
            }
            while point < skipTimes.count {
                advance(to: skipTimes[point])
                point += 1
            }
            return max(maximum, end - cursor)
        }

        func details(at end: Int64, complete: Bool) -> AcceptanceEvent.Details {
            var counts: [String: Int64] = [
                "durationMs": end - start,
                "movingPlanned": movingSelected + movingSkipped,
                "movingSkipped": movingSkipped,
            ]
            for stage in Stage.allCases {
                if stage == .skipped {
                    counts[stage.rawValue] = skipped
                    counts[stage.rawValue + "MaxSilenceMs"] = maximumSkipSilence(until: end)
                } else {
                    let values = series[stage] ?? Series()
                    counts[stage.rawValue] = values.count
                    counts[stage.rawValue + "MaxSilenceMs"] = max(values.maxSilence, end - (values.last ?? start))
                }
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
