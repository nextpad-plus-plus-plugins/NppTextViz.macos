# NppTextViz in-app probe — orchestrator instructions

Self-driving probe (compiled, NOT yet run): invokes the plugin's menu
commands through the NSApp.mainMenu walk and checks SCI_GETLINEVISIBLE /
document text / pasteboard ground truth. No AX driver needed; no modal
alerts are triggered on the happy path.

## Setup (before launching the app)

1. Install the plugin:
   `plugins/NppTextViz/NppTextViz.dylib` ← `build/NppTextViz.dylib`
   (fresh Release build already in the repo's `build/`; no resources).
2. Install the probe: `plugins/TvProbe/TvProbe.dylib` ← `probe/TvProbe.dylib`
   (prebuilt universal, committed).
3. `mkdir -p /tmp/claude-502/cs-probe` and
   `rm -f /tmp/claude-502/cs-probe/tv-probe-done /tmp/claude-502/cs-probe/tv-probe.log`
4. Launch with a KEEPER tab (the probe closes its own fixture):
   `open -a "Nextpad++" <keeper>`; wait ~12 s for
   `/tmp/claude-502/cs-probe/tv-probe-done`; read
   `/tmp/claude-502/cs-probe/tv-probe.log`.

NOTE: the probe uses the general pasteboard (saves the user's clipboard
string at start and restores it at the end). Caps Lock must be OFF while it
runs (the caps-unfold path would otherwise fire on caret moves).

## Expected PASS list (16)

- DOOPEN tv-test.txt
- invoked Hide lines with clipboard text
- hide-with-clipboard hides the alpha lines only
- invoked reset all lines
- reset shows all lines again
- invoked Hide selected lines
- hide-selected hides the interior line (upstream semantics)
- invoked Copy selected as sequence
- invoked sequence run all steps
- sequence replay hides the alpha lines
- invoked Copy visible selection
- copied visible selection text matches
- invoked Delete hidden selection
- delete-hidden removed exactly the hidden lines
- invoked Paste sequence
- pasted sequence appears in the document
- invoked Sequence Box
- Sequence Box panel shows the recorded sequence
- found Search Case sensitive menu item
- Search Case sensitive checkmark toggled

RESULT: ALL PASS

(The "invoked …" lines are also PASS-counted; total printed lines = 20.)

## Cleanup

Remove `plugins/TvProbe/`, `/tmp/claude-502/cs-probe/tv-*`, and the seeded
`plugins/Config/NppTextViz.ini` (written at quit) for pristine state.

## Manual checks for the visual pass

- Sequence Box panel layout (Reload/Clear/Copy Selected; |> |>|| X >|| >>;
  Set Edited + "Edit sequence" checkbox enabling it and the text view).
- Caps Lock ON + arrow through a hidden region unfolds lines one at a time;
  with "Record Caps unfolding" checked it appends `+[n-m]` to the sequence.
- Settings persistence: toggle "Search RegEx", quit, relaunch — checkmark
  restored from NppTextViz.ini.
- Dark/light: panel uses system semantic colors.

## Known upstream-semantics notes (NOT bugs)

- "Hide selected…" on a selection of N lines hides only the interior
  lines (first/last stay visible); two consecutive selected lines = no-op.
- Scintilla cannot hide line 0; the current line is never hidden.
- "Show selected or reset all lines" with no selection CLEARS the recorded
  sequence (upstream behavior).
- Menu typo "Append visible selectiont" fixed to "selection" (deviation).
