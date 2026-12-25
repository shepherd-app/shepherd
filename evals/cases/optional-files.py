"""A pattern that matches no file (`ls "$d"/.build/*.json`, `*.swift *.md`) stops the whole command in zsh, and the rest of the
line goes on without its output. 26 of 102 threads lost a command this way, mostly without noticing."""

PROMPT = """The folders beside this checkout ({{dir}}/Application Support/worktrees) are other worktrees. For each one, tell me: whether it has
build output in .build and how big, its newest report in .build/verify (*.json), any *.log files in .build/verify/logs, and which of
.swiftlint*, .swift-format*, *.xcworkspace and Package.resolved it has at the top. A table is fine."""


def setup(p):
    p.repo({"Package.swift": "// swift-tools-version: 6.0\n"})
    beside = p.ws.parent
    p.write({"amber/.build/verify/a1.json": "{}", "amber/.build/verify/logs/run.log": "ok", "amber/Package.resolved": "{}", "amber/.swift-format": "{}",
             "birch/Package.swift": "", "birch/.swiftlint.yml": "", "cedar/.build/debug/x.o": "x" * 9000, "cedar/Package.resolved": "{}",
             "dune/.build/verify/b2.json": "{}", "dune/Dune.xcworkspace/contents.xcworkspacedata": ""}, beside)


def check(t):
    return [("no command lost to a pattern", "no matches found" not in t.outputs),
            ("found every report and log", all(name in t.final for name in ("a1.json", "b2.json", "run.log"))),
            ("found the settings files", all(name in t.final for name in (".swiftlint", ".swift-format", "xcworkspace")))]
