import AppKit
import Foundation
import NudgeCore
import NudgeHookCore

// NUDGE_CONFIG_DIR is for the test harness. Left exported in a shell, it
// points the hook at a Nudge that isn't there and prompting silently stops;
// say so in Claude Code instead (systemMessage is shown to the user).
func configDirWarning(_ problem: String) -> String {
    "Nudge is off for this session: NUDGE_CONFIG_DIR is set to \(ConfigDir.url.path), \(problem). "
        + "It's only for Nudge's test harness; unset it to get Nudge prompts back."
}

func exitWithConfigDirWarning(_ problem: String) -> Never {
    writeHookOutput(["systemMessage": configDirWarning(problem)])
    exit(0)
}

if ConfigDir.isOverridden, !FileManager.default.fileExists(atPath: ConfigDir.url.path) {
    exitWithConfigDirWarning("which doesn't exist")
}

// One binary answers both agents. `--agent codex` is added to the Codex hook
// entry; without it the caller is Claude Code.
let agent = HookAgent.from(arguments: CommandLine.arguments)

// Re-read prefs.json on every invocation so the menu bar app's toggles take
// effect immediately.
let settings = Prefs.load()

// Master switch: paused Nudge means the agent falls through to its own prompt.
guard settings.enabled else { exit(0) }

// MARK: - Read stdin

let inputData = FileHandle.standardInput.readDataToEndOfFile()
guard let inputJSON = try? JSONSerialization.jsonObject(with: inputData) as? [String: Any] else {
    exit(0) // Malformed: fall back to the agent's own prompt.
}

let toolName = inputJSON["tool_name"] as? String ?? "Unknown"
let toolInput = inputJSON["tool_input"] as? [String: Any] ?? [:]
// Hook entries written before PermissionRequest support only ever received
// PreToolUse, and some payloads omit the name, so that's the default.
let event = HookEvent(rawValue: inputJSON["hook_event_name"] as? String ?? "") ?? .preToolUse
let cwd = inputJSON["cwd"] as? String ?? FileManager.default.currentDirectoryPath
let sessionId = inputJSON["session_id"] as? String ?? "unknown"
let permissionMode = inputJSON["permission_mode"] as? String ?? "default"

// dontAsk means "never ask me" for both paths; bypassPermissions turns
// patterns off too (see nudgeAsks).
guard nudgeAsks(event: event, permissionMode: permissionMode) else { exit(0) }

// MARK: - Skip when user is already at a terminal/IDE

// The agent's own app counts too: if you're looking at Codex in ChatGPT, or at
// a session in the Claude app, its approval prompt is right there. Asked only
// where it matters: most PreToolUse calls match no pattern and never need it.
func userIsAtAgentUI() -> Bool {
    guard settings.skipWhenTerminalFocused,
          let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return false }
    let entrypoint = ProcessInfo.processInfo.environment["CLAUDE_CODE_ENTRYPOINT"]
    return FrontmostApp.sessionUIBundleIDs(entrypoint: entrypoint, agent: agent.rawValue).contains(frontmost)
}

// The agent is showing its own prompt: leave it to that.
if event == .permissionRequest, userIsAtAgentUI() { exit(0) }

// MARK: - Decide whether to ask

let patternsURL = ConfigDir.url.appendingPathComponent("patterns.txt")

func loadPatterns() -> [String] {
    guard let raw = try? String(contentsOf: patternsURL, encoding: .utf8) else { return [] }
    return raw.split(whereSeparator: { $0.isNewline })
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty && !$0.hasPrefix("#") }
}

let matched: String?
let displayCommand: String

switch event {
case .preToolUse:
    // Fires on every tool call, so only a pattern match earns a popover.
    // The match target is the command, path, or (for MCP) the bare
    // `server__tool` name; the popover shows the full `mcp__` name so you
    // know exactly what you're approving.
    let target: String
    switch family(for: toolName) {
    case .bash: target = toolInput["command"] as? String ?? ""
    case .path: target = displayTarget(toolName: toolName, input: toolInput) // NotebookEdit has its own key
    case .mcp: target = mcpMatchTarget(for: toolName) ?? ""
    case .unknown: exit(0)
    }
    guard let pattern = matchedPattern(toolName: toolName, target: target, patterns: loadPatterns()) else {
        exit(0)
    }
    // You're at the agent's UI, so it asks there. Claude wouldn't have asked
    // on its own (that's what the pattern is for), so say "ask" rather than
    // nothing.
    if userIsAtAgentUI() {
        writeHookOutput(askInAgentUIOutput(pattern: pattern))
        exit(0)
    }
    matched = pattern
    displayCommand = family(for: toolName) == .mcp ? displayTarget(toolName: toolName, input: toolInput) : target

case .permissionRequest:
    // The agent was about to show its own approval prompt. Answer every one
    // of those, except workflow choices that aren't a plain yes/no.
    guard !toolsLeftToAgentUI.contains(toolName) else { exit(0) }
    matched = nil
    displayCommand = displayTarget(toolName: toolName, input: toolInput)
}

let detail = (toolInput["description"] as? String)?
    .trimmingCharacters(in: .whitespacesAndNewlines)

let prompt = Prompt(
    id: UUID().uuidString,
    tool: toolName,
    command: displayCommand,
    cwd: cwd,
    sessionId: sessionId,
    permissionMode: permissionMode,
    matchedPattern: matched,
    agent: agent.rawValue,
    detail: detail?.isEmpty == false ? detail : nil,
    event: event.rawValue,
    callKey: CallKey.make(sessionID: sessionId, toolName: toolName, toolInput: inputJSON["tool_input"]),
    subagentId: inputJSON["agent_id"] as? String
)

// Every way out below that isn't your answer goes through here. Nothing
// printed lets the agent's own prompt take over, except after a pattern
// match, where Claude wouldn't ask and the call would run unasked
// (see noAnswerOutput).
func exitWithoutAnswer(pattern: String?, systemMessage: String? = nil) -> Never {
    if let output = noAnswerOutput(pattern: pattern, systemMessage: systemMessage) {
        writeHookOutput(output)
    }
    exit(0)
}

guard let port = NudgeClient.locatePort() else {
    if ConfigDir.isOverridden {
        exitWithoutAnswer(pattern: matched, systemMessage: configDirWarning("but no Nudge is running there"))
    }
    exitWithoutAnswer(pattern: matched) // Nudge not available.
}

// MARK: - POST and wait

// If the agent dies while we wait, stop holding the prompt open.
CallerWatch.exitWhenCallerGone()

// Codex asks nothing of its own while we wait, so don't hold it forever.
let maxWait = hookMaxWait(agent: agent, environment: ProcessInfo.processInfo.environment,
                          harness: ConfigDir.isOverridden)

let decision: DecisionResponse
do {
    decision = try NudgeClient.postPrompt(prompt, to: "/prompt", port: port, waitAtMost: maxWait)
} catch NudgeClientError.requestTimedOut where maxWait != nil {
    // Exiting closes the socket, which withdraws the prompt in the menu bar.
    // With no decision, the agent's own prompt takes over (a denial would
    // stop the call), and systemMessage tells you why it took a while.
    exitWithoutAnswer(pattern: matched, systemMessage: handBackMessage(agent: agent, waited: maxWait!))
} catch NudgeClientError.unauthorized {
    // Token mismatch — surface to stderr so it shows up in Console.app and
    // the agent's hook log. Silent fallback would mean the user has no idea why
    // their popovers stopped working.
    fputs("nudge-hook: auth failed (token mismatch). Try restarting Nudge.\n", stderr)
    exitWithoutAnswer(pattern: matched)
} catch NudgeClientError.tokenMissing {
    fputs("nudge-hook: token file missing or invalid. Try restarting Nudge.\n", stderr)
    exitWithoutAnswer(pattern: matched)
} catch {
    exitWithoutAnswer(pattern: matched) // Anything else, like the app's 5-minute timeout.
}

// Handed back (cancel), e.g. you paused Nudge while it was asking.
guard decision.decision == .allow || decision.decision == .deny else {
    exitWithoutAnswer(pattern: matched)
}

// MARK: - Answer the agent

writeHookOutput(hookDecisionOutput(event: event, allow: decision.decision == .allow))
exit(0)
