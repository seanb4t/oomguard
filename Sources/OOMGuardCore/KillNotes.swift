import Foundation

/// Reasons for kills, left by the guard for the Codex hook to pick up: one file per tool call.
public enum KillNotes {
    static var directory: String { (Config.stateDirectory as NSString).appendingPathComponent("codex") }

    /// Tool call ids come from another process's environment, so only plain names become paths.
    static func path(_ toolCall: String) -> String? {
        let plain = toolCall.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        guard plain, (1...200).contains(toolCall.count) else { return nil }
        return (directory as NSString).appendingPathComponent(toolCall)
    }

    static func leave(_ message: String, toolCall: String) {
        guard let path = path(toolCall) else { return }
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try? message.write(toFile: path, atomically: true, encoding: .utf8)
    }

    /// Answers a Codex PostToolUse hook: the reason, if the guard killed this very tool call.
    public static func answer(hookInput: Data) -> String? {
        guard let input = try? JSONSerialization.jsonObject(with: hookInput) as? [String: Any],
              let toolCall = input["tool_use_id"] as? String, let path = path(toolCall),
              let message = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        try? FileManager.default.removeItem(atPath: path)
        let output = ["hookSpecificOutput": ["hookEventName": "PostToolUse", "additionalContext": message]]
        return (try? JSONSerialization.data(withJSONObject: output)).map { String(decoding: $0, as: UTF8.self) }
    }
}
