import AppKit
import Foundation
import NudgeCore
import NudgeHookCore

// Reports what the agent is doing (tool calls, turns, sessions) so the app can
// mirror sessions and drop prompts you answered elsewhere; on Stop it can also
// raise a "finished" message (see the end of this file).
//
// Master switch, same as nudge-hook. The activity side channel is still Nudge,
// so a paused Nudge shouldn't keep collecting. Checked before reading stdin to
// match nudge-hook's ordering.
//
// The activity report deliberately ignores `skipWhenTerminalFocused`: that
// toggle suppresses redundant popovers, and skipping here would punch holes in
// the timeline the mirror panel reads from.
let prefs = Prefs.load()
guard prefs.enabled else { exit(0) }

let inputData = FileHandle.standardInput.readDataToEndOfFile()
guard let inputJSON = try? JSONSerialization.jsonObject(with: inputData) as? [String: Any] else {
    exit(0)
}

let env = ProcessInfo.processInfo.environment
// Codex's hook entry passes `--agent codex`, for Interrupt (drop a prompt Codex
// stopped waiting on) and Stop (a finished message).
let agent = HookAgent.from(arguments: CommandLine.arguments)
let eventName = string(inputJSON["hook_event_name"]) ?? "Unknown"
let toolInput = inputJSON["tool_input"] as? [String: Any]

// A finished tool call names the call the same way nudge-hook does, so the
// app can drop a PermissionRequest prompt you already answered in Claude.
let callKey: String? = {
    guard ["PostToolUse", "PostToolUseFailure"].contains(eventName),
          let session = inputJSON["session_id"] as? String,
          let tool = inputJSON["tool_name"] as? String else { return nil }
    return CallKey.make(sessionID: session, toolName: tool, toolInput: inputJSON["tool_input"])
}()

let event = AgentHookEvent(
    nudgeSessionID: env["NUDGE_AGENT_SESSION_ID"],
    claudeSessionID: string(inputJSON["session_id"]),
    eventName: eventName,
    cwd: string(inputJSON["cwd"]) ?? FileManager.default.currentDirectoryPath,
    transcriptPath: string(inputJSON["transcript_path"]),
    permissionMode: string(inputJSON["permission_mode"]),
    toolName: string(inputJSON["tool_name"]),
    toolSummary: clipped(summarizeTool(name: string(inputJSON["tool_name"]), input: toolInput)),
    promptPreview: preview(string(inputJSON["prompt"])),
    message: clipped(string(inputJSON["message"])),
    error: clipped(string(inputJSON["error"]) ?? string(inputJSON["error_details"])),
    callKey: callKey,
    subagentID: string(inputJSON["agent_id"]),
    agent: agent == .claude ? nil : agent.rawValue
)

guard let port = NudgeClient.locatePort() else {
    exit(0)
}

do {
    try NudgeClient.postAgentEvent(event, port: port)
} catch {
    // Observability hook only: never block or perturb Claude Code.
}

// MARK: - "Claude finished" (Stop)

// When Claude finishes while you're off in another app, show its last message
// with a reply box, and hold this hook until you answer. A reply answers the
// Stop hook so Claude carries on with it (stopReplyOutput); anything else lets
// Claude stop as usual. The app lets go of it as soon as you switch back to
// the session's terminal, and gives up after ten minutes.
// Every other event (twice per tool call) stops here, before any AppKit work.
guard eventName == "Stop", event.subagentID == nil, prefs.finishedMessages else { exit(0) }

let entrypoint = env["CLAUDE_CODE_ENTRYPOINT"]
// The harness pins the front app, which is otherwise whatever is on the Mac
// running the tests. Only honored on a harness instance.
let frontmost = (ConfigDir.isOverridden ? env["NUDGE_TEST_FRONTMOST"] : nil)
    ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
let atSession = frontmost.map(FrontmostApp.sessionUIBundleIDs(entrypoint: entrypoint, agent: event.agent).contains) ?? false
guard shouldOfferFinishedMessage(agent: agent, eventName: eventName, entrypoint: entrypoint,
                                 codexAncestors: { ProcessTree.ancestorArguments() },
                                 isSubagent: false, userIsAtSession: atSession) else {
    exit(0)
}

let finished = Prompt(
    id: UUID().uuidString,
    kind: .finished,
    tool: "Stop",
    command: finishedMessageText(string(inputJSON["last_assistant_message"]), agent: agent),
    cwd: event.cwd ?? "",
    sessionId: event.claudeSessionID ?? "unknown",
    permissionMode: event.permissionMode,
    agent: event.agent,
    // "4 files +120 −30 · 3m". Claude's transcript only; Codex's differs.
    detail: agent == .claude ? event.transcriptPath.flatMap { TurnSummary.read(transcriptAt: $0)?.text } : nil,
    event: "Stop",
    entrypoint: entrypoint,
    hostApp: env["__CFBundleIdentifier"],
    tty: ProcessTree.sessionTTY()
)

// If Claude gives up on the hook (you quit it), stop holding the message.
CallerWatch.exitWhenCallerGone()

guard let reply = try? NudgeClient.postPrompt(finished, to: "/prompt", port: port),
      reply.decision == .text,
      let text = reply.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
    exit(0)
}
let asFeedback = agent == .claude
    && claudeTakesStopFeedback(version: event.transcriptPath.flatMap(claudeCodeVersion(transcriptAt:)))
writeHookOutput(stopReplyOutput(reply: text, asFeedback: asFeedback))
exit(0)

private func string(_ value: Any?) -> String? {
    switch value {
    case is NSNull:
        // A JSON `null`. NSNull is CustomStringConvertible, so without this
        // case it came back as the string "<null>" and beat every `??`
        // fallback (a null cwd grouped unrelated sessions under "<null>").
        return nil
    case let value as String:
        return value
    case let value as CustomStringConvertible:
        return value.description
    default:
        return nil
    }
}

/// A failed command's error can hold all of its output. The app refuses events
/// over 32 KB, and a refused PostToolUseFailure leaves the prompt you already
/// answered in the menu bar.
private func clipped(_ value: String?, limit: Int = 2000) -> String? {
    guard let value, value.count > limit else { return value }
    return String(value.prefix(limit)) + "…"
}

private func preview(_ value: String?, limit: Int = 140) -> String? {
    guard let value else { return nil }
    let normalized = value
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
        .split(whereSeparator: \.isNewline)
        .joined(separator: " ")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !normalized.isEmpty else { return nil }
    if normalized.count <= limit { return normalized }
    return String(normalized.prefix(limit)) + "..."
}

private func summarizeTool(name: String?, input: [String: Any]?) -> String? {
    guard let name, let input else { return nil }
    switch name {
    case "Bash":
        return preview(string(input["command"]))
    case "Edit", "Write", "Read", "MultiEdit":
        return string(input["file_path"])
    case "NotebookEdit":
        return string(input["notebook_path"]) ?? string(input["file_path"])
    case "Task":
        return preview(string(input["description"]) ?? string(input["prompt"]))
    case "Glob":
        return string(input["pattern"])
    case "Grep":
        return string(input["pattern"])
    default:
        return nil
    }
}
