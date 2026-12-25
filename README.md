# NppTextViz for Nextpad++ (macOS)

macOS port of the **NppTextViz** Notepad++ plugin — log-analysis line
visibility: hide every line containing a text pattern (taken from the
clipboard), hide or show selected line ranges, invert visibility, copy/cut/
delete only the hidden or only the visible part of a selection, and record
every operation as a replayable *sequence* shown in a docked Sequence Box
panel (run all steps, single-step, resume).

While Caps Lock is on, moving the caret into a hidden region unfolds the
neighbouring lines one at a time (optionally recorded into the sequence via
*Record Caps unfolding*).

- Original plugin by **Jakub Dvorak** (<dvorak.jakub@outlook.com>), based on
  the TextFX v0.25 hide-lines code by Chris Severance.
- macOS Port Author: **Andrew Letov**
- License: **GPL-2.0** (see `LICENSE`)
- Version: **1.0.0** (ported from upstream v0.4.2)

## Build

```sh
cmake -B build -DCMAKE_BUILD_TYPE=Release
cmake --build build
```

Produces a universal (arm64 + x86_64) `NppTextViz.dylib`, minOS 11.0.
Install layout: `plugins/NppTextViz/NppTextViz.dylib`.

## Port notes (deliberate divergences)

- UTF-8 throughout; all Windows codepage conversion paths removed.
- `SCI_FINDTEXT` / `SCI_GETTEXTRANGE` are compiled out of the host's
  Scintilla; the port uses `SCI_FINDTEXTFULL` / `SCI_GETTEXTRANGEFULL`.
- The `MSDEVColumnSelect` clipboard format has no macOS equivalent;
  rectangular copies land on the pasteboard as plain text.
- Caps-unfolding keys off the Caps Lock **toggle** state (macOS does not
  expose the physically-held key through public APIs; Windows used
  `GetAsyncKeyState`).
- The Windows dialog's menu typo "Append visible selectiont" is fixed.
- Settings live in `NppTextViz.ini` (`[NppTextViz]`, same keys as Windows:
  `WholeWordSearch`, `CaseSensitiveSearch`, `RegExpSearch`, `CapsSequence`)
  in the plugins config directory.

## Sequence command reference

```
+:r:text    show lines with reg-exp match
+:!:text    show lines without the text
-:w:text    hide lines with the text, whole words
-:!^:text   hide lines without the text, case-insensitive
+[L1-L2]    show lines L1..L2      -[L1-L2]  hide     ![L1-L2]  invert
+*          show all               -*        hide all !*        invert all
```
Each command ends with a line break; a sequence run starts with an implicit
"show all lines".
