import Foundation

public enum ToolFamily {
    case bash       // matches against tool_input.command
    case path       // matches against tool_input.file_path with glob
    case mcp        // matches against tool name minus the `mcp__` prefix with glob
    case unknown
}

public let mcpToolPrefix = "mcp__"

public func family(for tool: String) -> ToolFamily {
    switch tool {
    case "Bash": return .bash
    case "Edit", "Write", "Read", "MultiEdit", "NotebookEdit": return .path
    default:
        if tool.hasPrefix(mcpToolPrefix), tool.count > mcpToolPrefix.count {
            return .mcp
        }
        return .unknown
    }
}

/// For `.mcp` tools, the match target is everything after `mcp__`. So
/// `mcp__playwright__browser_evaluate` becomes `playwright__browser_evaluate`.
/// Returns nil if the tool name isn't an MCP tool.
public func mcpMatchTarget(for tool: String) -> String? {
    guard tool.hasPrefix(mcpToolPrefix), tool.count > mcpToolPrefix.count else { return nil }
    return String(tool.dropFirst(mcpToolPrefix.count))
}

/// Splits a pattern like `Edit(/etc/**)` into ("Edit", "/etc/**"). Rejects any
/// line with no `(`, no trailing `)`, an empty tool name, or an empty inner —
/// those would silently match nothing or (in the case of `Bash(:*)`) match
/// every command and become promotable to "Always allow."
public func parsePattern(_ pattern: String) -> (tool: String, spec: String)? {
    guard let openIdx = pattern.firstIndex(of: "("), pattern.hasSuffix(")") else { return nil }
    let toolPart = String(pattern[..<openIdx])
    let inner = String(pattern[pattern.index(after: openIdx)..<pattern.index(before: pattern.endIndex)])
    guard !toolPart.isEmpty, !inner.isEmpty else { return nil }
    return (toolPart, inner)
}

public func globToRegex(_ glob: String) -> String {
    var out = "^"
    var i = glob.startIndex
    while i < glob.endIndex {
        let c = glob[i]
        switch c {
        case "*":
            let next = glob.index(after: i)
            if next < glob.endIndex && glob[next] == "*" {
                out += ".*"
                i = glob.index(after: next)
                continue
            }
            out += "[^/]*"
        case "?":
            out += "[^/]"
        case "+", "(", ")", "[", "]", "{", "}", "|", "^", "$", ".", "\\":
            out += "\\" + String(c)
        default:
            out += String(c)
        }
        i = glob.index(after: i)
    }
    out += "$"
    return out
}

public func globMatch(path: String, glob: String) -> Bool {
    let pattern = globToRegex(glob)
    return path.range(of: pattern, options: .regularExpression) != nil
}

/// Splits a bash command into top-level subcommands by recognizing sequencing
/// operators (`&&`, `||`, `;`, `|`, `&`) and unquoted newlines outside of quotes,
/// command substitutions, arithmetic expansions, backticks, subshell groups, and
/// brace groups. Skips `&` adjacent to redirection syntax (`&>`, `2>&1`). Not a
/// full bash parser — covers the shapes Claude Code actually emits.
///
/// Newlines separate commands exactly like `;` does, because Claude Code emits
/// multi-line bash constantly and treating the whole block as one segment meant
/// `Bash(rm:*)` never fired on `ls\nrm -rf foo`. A `\` line continuation is
/// consumed by the escape branch above, so continued lines stay joined.
///
/// Heredoc bodies are read line by line with no quote tracking, since bash
/// treats them as plain text: an apostrophe in `Don't` must not open a quote
/// that swallows the rest of the command. At the top level each body line
/// becomes its own candidate segment when the body may run as shell (see
/// `readsHeredocAsText`); a body fed to python, cat and the like is skipped.
/// `#` comments are dropped.
public func splitBashCommand(_ command: String) -> [String] {
    scanBashCommand(command).segments
}

/// The command as infix patterns see it: the raw text minus heredoc bodies
/// that only a non-shell program reads, so `--force` in a python script
/// doesn't match `Bash(*--force*)`.
public func bashInfixText(_ command: String) -> String {
    var out = command
    for range in scanBashCommand(command).textBodies.reversed() {
        out.removeSubrange(range)
    }
    return out
}

/// Programs that read a heredoc as data or as their own language, never as
/// shell. Anything not listed (bash, ssh, docker, an unknown tool) is treated
/// as shell, so a body is only ever skipped when that's clearly safe.
private let heredocTextReaders: Set<String> = [
    "cat", "tee", "node", "deno", "bun", "ruby", "perl", "php", "lua", "Rscript",
    "osascript", "swift", "psql", "mysql", "sqlite3", "jq", "git", "gh",
    "grep", "sed", "awk", "sort", "head", "tail", "wc",
]

/// Leading words that run the next word as the command.
private let commandPrefixes: Set<String> = ["sudo", "env", "command", "exec", "time", "nohup", "nice", "doas"]

/// Whether segment `seg` is a command known to read its stdin as text rather
/// than shell. Leading `VAR=value` words and plain prefixes (`sudo`, `env`) are
/// skipped; a prefix with flags (`sudo -u x`) makes the answer unknown, so no.
private func readsHeredocAsText(_ seg: String) -> Bool {
    var words = seg.split(whereSeparator: { $0 == " " || $0 == "\t" })[...]
    while let w = words.first, w.contains("="), w.first.map({ $0.isLetter || $0 == "_" }) == true {
        words = words.dropFirst()
    }
    while let w = words.first, commandPrefixes.contains(String(w)) {
        words = words.dropFirst()
        if words.first?.hasPrefix("-") == true { return false }
    }
    guard let word = words.first else { return false }
    let name = String(word.split(separator: "/").last ?? word)
    if name.hasPrefix("python") { return name.dropFirst(6).allSatisfy { $0.isNumber || $0 == "." } }
    return heredocTextReaders.contains(name)
}

private func scanBashCommand(_ command: String) -> (segments: [String], textBodies: [Range<String.Index>]) {
    var segments: [String] = []
    var textBodies: [Range<String.Index>] = []
    var lineStart = 0        // index in `segments` of the current line's first command
    var current = ""
    var i = command.startIndex
    var inSingle = false
    var inDouble = false
    var inBacktick = false
    var sawUnclosedSubstitution = false
    var dollarParenDepth = 0
    var arithDepth = 0       // tracks $(( ... )) so its inner && doesn't split
    var subshellDepth = 0    // tracks (cmd; cmd) — keep as one segment for peeling
    var braceDepth = 0       // tracks { cmd; } — same
    var pendingHeredocs: [(delimiter: String, stripTabs: Bool)] = []

    func flush() {
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { segments.append(trimmed) }
        current = ""
    }

    /// True when the next character would start a new word, so `#` there
    /// begins a comment rather than being part of a word like `foo#bar`.
    func atWordStart() -> Bool {
        guard let prev = current.last else { return true }
        return prev.isWhitespace || ";&|(".contains(prev)
    }

    /// Reads the body of every heredoc opened on the line that just ended.
    /// `start` is the index just past that line's newline. Returns the index
    /// of the newline that ends the last terminator line, or endIndex. With
    /// `asText`, top-level body lines are recorded in `textBodies` instead of
    /// becoming segments.
    func consumeHeredocBodies(from start: String.Index, nested: Bool, asText: Bool) -> String.Index {
        var pos = start
        var resume = command.endIndex
        for (n, doc) in pendingHeredocs.enumerated() {
            resume = command.endIndex
            while pos < command.endIndex {
                let lineEnd = command[pos...].firstIndex(where: { $0.isNewline }) ?? command.endIndex
                let line = String(command[pos..<lineEnd])
                let compared = doc.stripTabs ? String(line.drop(while: { $0 == "\t" })) : line
                let isTerminator = compared == doc.delimiter
                if nested {
                    current.append(contentsOf: line)
                } else if !isTerminator {
                    if asText {
                        textBodies.append(pos..<lineEnd)
                    } else {
                        current = line
                        flush()
                    }
                }
                if lineEnd == command.endIndex {
                    pos = lineEnd
                    break
                }
                if isTerminator {
                    // The main loop handles the newline after the last
                    // terminator; one between two bodies is ours to keep.
                    resume = lineEnd
                    if nested && n < pendingHeredocs.count - 1 { current.append(command[lineEnd]) }
                    pos = command.index(after: lineEnd)
                    break
                }
                if nested { current.append(command[lineEnd]) }
                pos = command.index(after: lineEnd)
            }
        }
        pendingHeredocs.removeAll()
        return resume
    }

    /// Parses the delimiter after `<<` or `<<-`, appending the text it covers
    /// to `current`. `start` is the index just past `<<`.
    func readHeredocDelimiter(from start: String.Index) -> String.Index {
        var pos = start
        var stripTabs = false
        if pos < command.endIndex && command[pos] == "-" {
            stripTabs = true
            current.append("-")
            pos = command.index(after: pos)
        }
        while pos < command.endIndex && (command[pos] == " " || command[pos] == "\t") {
            current.append(command[pos])
            pos = command.index(after: pos)
        }
        var delimiter = ""
        while pos < command.endIndex {
            let ch = command[pos]
            if ch == "'" || ch == "\"" {
                guard let close = command[command.index(after: pos)...].firstIndex(of: ch) else { break }
                delimiter.append(contentsOf: command[command.index(after: pos)..<close])
                current.append(contentsOf: command[pos...close])
                pos = command.index(after: close)
                continue
            }
            if ch == "\\" {
                current.append(ch)
                pos = command.index(after: pos)
                continue
            }
            if ch.isWhitespace || ";&|<>()".contains(ch) { break }
            delimiter.append(ch)
            current.append(ch)
            pos = command.index(after: pos)
        }
        if !delimiter.isEmpty { pendingHeredocs.append((delimiter, stripTabs)) }
        return pos
    }

    while i < command.endIndex {
        let c = command[i]

        if c == "\\" && !inSingle {
            current.append(c)
            let next = command.index(after: i)
            if next < command.endIndex {
                current.append(command[next])
                i = command.index(after: next)
            } else {
                i = command.index(after: i)
            }
            continue
        }

        if inSingle {
            current.append(c)
            if c == "'" { inSingle = false }
            i = command.index(after: i)
            continue
        }
        if inDouble {
            // A substitution has its own quotes: a `"` in a heredoc message
            // (`-m "$(cat <<'EOF' …)"`) must not end this string.
            if c == "$", !sawUnclosedSubstitution, command[i...].hasPrefix("$("), !command[i...].hasPrefix("$((") {
                if let end = closingParen(in: command, from: command.index(i, offsetBy: 2)) {
                    current.append(contentsOf: command[i...end])
                    i = command.index(after: end)
                    continue
                }
                sawUnclosedSubstitution = true // don't rescan the rest for each one
            }
            current.append(c)
            if c == "\"" { inDouble = false }
            i = command.index(after: i)
            continue
        }
        if inBacktick {
            current.append(c)
            if c == "`" { inBacktick = false }
            i = command.index(after: i)
            continue
        }

        if arithDepth == 0 {
            // A bare `((` at the start of a word is an arithmetic command, like
            // `$((`: its `<<` is a shift and must not open a heredoc.
            if c == "(" && atWordStart() {
                let n1 = command.index(after: i)
                if n1 < command.endIndex && command[n1] == "(" {
                    arithDepth += 1
                    current.append(contentsOf: "((")
                    i = command.index(after: n1)
                    continue
                }
            }
            // The line holding `<<EOF` ended: its heredoc bodies come next.
            if c.isNewline && !pendingHeredocs.isEmpty {
                let nested = dollarParenDepth > 0 || subshellDepth > 0 || braceDepth > 0
                if nested { current.append(c) } else { flush() }
                // Text only if the heredoc's command and everything after it on
                // the line read it as text: `cat <<EOF | sh` still runs the body.
                let fromHeredoc = segments[lineStart...].drop(while: { !$0.contains("<<") })
                let asText = !nested && !fromHeredoc.isEmpty && fromHeredoc.allSatisfy(readsHeredocAsText)
                i = consumeHeredocBodies(from: command.index(after: i), nested: nested, asText: asText)
                if !nested { lineStart = segments.count }
                continue
            }
            if c == "<" {
                let n1 = command.index(after: i)
                if n1 < command.endIndex && command[n1] == "<" {
                    let n2 = command.index(after: n1)
                    if n2 < command.endIndex && command[n2] == "<" {
                        // `<<<` here-string: not a heredoc.
                        current.append(contentsOf: "<<<")
                        i = command.index(after: n2)
                        continue
                    }
                    current.append(contentsOf: "<<")
                    i = readHeredocDelimiter(from: n2)
                    continue
                }
            }
            if c == "#" && atWordStart() {
                // Comment: skip to the end of the line.
                i = command[i...].firstIndex(where: { $0.isNewline }) ?? command.endIndex
                continue
            }
        }

        if c == "'" { inSingle = true; current.append(c); i = command.index(after: i); continue }
        if c == "\"" { inDouble = true; current.append(c); i = command.index(after: i); continue }
        if c == "`" { inBacktick = true; current.append(c); i = command.index(after: i); continue }

        // $(( arithmetic — checked before $( substitution since both start with $(.
        if c == "$" {
            let n1 = command.index(after: i)
            if n1 < command.endIndex && command[n1] == "(" {
                let n2 = command.index(after: n1)
                if n2 < command.endIndex && command[n2] == "(" {
                    arithDepth += 1
                    current.append(contentsOf: "$((")
                    i = command.index(after: n2)
                    continue
                }
                dollarParenDepth += 1
                current.append("$")
                current.append("(")
                i = command.index(after: n1)
                continue
            }
        }
        if arithDepth > 0 {
            let next = command.index(after: i)
            if c == ")" && next < command.endIndex && command[next] == ")" {
                arithDepth -= 1
                current.append(contentsOf: "))")
                i = command.index(after: next)
                continue
            }
            current.append(c)
            i = command.index(after: i)
            continue
        }
        if dollarParenDepth > 0 {
            if c == "(" { dollarParenDepth += 1 }
            if c == ")" { dollarParenDepth -= 1 }
            current.append(c)
            i = command.index(after: i)
            continue
        }

        // Subshell ( ... ) — keep as one segment so bashCandidates can peel and recurse.
        if c == "(" {
            subshellDepth += 1
            current.append(c)
            i = command.index(after: i)
            continue
        }
        if c == ")" {
            if subshellDepth > 0 { subshellDepth -= 1 }
            current.append(c)
            i = command.index(after: i)
            continue
        }

        // Brace group { ... ; } — `{` only opens a group when it's the start of a token.
        if c == "{" {
            let prev = current.reversed().first(where: { !$0.isWhitespace })
            let atTokenStart = prev == nil || prev == ";" || prev == "&" || prev == "|" || prev == "(" || prev == "{"
            if atTokenStart { braceDepth += 1 }
            current.append(c)
            i = command.index(after: i)
            continue
        }
        if c == "}" && braceDepth > 0 {
            braceDepth -= 1
            current.append(c)
            i = command.index(after: i)
            continue
        }

        // Inside any group, don't split on operators.
        if subshellDepth > 0 || braceDepth > 0 {
            current.append(c)
            i = command.index(after: i)
            continue
        }

        let next = command.index(after: i)

        if c == "&" && next < command.endIndex && command[next] == "&" {
            flush()
            i = command.index(after: next)
            continue
        }
        if c == "|" && next < command.endIndex && command[next] == "|" {
            flush()
            i = command.index(after: next)
            continue
        }

        // Single & is background, but `&>` is redirect-all and `N>&M` is FD-dup.
        if c == "&" {
            let nextIsGt = next < command.endIndex && command[next] == ">"
            let prevIsGt = current.last == ">"
            if nextIsGt || prevIsGt {
                current.append(c)
                i = command.index(after: i)
                continue
            }
            flush()
            i = command.index(after: i)
            continue
        }
        if c == ";" || c == "|" || c.isNewline {
            flush()
            if c.isNewline { lineStart = segments.count }
            i = command.index(after: i)
            continue
        }

        current.append(c)
        i = command.index(after: i)
    }

    flush()
    return (segments, textBodies)
}

/// Returns prefix/exact match candidates for a Bash target — top-level segments
/// from `splitBashCommand`, plus the commands inside them: subshell `(...)` and
/// brace `{...;}` groups, and whatever a wrapper, substitution or option hides
/// (see `unwrappedCommands`). So `(rm -rf foo); ls` yields `["(rm -rf foo)",
/// "rm -rf foo", "ls"]`, letting `Bash(rm:*)` match the wrapped destructive
/// call instead of being silently bypassed.
public func bashCandidates(for target: String) -> [String] {
    bashCandidates(for: target, depth: 0)
}

func bashCandidates(for target: String, depth: Int) -> [String] {
    splitBashCommand(target).flatMap { [$0] + unwrappedCommands(in: $0, depth: depth) }
}

/// Normalizes a bash command for infix substring search so superficial syntax
/// variants don't bypass the safety check. Strips quote markers, backslash
/// escapes, `$(...)` and backtick boundaries, and case-folds. Catches the
/// common accidental bypasses (`--FORCE`, `--for""ce`, `git push --for\\ce`,
/// `$(echo --force)`).
///
/// Does NOT catch determined adversarial inputs — env-var split-and-reassemble
/// (`F=--force git push $F`), `printf '\\x2d\\x2dforce'` hex escapes, `eval`,
/// `base64 -d`, etc. all need real bash interpretation. Nudge's threat model
/// is agent-accident, not adversarial bypass — the agent already has shell
/// access; this just keeps the safety prompt honest against incidental
/// command-shape variation.
public func normalizeForInfix(_ s: String) -> String {
    var out = ""
    var i = s.startIndex
    while i < s.endIndex {
        let c = s[i]
        if c == "\\" {
            let next = s.index(after: i)
            if next < s.endIndex {
                out.append(s[next])
                i = s.index(after: next)
            } else {
                i = s.index(after: i)
            }
            continue
        }
        if c == "'" || c == "\"" || c == "`" {
            i = s.index(after: i)
            continue
        }
        if c == "$" {
            let next = s.index(after: i)
            if next < s.endIndex && s[next] == "(" {
                i = s.index(after: next)
                continue
            }
        }
        if c == "(" || c == ")" {
            i = s.index(after: i)
            continue
        }
        out.append(c)
        i = s.index(after: i)
    }
    return out.lowercased()
}

/// Collapses runs of spaces and tabs to a single space and trims the ends, so
/// `git  push` and `git\tpush` both match a `Bash(git push:*)` prefix. The
/// pattern author writes one spacing; the agent emits whatever it emits.
///
/// Only horizontal whitespace — newlines are a command separator (see
/// `splitBashCommand`), not padding, and any that survive into a segment came
/// from inside quotes or a group where they're significant.
public func collapseWhitespace(_ s: String) -> String {
    var out = ""
    var lastWasSpace = false
    for ch in s {
        if ch == " " || ch == "\t" {
            if !lastWasSpace { out.append(" ") }
            lastWasSpace = true
        } else {
            out.append(ch)
            lastWasSpace = false
        }
    }
    return out.trimmingCharacters(in: .whitespaces)
}

/// True if `segment` starts with `prefix` at a token boundary — segment equals
/// prefix exactly, or the next char after the prefix is whitespace. Stops
/// `Bash(rm:*)` from matching `rmdir` while still matching `rm` and `rm -rf foo`.
/// Both sides are whitespace-collapsed first so spacing variation doesn't
/// silently drop the match.
public func hasTokenPrefix(_ segment: String, prefix: String) -> Bool {
    let seg = collapseWhitespace(segment)
    let pre = collapseWhitespace(prefix)
    guard !pre.isEmpty else { return false }
    if seg == pre { return true }
    guard seg.hasPrefix(pre) else { return false }
    let nextIdx = seg.index(seg.startIndex, offsetBy: pre.count)
    return seg[nextIdx].isWhitespace
}

/// Returns the matched pattern (the literal string from patterns.txt), or nil
/// if no pattern matched.
///
/// Priority: infix matches win over prefix/exact when both fire on the same
/// input. Infix patterns are deny-leaning (you wrote `Bash(*--force*)` because
/// you want to be asked when `--force` appears) so they aren't promotable, and
/// infix taking priority hides the "Always allow" option in the UI.
///
/// Bash matching tokenizes the command into top-level subcommands and peels
/// subshell/brace wrappers so prefix and exact patterns match individual
/// segments of a chained or wrapped call. Infix matching normalizes both sides
/// (strips quotes/backslashes, case-folds, inlines `$(...)` bodies) so trivial
/// syntax variants don't bypass the safety check.
public func matchedPattern(toolName: String, target: String, patterns: [String]) -> String? {
    var firstInfix: String? = nil
    var firstPromotable: String? = nil

    let toolFamily = family(for: toolName)
    let candidates: [String]
    let normalizedTarget: String
    if toolFamily == .bash {
        candidates = bashCandidates(for: target)
        normalizedTarget = normalizeForInfix(bashInfixText(target))
    } else {
        candidates = []
        normalizedTarget = ""
    }

    // MCP patterns are wrapped as `Mcp(spec)`. Match against the inner spec
    // (which is the tool name minus the `mcp__` prefix that lives in `target`).
    let patternToolName = toolFamily == .mcp ? "Mcp" : toolName

    for pattern in patterns {
        guard let (toolPart, inner) = parsePattern(pattern), toolPart == patternToolName else { continue }

        switch toolFamily {
        case .bash:
            if inner.hasPrefix("*") && inner.hasSuffix("*") {
                let needle = normalizeForInfix(String(inner.dropFirst().dropLast()))
                if !needle.isEmpty && normalizedTarget.contains(needle), firstInfix == nil {
                    firstInfix = pattern
                }
            } else if inner.hasSuffix(":*") {
                let prefix = String(inner.dropLast(2))
                guard !prefix.isEmpty else { continue }
                if candidates.contains(where: { hasTokenPrefix($0, prefix: prefix) }), firstPromotable == nil {
                    firstPromotable = pattern
                }
            } else {
                let exact = collapseWhitespace(inner)
                if candidates.contains(where: { collapseWhitespace($0) == exact }), firstPromotable == nil {
                    firstPromotable = pattern
                }
            }
        case .path:
            if globMatch(path: target, glob: inner), firstPromotable == nil {
                firstPromotable = pattern
            }
        case .mcp:
            if globMatch(path: target, glob: inner), firstPromotable == nil {
                firstPromotable = pattern
            }
        case .unknown:
            break
        }
    }

    return firstInfix ?? firstPromotable
}
