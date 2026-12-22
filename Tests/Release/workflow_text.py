"""Reads a step, and its shell, out of a workflow's text."""
import re


def step(text, name):
    """One step of a workflow, from its `- name:` line to the next step."""
    match = re.search(r"(?ms)^      - name: %s\n(.*?)(?=^      - |^  [a-z]|\Z)" % re.escape(name), text)
    assert match, name
    return match.group(1)


def script(text, name):
    """The step's `run: |` body, unindented the way the runner hands it to bash."""
    body = step(text, name).split("        run: |\n", 1)[1]
    lines = []
    for line in body.splitlines():
        if line and not line.startswith("          "):
            break
        lines.append(line[10:] if line else "")
    return "\n".join(lines) + "\n"
