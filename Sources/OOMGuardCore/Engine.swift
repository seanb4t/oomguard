/// Why the guard warns or kills: one code for each trigger. A reader of events.jsonl gets
/// the code and never free text.
public enum Reason: String, Sendable {
    case compressor
    case compressorNow = "compressor-now"
    case timeToFull = "time-to-full"
    case swapRoom = "swap-room"
    case swapRoomNow = "swap-room-now"
    case pressure
}

/// A reason with its numbers. `value` is the reading and `limit` is the limit of the config,
/// both in the unit of the reason: a share of the compressor from 0 to 1, bytes of room for
/// swap, or seconds.
public struct Cause: Equatable, Sendable {
    public var reason: Reason
    public var value: Double
    public var limit: Double

    public init(reason: Reason, value: Double, limit: Double) {
        self.reason = reason; self.value = value; self.limit = limit
    }
}

/// What the guard publishes in status.json: `tight` while a warning condition of the config
/// holds. It is not `Sample.tight`, which says that little memory is free.
public enum Level: String, Sendable {
    case ok
    case tight
}

/// What the engine wants done. The engine itself never touches the system, so the whole
/// policy is testable with synthetic samples.
public enum Action: Equatable, Sendable {
    case log(String)
    /// Tell the user memory is getting tight, and why. The job is the would-be victim, if any.
    case warn(Job?, reasons: String, cause: Cause)
    /// Run the on_agent_job hook for this job, while its agent still has time to fix it.
    /// The guard itself sends nothing to the agent.
    case agentJob(Job)
    /// Kill the job. `immediate` means an emergency trigger fired: SIGKILL, no hooks first.
    /// `cause` is the first trigger that fired.
    case kill(Job, reasons: String, immediate: Bool, cause: Cause)
}

/// A raw reading plus what the engine derived from recent history.
public struct Sample: Equatable, Sendable {
    public var signals: Signals
    /// Seconds until occupancy reaches the kernel's 98% limit at the recent fill rate.
    public var eta: Double
    public var swapinsPerSecond: Double
    /// Seconds since the previous sample; a large value means the guard itself was stalled.
    public var lag: Double
    /// Memory is actually tight: little free memory, or kernel pressure above normal. Only
    /// then do the compressor readings mean a crunch rather than leftover empty segments.
    public var tight: Bool
}

public struct Tick: Sendable {
    public var sample: Sample
    /// The biggest kill candidate (a job of a coding agent), looked up only while something is elevated.
    public var top: Job?
    public var level: Level
    public var actions: [Action]
}

/// The policy. Every trigger is an arm with a leaky bucket of strikes: a sample that trips the
/// arm adds one, a clean sample drains half, and the arm fires at its threshold. Requiring
/// *continuous* pressure fails when the signal flickers (the bucket resets every few seconds
/// and never fills); resetting on one clean sample is how a Mac froze on 2026-10-11 with the
/// guard watching. Immediate arms have a threshold of one.
///
/// The compressor arms (occupancy, time to full) only count while memory is tight; see
/// `Config.tightFreeRAM`.
///
///   warn   occupancy >= warnOccupancy, eta < warnEtaSeconds or headroom low
///          -> notify the user, run the on_agent_job hook for the biggest job
///   kill   any arm fires -> kill the biggest job, then let memory settle
public struct Engine: Sendable {
    public let config: Config
    var history: [Signals] = []
    var strikes: [String: Double] = [:]
    var warnedAt = -Double.infinity
    var agentToldAt: [Int32: Double] = [:]
    var settleUntil = -Double.infinity
    var reportedNoVictim = false
    var lastPressure: PressureLevel = .normal

    /// Fill rate is measured over about this long.
    static let rateWindow: Double = 10
    /// Re-warn (and run the on_agent_job hook again) after this long.
    static let rewarnSeconds: Double = 600
    /// The kernel's own exhaustion threshold.
    static let kernelLimit = 0.98

    public init(config: Config) { self.config = config }

    struct Arm {
        let name: String
        let reason: Reason
        let limit: Double
        let strikesNeeded: Double
        let tripped: (Sample) -> Bool
        /// The reading to report when the arm fires with `strikes` strikes.
        let value: (Sample, _ strikes: Double) -> Double
    }

    var arms: [Arm] {
        let gb = 1_073_741_824.0
        let occupancy: (Sample, Double) -> Double = { sample, _ in sample.signals.occupancy }
        let headroom: (Sample, Double) -> Double = { sample, _ in Double(sample.signals.headroom ?? 0) }
        // An unknown room for swap is under no limit: a failed reading starts no kill.
        let roomUnder: (Sample, Double) -> Bool = { sample, limit in sample.signals.headroom.map { Double($0) < limit } ?? false }
        var arms = [
            Arm(name: "occupancy >= \(percent(config.killOccupancyNow))", reason: .compressorNow, limit: config.killOccupancyNow, strikesNeeded: 1,
                tripped: { $0.tight && $0.signals.occupancy >= config.killOccupancyNow }, value: occupancy),
            Arm(name: "swap headroom < \(config.killHeadroomNowGB)GB", reason: .swapRoomNow, limit: config.killHeadroomNowGB * gb, strikesNeeded: 1,
                tripped: { roomUnder($0, config.killHeadroomNowGB * gb) }, value: headroom),
            Arm(name: "occupancy >= \(percent(config.killOccupancy))", reason: .compressor, limit: config.killOccupancy, strikesNeeded: 2,
                tripped: { $0.tight && $0.signals.occupancy >= config.killOccupancy }, value: occupancy),
            // A fast fill from nearly empty is common and harmless; only believe it from half full.
            Arm(name: "full in < \(Int(config.killEtaSeconds))s", reason: .timeToFull, limit: config.killEtaSeconds, strikesNeeded: 2,
                tripped: { $0.tight && $0.eta < config.killEtaSeconds && $0.signals.occupancy >= 0.5 }, value: { sample, _ in sample.eta }),
            Arm(name: "swap headroom < \(config.killHeadroomGB)GB", reason: .swapRoom, limit: config.killHeadroomGB * gb, strikesNeeded: 2,
                tripped: { roomUnder($0, config.killHeadroomGB * gb) }, value: headroom),
        ]
        if config.pressureCriticalSeconds > 0 {
            // The reading is the seconds of critical pressure that the strikes stand for.
            arms.append(Arm(name: "critical pressure", reason: .pressure, limit: config.pressureCriticalSeconds,
                            strikesNeeded: max(config.pressureCriticalSeconds / config.intervalSeconds, 1),
                            tripped: { $0.signals.pressure == .critical }, value: { _, strikes in strikes * config.intervalSeconds }))
        }
        return arms
    }

    /// The warning conditions of the config that hold for `s`, each with its text for a person.
    func warnings(_ s: Sample) -> [(text: String, cause: Cause)] {
        let warnHeadroom = config.warnHeadroomGB > 0 ? config.warnHeadroomGB * 1_073_741_824 : Double(s.signals.ram)
        var warnings: [(text: String, cause: Cause)] = []
        if s.tight && s.signals.occupancy >= config.warnOccupancy {
            warnings.append(("compressor \(percent(s.signals.occupancy)) full",
                             Cause(reason: .compressor, value: s.signals.occupancy, limit: config.warnOccupancy)))
        }
        if s.tight && s.eta < config.warnEtaSeconds && s.signals.occupancy >= 0.3 {
            warnings.append(("full in about \(Int(s.eta))s", Cause(reason: .timeToFull, value: s.eta, limit: config.warnEtaSeconds)))
        }
        if let room = s.signals.headroom, Double(room) < warnHeadroom {
            warnings.append(("\(gb(room)) of swap headroom left", Cause(reason: .swapRoom, value: Double(room), limit: warnHeadroom)))
        }
        return warnings
    }

    /// Feeds one reading through the policy. `victim` is called at most once, and only when
    /// something is elevated, so a calm machine never scans its process table.
    public mutating func step(_ signals: Signals, victim: () -> Job?) -> Tick {
        let sample = derive(signals)
        history.append(signals)
        history.removeAll { signals.time - $0.time > Engine.rateWindow + 5 }
        var actions: [Action] = []

        if sample.lag > max(5 * config.intervalSeconds, 5) {
            actions.append(.log("STALL: \(Int(sample.lag))s since the previous sample; the guard was not running"))
        }
        if signals.pressure != lastPressure {
            actions.append(.log("pressure \(lastPressure) -> \(signals.pressure)"))
            lastPressure = signals.pressure
        }

        var fired: [(arm: Arm, cause: Cause)] = []
        for arm in arms {
            let count = arm.tripped(sample) ? (strikes[arm.name] ?? 0) + 1 : max((strikes[arm.name] ?? 0) - 0.5, 0)
            strikes[arm.name] = count
            if count >= arm.strikesNeeded && (arm.strikesNeeded <= 1 || signals.time >= settleUntil) {
                fired.append((arm, Cause(reason: arm.reason, value: arm.value(sample, count), limit: arm.limit)))
            }
        }
        let warnings = warnings(sample)
        let reasons = warnings.map(\.text)
        let elevated = !fired.isEmpty || !reasons.isEmpty || signals.pressure > .normal || signals.occupancy >= 0.3
        let top = elevated ? victim() : nil

        if let first = fired.first {
            strikes.removeAll()
            let why = fired.map(\.arm.name).joined(separator: ", ")
            if let job = top {
                actions.append(.kill(job, reasons: why, immediate: fired.contains { $0.arm.strikesNeeded <= 1 }, cause: first.cause))
                history.removeAll()  // measure the fill rate afresh after the kill
                settleUntil = signals.time + config.settleSeconds
                agentToldAt[job.pgid] = nil
                reportedNoVictim = false
            } else if !reportedNoVictim {
                actions.append(.log("\(why), but no job of a coding agent is over \(config.minSizeGB)GB; nothing to kill"))
                reportedNoVictim = true
            }
        } else if let first = warnings.first {
            if signals.time - warnedAt >= Engine.rewarnSeconds {
                warnedAt = signals.time
                actions.append(.warn(top, reasons: reasons.joined(separator: ", "), cause: first.cause))
            }
            if config.agentsEnabled, let job = top, job.agent != nil,
               signals.time - (agentToldAt[job.pgid] ?? -.infinity) >= Engine.rewarnSeconds {
                agentToldAt[job.pgid] = signals.time
                actions.append(.agentJob(job))
            }
        } else {
            reportedNoVictim = false
        }
        return Tick(sample: sample, top: top, level: warnings.isEmpty ? .ok : .tight, actions: actions)
    }

    func derive(_ signals: Signals) -> Sample {
        var eta = Double.infinity
        // The oldest reading within the window, at least half a window back.
        if let old = history.first(where: { signals.time - $0.time <= Engine.rateWindow + 1 }),
           signals.time - old.time >= Engine.rateWindow / 2 {
            let rate = (signals.occupancy - old.occupancy) / (signals.time - old.time)
            if rate > 0 { eta = max((Engine.kernelLimit - signals.occupancy) / rate, 0) }
        }
        var swapins = 0.0
        var lag = 0.0
        if let previous = history.last {
            lag = signals.time - previous.time
            if lag > 0, signals.swapins >= previous.swapins { swapins = Double(signals.swapins - previous.swapins) / lag }
        }
        let tight = signals.pressure > .normal || Double(signals.level) <= config.tightFreeRAM * 100
        return Sample(signals: signals, eta: eta, swapinsPerSecond: swapins, lag: lag, tight: tight)
    }
}

public func percent(_ fraction: Double) -> String { "\(Int((fraction * 100).rounded()))%" }
