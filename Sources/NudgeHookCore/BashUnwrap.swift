import Foundation

// Finds the commands inside a command: `timeout 60 git push`,
// `git -C repo push`, `bash -c 'git push'`, `echo $(git push)`. Prefix and
// exact patterns look at the start of each candidate, so without this a
// wrapper in front hides the command the pattern is about.

/// How deep commands may nest before we stop looking.
private let maxUnwrapDepth = 8

/// Words that can come before a command in the same segment, once
/// `splitBashCommand` has cut at `;` (`for f in a; do rm $f; done`).
private let leadingKeywords: Set<String> = ["!", "if", "then", "elif", "else", "while", "until", "do"]

/// Programs that run the rest of their arguments as a command: the options
/// that take a separate value, and how many arguments come before the command.
private struct Wrapper {
    var valueOptions: Set<String> = []
    var positionals = 0
}

private let wrappers: [String: Wrapper] = [
    "sudo": Wrapper(valueOptions: ["-u", "-g", "-h", "-p", "-C", "-D", "-R", "-T", "-U",
                                   "--user", "--group", "--host", "--prompt", "--chdir"]),
    "doas": Wrapper(valueOptions: ["-u", "-C"]),
    "env": Wrapper(valueOptions: ["-u", "-C", "-P", "--unset", "--chdir"]),
    "timeout": Wrapper(valueOptions: ["-k", "-s", "--kill-after", "--signal"], positionals: 1),
    "gtimeout": Wrapper(valueOptions: ["-k", "-s", "--kill-after", "--signal"], positionals: 1),
    "nice": Wrapper(valueOptions: ["-n", "--adjustment"]),
    "exec": Wrapper(valueOptions: ["-a"]),
    "time": Wrapper(valueOptions: ["-o", "-f"]),
    "stdbuf": Wrapper(valueOptions: ["-i", "-o", "-e"]),
    "caffeinate": Wrapper(valueOptions: ["-t", "-w"]),
    "xargs": Wrapper(valueOptions: ["-I", "-J", "-L", "-n", "-P", "-R", "-S", "-s", "-E", "-d", "-a",
                                    "--max-args", "--max-procs", "--max-lines", "--delimiter", "--arg-file"]),
    "nohup": Wrapper(), "command": Wrapper(), "builtin": Wrapper(), "setsid": Wrapper(),
]

private let shells: Set<String> = ["bash", "sh", "zsh", "dash", "ksh"]

/// git's options before the subcommand that take a separate value.
private let gitValueOptions: Set<String> = ["-C", "-c", "--git-dir", "--work-tree", "--namespace", "--config-env"]

private let findExecOptions: Set<String> = ["-exec", "-execdir", "-ok", "-okdir"]

/// The commands inside `segment` (one segment from `splitBashCommand`), not
/// counting the segment as written.
func unwrappedCommands(in segment: String, depth: Int) -> [String] {
    guard depth < maxUnwrapDepth else { return [] }
    var out: [String] = []
    for body in substitutionBodies(in: segment) {
        out.append(contentsOf: bashCandidates(for: body, depth: depth + 1))
    }
    out.append(contentsOf: unwrapWords(segment, depth: depth))
    return out
}

private func unwrapWords(_ segment: String, depth: Int) -> [String] {
    let words = shellWords(segment)
    var i = 0

    func rest(from n: Int) -> String { n < words.count ? String(segment[words[n].range.lowerBound...]) : "" }

    /// Steps past options, and the values of those that take one.
    func skipOptions(_ valueOptions: Set<String>) {
        while i < words.count, words[i].value.hasPrefix("-") {
            let option = words[i].value
            i += valueOptions.contains(option) ? 2 : 1
            if option == "--" { return }
        }
    }

    while i < words.count {
        let raw = segment[words[i].range]
        // `then (git push)`, `(git push) > log`, `{ git push; } 2>&1`.
        if raw.hasPrefix("(") {
            let inner = String(rest(from: i).dropFirst())
            let end = closingParen(in: inner, from: inner.startIndex) ?? inner.endIndex
            return bashCandidates(for: String(inner[..<end]), depth: depth + 1)
        }
        if raw == "{" {
            // The closing brace splits off as a segment of its own.
            return bashCandidates(for: rest(from: i + 1), depth: depth + 1).filter { $0 != "}" }
        }
        if leadingKeywords.contains(String(raw)) || isAssignment(raw) { i += 1; continue }

        let name = String(words[i].value.split(separator: "/").last ?? "")
        guard let wrapper = wrappers[name] else { break }
        // `command -v rm` looks a command up; it doesn't run it.
        if name == "command", i + 1 < words.count, ["-v", "-V"].contains(words[i + 1].value) { return [] }
        i += 1
        skipOptions(wrapper.valueOptions)
        i += wrapper.positionals
    }
    guard i < words.count else { return [] }

    let name = String(words[i].value.split(separator: "/").last ?? "")
    let start = i
    var out: [String] = []
    i += 1

    if shells.contains(name) {
        while i < words.count {
            let option = words[i].value
            guard option.hasPrefix("-") || option.hasPrefix("+") else { break }
            if option.hasPrefix("-"), !option.hasPrefix("--"), option.contains("c") {
                if i + 1 < words.count {
                    out.append(contentsOf: bashCandidates(for: words[i + 1].value, depth: depth + 1))
                }
                break
            }
            i += option.hasSuffix("o") && option.count == 2 ? 2 : 1   // `-o pipefail`
        }
    } else if name == "eval" {
        let script = words[i...].map(\.value).joined(separator: " ")
        out.append(contentsOf: bashCandidates(for: script, depth: depth + 1))
    } else if name == "find" {
        for n in i..<max(i, words.count) where findExecOptions.contains(words[n].value) {
            out.append(contentsOf: bashCandidates(for: rest(from: n + 1), depth: depth + 1))
        }
    } else if name == "git" {
        skipOptions(gitValueOptions)
    }

    // The command by its plain name, with nothing in front.
    let argsFrom = name == "git" ? i : start + 1
    let plain = argsFrom < words.count ? "\(name) \(rest(from: argsFrom))" : name
    if !name.isEmpty, plain != segment { out.append(plain) }
    return out
}

/// `NAME=value` or `NAME+=value`.
private func isAssignment(_ word: Substring) -> Bool {
    guard let eq = word.firstIndex(of: "=") else { return false }
    var name = word[..<eq]
    if name.last == "+" { name = name.dropLast() }
    guard let first = name.first, first.isLetter || first == "_" else { return false }
    return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
}

/// Splits on unquoted whitespace. `value` is the word as the program sees it
/// (quotes and escapes removed); substitutions are kept as written.
private func shellWords(_ s: String) -> [(value: String, range: Range<String.Index>)] {
    var words: [(value: String, range: Range<String.Index>)] = []
    var value = ""
    var start: String.Index?
    var quote: Character?
    var i = s.startIndex

    while i < s.endIndex {
        let c = s[i]
        let next = s.index(after: i)
        if quote == nil, c.isWhitespace {
            if let begun = start { words.append((value, begun..<i)) }
            start = nil
            value = ""
            i = next
            continue
        }
        if start == nil { start = i }
        if c == "\\", quote != "'", next < s.endIndex {
            let escaped = s[next]
            // In double quotes a backslash only escapes these; a backslash
            // before a newline joins the lines.
            if quote == "\"", !"\"\\$`\n".contains(escaped) { value.append(c) }
            if !escaped.isNewline { value.append(escaped) }
            i = s.index(after: next)
        } else if c == quote {
            quote = nil
            i = next
        } else if quote == nil, c == "'" || c == "\"" {
            quote = c
            i = next
        } else if quote != "'", c == "$" || quote == nil, next < s.endIndex, "$<>".contains(c), s[next] == "(" {
            // Never closed: the rest is one word. Looking again from each `(`
            // would make a lopsided command take quadratic time.
            guard let end = closingParen(in: s, from: s.index(after: next)) else {
                value.append(contentsOf: s[i...])
                i = s.endIndex
                continue
            }
            value.append(contentsOf: s[i...end])
            i = s.index(after: end)
        } else {
            value.append(c)
            i = next
        }
    }
    if let begun = start { words.append((value, begun..<s.endIndex)) }
    return words
}

/// The commands in `$(...)`, backticks and `<(...)`, outermost only. Double
/// quotes don't stop a substitution from running; single quotes do.
private func substitutionBodies(in s: String) -> [String] {
    var bodies: [String] = []
    var inSingle = false
    var inDouble = false
    var i = s.startIndex

    while i < s.endIndex {
        let c = s[i]
        let next = s.index(after: i)
        if inSingle {
            if c == "'" { inSingle = false }
        } else if c == "\\" {
            i = next < s.endIndex ? s.index(after: next) : next
            continue
        } else if c == "'", !inDouble {
            inSingle = true
        } else if c == "\"" {
            inDouble.toggle()
        } else if c == "`" {
            let end = closingBacktick(in: s, from: next) ?? s.endIndex
            bodies.append(s[next..<end].replacingOccurrences(of: "\\`", with: "`"))
            i = end < s.endIndex ? s.index(after: end) : end
            continue
        } else if next < s.endIndex, s[next] == "(", c == "$" || (!inDouble && (c == "<" || c == ">")) {
            let open = s.index(after: next)
            // `$((` is arithmetic: step inside, where a `$(...)` still runs.
            if c == "$", open < s.endIndex, s[open] == "(" { i = s.index(after: open); continue }
            let end = closingParen(in: s, from: open) ?? s.endIndex
            bodies.append(String(s[open..<end]))
            i = end < s.endIndex ? s.index(after: end) : end
            continue
        }
        i = next
    }
    return bodies
}

private func closingBacktick(in s: String, from start: String.Index) -> String.Index? {
    var i = start
    while i < s.endIndex {
        if s[i] == "`" { return i }
        if s[i] == "\\", s.index(after: i) < s.endIndex { i = s.index(after: i) }
        i = s.index(after: i)
    }
    return nil
}

/// The `)` that closes a `(` just before `start`, or nil if there is none.
/// Quotes, nested groups and heredoc bodies are stepped over, so the usual
/// `git commit -m "$(cat <<'EOF' … EOF)"` ends where bash ends it, whatever
/// quotes or parentheses the message has.
func closingParen(in s: String, from start: String.Index) -> String.Index? {
    var i = start
    var depth = 1
    var inDouble = false
    var heredocs: [(delimiter: String, stripTabs: Bool)] = []

    while i < s.endIndex {
        let c = s[i]
        let next = s.index(after: i)
        if c == "\\" {
            i = next < s.endIndex ? s.index(after: next) : next
            continue
        }
        if c == "$", next < s.endIndex, s[next] == "(", inDouble {
            guard let end = closingParen(in: s, from: s.index(after: next)) else { return nil }
            i = s.index(after: end)
            continue
        }
        if c == "\"" { inDouble.toggle(); i = next; continue }
        if inDouble { i = next; continue }

        if c == "'" {
            guard let close = s[next...].firstIndex(of: "'") else { return nil }
            i = s.index(after: close)
            continue
        }
        if c.isNewline, !heredocs.isEmpty {
            i = next
            for doc in heredocs {
                while i < s.endIndex {
                    let lineEnd = s[i...].firstIndex(where: \.isNewline) ?? s.endIndex
                    let line = doc.stripTabs ? s[i..<lineEnd].drop(while: { $0 == "\t" }) : s[i..<lineEnd]
                    i = lineEnd < s.endIndex ? s.index(after: lineEnd) : lineEnd
                    if line == doc.delimiter { break }
                }
            }
            heredocs.removeAll()
            continue
        }
        if s[i...].hasPrefix("((") {
            // Arithmetic, where `<<` is a shift.
            guard let close = s[i...].range(of: "))") else { return nil }
            i = close.upperBound
            continue
        }
        if s[i...].hasPrefix("<<<") { i = s.index(i, offsetBy: 3); continue }
        if s[i...].hasPrefix("<<") {
            i = s.index(i, offsetBy: 2)
            let stripTabs = i < s.endIndex && s[i] == "-"
            if stripTabs { i = s.index(after: i) }
            while i < s.endIndex, s[i] == " " || s[i] == "\t" { i = s.index(after: i) }
            var delimiter = ""
            while i < s.endIndex, !s[i].isWhitespace, !";&|<>()".contains(s[i]) {
                if !"'\"\\".contains(s[i]) { delimiter.append(s[i]) }
                i = s.index(after: i)
            }
            if !delimiter.isEmpty { heredocs.append((delimiter, stripTabs)) }
            continue
        }
        if c == "(" { depth += 1 }
        if c == ")" {
            depth -= 1
            if depth == 0 { return i }
        }
        i = next
    }
    return nil
}
