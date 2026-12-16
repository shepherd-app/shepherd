import Foundation

/// What a failed git command says, as a person (or a 4,096-byte record) should read it. Git writes
/// progress to stderr with carriage returns ("Updating files: 42% (5/12)\r…"), and a failure after
/// megabytes of it — a full disk in `worktree add`, say — used to surface as that progress cut off
/// mid-line, the real `error:`/`fatal:` lines past the end. So: resolve each line to what a terminal
/// would show last, drop the progress lines, and keep the tail within `byteLimit`.
enum GitOutputText {
    static func failure(_ text: String, byteLimit: Int = 4096) -> String {
        var lines: [String] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            // A terminal redraws from the last carriage return; earlier segments were overwritten.
            let line = rawLine.split(separator: "\r").last.map(String.init) ?? ""
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !isProgress(trimmed) else { continue }
            lines.append(line.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard !lines.isEmpty else { return "" }
        var joined = lines.joined(separator: "\n")
        guard joined.utf8.count > byteLimit else { return joined }
        // Keep the tail — the failure's own lines are the last ones — on a scalar boundary, whole lines.
        let bytes = Array(joined.utf8.suffix(byteLimit))
        var start = 0
        while start < bytes.count, bytes[start] & 0xC0 == 0x80 { start += 1 }
        joined = String(decoding: bytes[start...], as: UTF8.self)
        if let newline = joined.firstIndex(of: "\n") { joined = String(joined[joined.index(after: newline)...]) }
        return "…\n" + joined
    }

    /// The lines git redraws while it works, never the lines it fails with: "Updating files: 42%
    /// (5/12)", "Receiving objects: 100% (8/8)", a clone's "Cloning into bare repository …", the
    /// remote's own counts in fetch, and the final "Total n (delta …), reused …" summary.
    private static func isProgress(_ line: String) -> Bool {
        var text = line
        if text.hasPrefix("remote: ") { text = String(text.dropFirst("remote: ".count)) }
        let prefixes = ["Updating files:", "Updating file:", "Checking out files:", "Cloning into ",
                        "Receiving objects:", "Resolving deltas:", "Counting objects:", "Compressing objects:",
                        "Writing objects:", "Enumerating objects:", "Total "]
        if prefixes.contains(where: text.hasPrefix) { return true }
        // Any other command's "<label>: NN% (done/total)" redraw.
        return text.range(of: #":\s*\d+%\s*\(\d+/\d+\)"#, options: .regularExpression) != nil
    }
}
