# Saved designs

> Read when you build from a design the user gave you, or review a change against one.

A design the user gives (image, board screenshot, export) is the spec. Keep a copy, so anyone can
compare the build with it after the thread is gone.

- **Save it before writing code** as `docs/design/boards/<Name>.png`: the canvas board's or
  component's name in PascalCase (`ComposerSpeed`). Several boards of one feature may be
  `<Name>-<state>.png`.
- **Keep it as given.** Never crop, annotate, redraw or replace it with a render of your build.
  Renders go in the PR. A newer design replaces the file in the change that builds it.
- **Name it** in the PR body's Design line. A design given only in words is quoted in the PR.
- What the image can't settle (a glyph's fill, a size, a color) is a question, never a quiet choice.
  If you pick one, say which in your final message.
- Differences from the design follow [DESIGN.md](../../../DESIGN.md#precedence).

## Boards given as drawings

- `DuoLaptopChanges.png`, `DuoLaptopChangesLight.png`: Changes in the laptop pose's switch, above the hinge.
- `DuoLaptopChangesDiff.png`, `DuoLaptopChangesDiffLight.png`: a file opened there, its diff above the hinge.
