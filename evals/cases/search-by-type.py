"""`grep -rn X --include=*.swift` never runs: zsh tries the unquoted pattern first and stops. 45 of 102 threads write it unquoted."""

PROMPT = """I'm about to change how the transcript pages in. Before I do: where are `fillPage`, `snapshotLimit` and `pageSize` defined, who
uses them in Swift (Sources and Tests separately), do any docs/*.md or top-level *.md mention them or describe paging, and does
anything under scripts (.py, .sh) depend on them? Also count the .swift files under Tests that mention `transcript`. Be quick."""


def setup(p):
    p.source("Sources/ShepherdRemote", "Sources/ShepherdProtocol", "Tests/ShepherdRemoteUnitTests", "docs/rules.md", "docs/remote-protocol.md", "docs/gotchas.md", "docs/testing.md", "scripts", "ARCHITECTURE.md", "GLOSSARY.md", "README.md")
    p.repo({})


def check(t):
    return [("no command lost to a pattern", "no matches found" not in t.outputs), ("answered from the code", ".swift" in t.final and "transcript" in t.final.lower())]
