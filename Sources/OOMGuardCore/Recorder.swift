import Darwin
import Foundation

/// One line of events.jsonl, for a program that reads it. It holds numbers and codes only: no
/// name and no command line of a process.
public struct Event: Sendable {
    public enum Kind: String, Sendable {
        case kill
        case wouldKill = "would-kill"
        case warn
    }

    public var kind: Kind
    public var time: Double
    /// The agent above the job, and the size of the job. Nil for a warning with no job.
    public var agentPid: Int32?
    public var bytes: UInt64?
    public var cause: Cause

    public init(kind: Kind, time: Double, agentPid: Int32?, bytes: UInt64?, cause: Cause) {
        self.kind = kind; self.time = time; self.agentPid = agentPid; self.bytes = bytes; self.cause = cause
    }
}

/// The content of status.json. `top` is the biggest job under an agent, or nil for no job.
public struct Status: Sendable {
    public var time: Double
    public var level: Level
    /// Nil when the room for swap is unknown.
    public var headroom: UInt64?
    public var top: (bytes: UInt64, agentPid: Int32)?

    public init(time: Double, level: Level, headroom: UInt64?, top: (bytes: UInt64, agentPid: Int32)?) {
        self.time = time; self.level = level; self.headroom = headroom; self.top = top
    }
}

/// The flight recorder: one line of every signal per sample, plus an event log. When memory
/// next gets tight this is the record of what led up to it, on this machine; a gap in the
/// samples means the guard itself was not running. Lines are flushed as written and synced to
/// disk every ten seconds and on every event, so a freeze loses at most a few samples.
///
/// events.log is free text for a person. events.jsonl and status.json are for programs.
public final class Recorder {
    /// The version of the format of events.jsonl and status.json, in the field `v`.
    public static let formatVersion = 1

    public static var samplesPath: String { (Config.stateDirectory as NSString).appendingPathComponent("samples.tsv") }
    public static var eventsPath: String { (Config.stateDirectory as NSString).appendingPathComponent("events.log") }
    static let header = "time\tsegments\tpages\tswap_used_gb\theadroom_gb\teta_s\tswapins_per_s\tpressure\tlevel\tlag_s\ttop_gb\ttop_pgid\n"

    let maxBytes: Int
    let enabled: Bool
    let samplesFile: String
    let eventsFile: String
    let eventLinesFile: String
    let statusFile: String
    var samples: UnsafeMutablePointer<FILE>?
    var events: UnsafeMutablePointer<FILE>?
    var eventLines: UnsafeMutablePointer<FILE>?
    var lastSync = 0.0

    public init(enabled: Bool, maxMB: Double, directory: String = Config.stateDirectory) {
        self.enabled = enabled
        self.maxBytes = Int(maxMB * 1_048_576 / 2)
        samplesFile = (directory as NSString).appendingPathComponent("samples.tsv")
        eventsFile = (directory as NSString).appendingPathComponent("events.log")
        eventLinesFile = (directory as NSString).appendingPathComponent("events.jsonl")
        statusFile = (directory as NSString).appendingPathComponent("status.json")
        PrivateFiles.directory(directory)
        events = PrivateFiles.append(eventsFile)
    }

    /// Appends `event` as one line of events.jsonl. The line is on disk when this returns.
    public func append(_ event: Event) {
        if eventLines == nil { eventLines = PrivateFiles.append(eventLinesFile) }
        guard let eventLines, let line = json([
            "v": Recorder.formatVersion, "time": utc(event.time), "kind": event.kind.rawValue,
            "agent_pid": event.agentPid.map { $0 as Any } ?? NSNull(), "bytes": event.bytes.map { $0 as Any } ?? NSNull(),
            "reason": event.cause.reason.rawValue, "value": event.cause.value, "limit": event.cause.limit,
        ]) else { return }
        fputs(line + "\n", eventLines)
        fflush(eventLines)
        fsync(fileno(eventLines))
    }

    /// Replaces status.json in one step.
    public func publish(_ status: Status) {
        let top: Any = status.top.map { ["bytes": $0.bytes, "agent_pid": $0.agentPid] as [String: Any] } ?? NSNull()
        guard let text = json([
            "v": Recorder.formatVersion, "time": utc(status.time), "level": status.level.rawValue,
            "headroom_bytes": status.headroom.map { $0 as Any } ?? NSNull(), "top": top,
        ]) else { return }
        PrivateFiles.replace(statusFile, with: Data((text + "\n").utf8))
    }

    func json(_ object: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// `time` as UTC text, such as 2026-12-29T21:43:07Z.
    func utc(_ time: Double) -> String {
        var seconds = time_t(time)
        var parts = tm()
        gmtime_r(&seconds, &parts)
        var buffer = [CChar](repeating: 0, count: 32)
        strftime(&buffer, buffer.count, "%Y-%m-%dT%H:%M:%SZ", &parts)
        return String(cString: buffer)
    }

    public func record(_ sample: Sample, top: Job?, durable: Bool = false) {
        guard enabled else { return }
        if samples == nil || ftello(samples) > off_t(maxBytes) {
            if samples != nil {
                fclose(samples)
                rename(samplesFile, samplesFile + ".1")
            } else if hasOtherColumns(samplesFile) {
                rename(samplesFile, samplesFile + ".1")
            }
            samples = PrivateFiles.append(samplesFile)
            if let samples, ftello(samples) == 0 { fputs(Recorder.header, samples) }
        }
        guard let samples else { return }
        let s = sample.signals
        let eta = sample.eta.isFinite ? String(Int(sample.eta)) : ""
        let job = top.map { "\(String(format: "%.1f", Double($0.bytes) / 1_073_741_824))\t\($0.pgid)" } ?? "\t"
        let room = s.headroom.map { String(format: "%.1f", Double($0) / 1_073_741_824) } ?? ""
        fputs("\(stamp(s.time))\t\(String(format: "%.3f\t%.3f\t%.2f", s.segments, s.pages, Double(s.swapUsed) / 1_073_741_824))\t\(room)"
            + "\t\(eta)\t\(Int(sample.swapinsPerSecond))\t\(s.pressure.rawValue)\t\(s.level)\t\(String(format: "%.1f", sample.lag))\t\(job)\n", samples)
        fflush(samples)
        if durable || s.time - lastSync >= 10 {
            fsync(fileno(samples))
            lastSync = s.time
        }
    }

    /// Receives each line for the service log. The default writes it to stdout.
    var service: (String) -> Void = { fputs($0, stdout) }

    /// Writes an event durably to the event log, and `service` to the service log: launchd
    /// makes that file, so it gets the text without the command line of a job.
    public func event(_ message: String, service text: String? = nil) {
        let time = stamp(Date().timeIntervalSince1970)
        service("\(time) \(text ?? message)\n")
        guard let events else { return }
        let line = "\(time) \(message)\n"
        fputs(line, events)
        fflush(events)
        fsync(fileno(events))
    }

    /// A samples file from a version with other columns. It is set aside, so one file never
    /// holds lines of two shapes.
    func hasOtherColumns(_ path: String) -> Bool {
        guard let file = fopen(path, "r") else { return false }
        defer { fclose(file) }
        var buffer = [CChar](repeating: 0, count: 512)
        guard fgets(&buffer, Int32(buffer.count), file) != nil else { return false }
        return String(cString: buffer) != Recorder.header
    }

    func stamp(_ time: Double) -> String {
        var seconds = time_t(time)
        var parts = tm()
        localtime_r(&seconds, &parts)
        var buffer = [CChar](repeating: 0, count: 32)
        strftime(&buffer, buffer.count, "%Y-%m-%dT%H:%M:%S", &parts)
        return String(cString: buffer)
    }
}
