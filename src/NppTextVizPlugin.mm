// NppTextViz — macOS port for Nextpad++.
// Original Windows plugin: NppTextViz by Jakub Dvorak (GPL-2.0),
// itself based on the TextFX v0.25 hide-lines code by Chris Severance.
// macOS Port Author: Andrew Letov.
//
// This program is free software; you can redistribute it and/or modify it
// under the terms of the GNU General Public License as published by the
// Free Software Foundation; either version 2 of the License, or (at your
// option) any later version.
//
// Port notes (deliberate divergences from the Windows source):
//  - Strings are UTF-8 throughout (macOS Scintilla buffers are always
//    UTF-8); all MultiByteToWideChar/codepage conversion paths are gone.
//  - SCI_FINDTEXT / SCI_GETTEXTRANGE are compiled out of the host's
//    Scintilla; the port uses SCI_FINDTEXTFULL / SCI_GETTEXTRANGEFULL.
//  - The MSDEVColumnSelect clipboard format has no macOS equivalent:
//    rectangular copies land on the pasteboard as plain text.
//  - "Record Caps unfolding" / caps navigation uses the Caps Lock TOGGLE
//    state ([NSEvent modifierFlags]); Windows used the physically-held
//    key, which macOS does not report through public APIs.
//  - SCI_GETSELTEXT on this host returns the bare selection length
//    (Scintilla 5 semantics), not length+1 as the old Windows headers did.

#import <Cocoa/Cocoa.h>
#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"

#include <cstdio>
#include <cstring>
#include <cstdlib>
#include <string>

#ifndef MAX_PATH
#define MAX_PATH 1024
#endif

#define PLUGIN_NAME "TextViz"
#define PLUGIN_MODULE "NppTextViz"
#define PLUGIN_VERSION "1.0.0"

// ─────────────────────────────────────────────────────────────── globals ──

static NppData nppData;

static const int nbFunc = 36;
static FuncItem funcItem[nbFunc];

// Show/Hide lines sequence (UTF-8, commands terminated by \r\n as upstream).
static std::string gSequence;
static long gStepPosition = 0; // byte offset into gSequence, for stepping

// Config values.
static bool bVizWholeWords = false;
static bool bVizCaseSensitive = false;
static bool bVizRegExp = false;
static bool bVizCapsSeq = false;
#define VIZMENUFLAGS ((bVizCaseSensitive ? SCFIND_MATCHCASE : 0) | \
                      (bVizWholeWords ? SCFIND_WHOLEWORD : 0) |    \
                      (bVizRegExp ? SCFIND_REGEXP : 0))

#define SCDS_COPY 0x1
#define SCDS_DELETE 0x2
#define SCDS_COPYRECTANGULAR 0x4
#define SCDS_COPYAPPEND 0x8

static const char eoltypes[3][4] = { "\r\n", "\r", "\n" };
#ifndef NELEM
#define NELEM(xyzzy) (sizeof(xyzzy) / sizeof(xyzzy[0]))
#endif

// ─────────────────────────────────────────────────────── host messaging ──

static intptr_t nppMsg(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(nppData._nppHandle, msg, w, l);
}
static int curEdit(void) {
    int which = 0;
    nppMsg(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    return which;
}
static intptr_t sciMsg(int whichEdit, uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    uintptr_t h = whichEdit ? nppData._scintillaSecondHandle
                            : nppData._scintillaMainHandle;
    return nppData._sendMessage(h, msg, w, l);
}

// ───────────────────────────────────────────────────────────── helpers ──

static void tvAlert(NSString *text) {
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @PLUGIN_NAME;
    alert.informativeText = text ?: @"";
    [alert addButtonWithTitle:@"OK"];
    [alert runModal];
}

static std::string GetClipboard(void) {
    NSString *s = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
    return s ? std::string(s.UTF8String) : std::string();
}

static void SetClipboard(const std::string &text) {
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:[NSString stringWithUTF8String:text.c_str()] ?: @""
          forType:NSPasteboardTypeString];
}

// Upstream InsertTextToClipboard: COPYAPPEND prepends the previous
// clipboard contents; SCDS_COPYRECTANGULAR has no pasteboard marker here.
static void InsertTextToClipboard(const char *strInput, unsigned flags) {
    if (!strInput) return;
    std::string textToClip(strInput);
    if (flags & SCDS_COPYAPPEND) textToClip = GetClipboard() + textToClip;
    SetClipboard(textToClip);
}

static void replaceAll(std::string &s, const char *from, const char *to) {
    const size_t fl = strlen(from), tl = strlen(to);
    size_t pos = 0;
    while ((pos = s.find(from, pos)) != std::string::npos) {
        s.replace(pos, fl, to);
        pos += tl;
    }
}

// ───────────────────────────────────────────────────── panel (fwd decl) ──

static void panelRefreshSequence(void);          // IDGET
static void panelUpdateSelected(long lParamLike); // ID_UPDATE_SEQUENCE_SELECTED

// forward decls of commands used before their definitions
static void doSequenceReset(void);
static void doSequenceNext(void);
static void doSequenceAll(void);
static void doSequenceStart(void);
static void doSequenceRest(void);
static void doSequenceClear(void);
static void doSelectedAsSequence(void);
static void doShowAllLines(void);
static void doAboutDlg(void);
static void DockableSequenceBox(void);
static bool AlterMenuCheck(int itemno, char action);
static unsigned FindMenuItem(PFUNCPLUGINCMD pFunc);
static void IniSaveSettings(bool save);

// ─────────────────────────────────────────────────────── core routines ──

/// Hide range (verbatim; Scintilla cannot hide line 0, current line kept).
static void HideLineRange(int currentEdit, long curline, long L1, long L2) {
    if (L1 == 0) L1++;
    if (L1 == curline) L1++;
    if (L2 == curline) L2--;
    if (L2 >= L1) {
        if (L1 < curline && curline < L2) {
            sciMsg(currentEdit, SCI_HIDELINES, (uintptr_t)L1, curline - 1);
            sciMsg(currentEdit, SCI_HIDELINES, (uintptr_t)(curline + 1), L2);
        } else {
            sciMsg(currentEdit, SCI_HIDELINES, (uintptr_t)L1, L2);
        }
    }
}

/// based on TextFX v0.25 version (SCI_FINDTEXTFULL on this host)
static bool ShowHideLinesRoutine(int currentEdit, const char *str, char reveal,
                                 bool complementary, unsigned searchflags) {
#define FLAG_CONTINUE 1
#define FLAG_FIRST 2
    bool rv = true;

    if (str) {
        struct Sci_TextToFindFull tr;
        tr.chrg.cpMin = 0;
        tr.chrg.cpMax = (Sci_Position)sciMsg(currentEdit, SCI_GETLENGTH);
        tr.lpstrText = str;
        long curpos = (long)sciMsg(currentEdit, SCI_GETCURRENTPOS);
        long curline = (long)sciMsg(currentEdit, SCI_LINEFROMPOSITION, (uintptr_t)curpos);
        unsigned flags = FLAG_FIRST;
        do {
            long L1 = (long)sciMsg(currentEdit, SCI_LINEFROMPOSITION, (uintptr_t)tr.chrg.cpMin);
            if (sciMsg(currentEdit, SCI_FINDTEXTFULL, searchflags, (intptr_t)&tr) >= 0)
                flags |= FLAG_CONTINUE;
            else
                flags &= ~FLAG_CONTINUE;
            if ((flags & (FLAG_FIRST | FLAG_CONTINUE)) == FLAG_FIRST) {
                tvAlert(@"I'm not going to hide all the lines! Copy something to "
                        @"the Clipboard that can be found!");
                rv = false;
                break;
            }
            long L2 = (long)sciMsg(currentEdit, SCI_LINEFROMPOSITION,
                                   (uintptr_t)((flags & FLAG_CONTINUE) ? tr.chrgText.cpMin
                                                                       : tr.chrg.cpMax));
            if (reveal == '+') {
                if (!complementary) L2 = L1;
                sciMsg(currentEdit, SCI_SHOWLINES, (uintptr_t)L1, L2);
            } else {
                if (complementary)
                    HideLineRange(currentEdit, curline, L1 + 1,
                                  L2 - ((flags & FLAG_CONTINUE) ? 1 : 0));
                else if (L1 != curline)
                    sciMsg(currentEdit, SCI_HIDELINES, (uintptr_t)L1, L1);
            }
            tr.chrg.cpMin = tr.chrgText.cpMax;
            flags &= ~FLAG_FIRST;
        } while (flags & FLAG_CONTINUE);
        sciMsg(currentEdit, SCI_GOTOPOS, (uintptr_t)curpos);
    }
    return rv;
#undef FLAG_CONTINUE
#undef FLAG_FIRST
}

/// Clipboard-driven hide/show; records the operation into the sequence.
static void ClipLinesRoutine(char reveal, bool complementary, unsigned searchflags) {
    std::string va = GetClipboard();

    if (va.find('\n') == std::string::npos && va.find('\r') == std::string::npos) {
        int currentEdit = curEdit();
        if (ShowHideLinesRoutine(currentEdit, va.c_str(), reveal, complementary,
                                 searchflags)) {
            char head[16];
            snprintf(head, sizeof(head), "%c:%s%s%s%s:", reveal,
                     complementary ? "!" : "",
                     (searchflags & SCFIND_MATCHCASE) ? "" : "^",
                     (searchflags & SCFIND_WHOLEWORD) ? "w" : "",
                     (searchflags & SCFIND_REGEXP) ? "r" : "");
            gSequence += head;
            gSequence += va;
            gSequence += "\r\n";
            panelRefreshSequence();
        }
    } else {
        tvAlert(@"Search text cannot contain EOL characters");
    }
}

static void doLinesHideWith(void)    { ClipLinesRoutine('-', false, VIZMENUFLAGS); }
static void doLinesHideWithout(void) { ClipLinesRoutine('-', true, VIZMENUFLAGS); }
static void doLinesShowWith(void)    { ClipLinesRoutine('+', false, VIZMENUFLAGS); }
static void doLinesShowWithout(void) { ClipLinesRoutine('+', true, VIZMENUFLAGS); }

/// Copy/Cut/Delete over hidden('-')/visible('+')/entire('*') selection lines.
static void CopyCutDelRoutine(unsigned flags, char which) {
    int currentEdit = curEdit();

    intptr_t *lps = nullptr, *lpe = nullptr;
    char *charBuf = nullptr;
    size_t buflen;
    bool isError = false;

    size_t lplen;
    long p1 = (long)sciMsg(currentEdit, SCI_GETSELECTIONSTART);
    long p2 = (long)sciMsg(currentEdit, SCI_GETSELECTIONEND);
    if (p1 < p2) {
        unsigned eoltype = (unsigned)sciMsg(currentEdit, SCI_GETEOLMODE);
        int addEOL = 1;
        if (eoltype >= NELEM(eoltypes)) eoltype = NELEM(eoltypes) - 1;

        if (sciMsg(currentEdit, SCI_SELECTIONISRECTANGLE)) {
            flags |= SCDS_COPYRECTANGULAR;
            addEOL = 0;
        } else {
            flags &= ~SCDS_COPYRECTANGULAR;
        }
        long blockstart = (long)sciMsg(currentEdit, SCI_LINEFROMPOSITION, (uintptr_t)p1);
        long blocklines =
            (long)sciMsg(currentEdit, SCI_LINEFROMPOSITION, (uintptr_t)p2) - blockstart + 1;
        long ln;
        for (lplen = 0, ln = 0; ln < blocklines; ln++) {
            int vis = (int)sciMsg(currentEdit, SCI_GETLINEVISIBLE, (uintptr_t)(blockstart + ln));
            if (which == '*' || (vis && which == '+') || (!vis && which == '-')) {
                intptr_t ls = sciMsg(currentEdit, SCI_GETLINESELSTARTPOSITION,
                                     (uintptr_t)(blockstart + ln));
                if (ls == INVALID_POSITION) continue;
                intptr_t le = sciMsg(currentEdit, SCI_GETLINESELENDPOSITION,
                                     (uintptr_t)(blockstart + ln));
                if (le == INVALID_POSITION) continue;

                if (addEOL && ln + 1 < blocklines) {
                    // extend to end of line including its EOL characters
                    le += sciMsg(currentEdit, SCI_POSITIONFROMLINE, (uintptr_t)(blockstart + ln)) +
                          sciMsg(currentEdit, SCI_LINELENGTH, (uintptr_t)(blockstart + ln)) - le;
                }

                if (!lplen || lpe[lplen - 1] != ls) {
                    intptr_t *nlps = (intptr_t *)realloc(lps, sizeof(*lps) * (lplen + 1));
                    if (!nlps) { isError = true; break; }
                    lps = nlps;
                    intptr_t *nlpe = (intptr_t *)realloc(lpe, sizeof(*lpe) * (lplen + 1));
                    if (!nlpe) { isError = true; break; }
                    lpe = nlpe;
                    lps[lplen] = ls;
                    lpe[lplen] = le;
                    lplen++;
                } else {
                    lpe[lplen - 1] = le;
                }
            }
        }

        if ((flags & SCDS_COPY) && !isError) {
            for (buflen = 0, ln = 0; ln < (long)lplen; ln++) {
                struct Sci_TextRangeFull tr;
                tr.chrg.cpMin = lps[ln];
                tr.chrg.cpMax = lpe[ln];

                char *nbuf = (char *)realloc(charBuf,
                                             buflen + (size_t)(tr.chrg.cpMax - tr.chrg.cpMin) + 1);
                if (!nbuf) { isError = true; break; }
                charBuf = nbuf;

                tr.lpstrText = charBuf + buflen;
                buflen += (size_t)sciMsg(currentEdit, SCI_GETTEXTRANGEFULL, 0, (intptr_t)&tr);

                if ((flags & SCDS_COPYRECTANGULAR) && ln + 1 < (long)lplen) {
                    size_t el = strlen(eoltypes[eoltype]);
                    char *nbuf2 = (char *)realloc(charBuf, buflen + el + 1);
                    if (!nbuf2) { isError = true; break; }
                    charBuf = nbuf2;
                    memcpy(charBuf + buflen, eoltypes[eoltype], el + 1);
                    buflen += el;
                }
            }
            if (!isError && charBuf)
                InsertTextToClipboard(charBuf, flags);
        }

        if ((flags & SCDS_DELETE) && !isError) {
            intptr_t curpos = sciMsg(currentEdit, SCI_GETCURRENTPOS);
            sciMsg(currentEdit, SCI_BEGINUNDOACTION);
            for (ln = (long)lplen; ln > 0; ln--) {
#define REMOVING_RANGE 10000
                if (lpe[ln - 1] > REMOVING_RANGE)
                    for (intptr_t ii = lps[ln - 1]; ii <= lpe[ln - 1] - REMOVING_RANGE;
                         ii += REMOVING_RANGE) {
                        sciMsg(currentEdit, SCI_SETTARGETRANGE, (uintptr_t)lps[ln - 1],
                               lps[ln - 1] + REMOVING_RANGE);
                        sciMsg(currentEdit, SCI_REPLACETARGET, 0, (intptr_t)"");
                    }
                sciMsg(currentEdit, SCI_SETTARGETRANGE, (uintptr_t)lps[ln - 1],
                       lps[ln - 1] + (lpe[ln - 1] - lps[ln - 1]) % REMOVING_RANGE);
                sciMsg(currentEdit, SCI_REPLACETARGET, 0, (intptr_t)"");
                if (curpos >= lpe[ln - 1]) {
                    curpos -= lpe[ln - 1] - lps[ln - 1];
                } else if (curpos > lps[ln - 1]) {
                    curpos -= (curpos - lps[ln - 1]);
                }
            }
            sciMsg(currentEdit, SCI_GOTOPOS, (uintptr_t)curpos);
            sciMsg(currentEdit, SCI_ENDUNDOACTION);
        }

        free(charBuf);
        free(lps);
        free(lpe);
    }
}

static void doCopyVisible(void)   { CopyCutDelRoutine(SCDS_COPY, '+'); }
static void doCopyHidden(void)    { CopyCutDelRoutine(SCDS_COPY, '-'); }
static void doCopyAll(void)       { CopyCutDelRoutine(SCDS_COPY, '*'); }
static void doCutVisible(void)    { CopyCutDelRoutine(SCDS_COPY | SCDS_DELETE, '+'); }
static void doCutHidden(void)     { CopyCutDelRoutine(SCDS_COPY | SCDS_DELETE, '-'); }
static void doCutAll(void)        { CopyCutDelRoutine(SCDS_COPY | SCDS_DELETE, '*'); }
static void doDelVisible(void)    { CopyCutDelRoutine(SCDS_DELETE, '+'); }
static void doDelHidden(void)     { CopyCutDelRoutine(SCDS_DELETE, '-'); }
static void doDelAll(void)        { CopyCutDelRoutine(SCDS_DELETE, '*'); }
static void doAppendVisible(void) { CopyCutDelRoutine(SCDS_COPYAPPEND | SCDS_COPY, '+'); }
static void doAppendHidden(void)  { CopyCutDelRoutine(SCDS_COPYAPPEND | SCDS_COPY, '-'); }
static void doAppendAll(void)     { CopyCutDelRoutine(SCDS_COPYAPPEND | SCDS_COPY, '*'); }

/* ============= Invert selection ============= */

// Expects fake line numbers 1..SCI_GETLINECOUNT; L1=0,L2=0 means all lines.
// reveal: '-'=hide; '+'=show, '!'=invert
static void InvertSelectionRoutine(int currentEdit, char reveal, long curline,
                                   long L1, long L2) {
    if (L1 > L2) {
        long temp = L1;
        L1 = L2;
        L2 = temp;
    }
    long L2x = (long)sciMsg(currentEdit, SCI_GETLINECOUNT);

    if (L1 < 1 || L1 > L2x || L2 < 1 || L2 > L2x) {
        L1 = 1;
        L2 = L2x;
    } else {
        L2--;
        L1++;
        if (L1 > L2) {
            L1 = 1;
            L2 = L2x;
        }
    }

    if (reveal == '!') {
        for (; L2 >= L1; L2--)
            if (L2 != curline) {
                if (sciMsg(currentEdit, SCI_GETLINEVISIBLE, (uintptr_t)(L2 - 1)))
                    sciMsg(currentEdit, SCI_HIDELINES, (uintptr_t)(L2 - 1), L2 - 1);
                else
                    sciMsg(currentEdit, SCI_SHOWLINES, (uintptr_t)(L2 - 1), L2 - 1);
            }
    } else {
        if (reveal == '+')
            sciMsg(currentEdit, SCI_SHOWLINES, (uintptr_t)(L1 - 1), L2 - 1);
        else
            HideLineRange(currentEdit, curline - 1, L1 - 1, L2 - 1);
    }
}

static void InvertSelectedOrAllLines(char reveal) {
    int currentEdit = curEdit();
    long curpos = (long)sciMsg(currentEdit, SCI_GETCURRENTPOS);
    long curline = (long)sciMsg(currentEdit, SCI_LINEFROMPOSITION, (uintptr_t)curpos);
    long L2 = curline + 1;
    long L1 = (long)sciMsg(currentEdit, SCI_LINEFROMPOSITION,
                           (uintptr_t)sciMsg(currentEdit, SCI_GETANCHOR)) + 1;
    if (L1 > L2) {
        long temp = L1;
        L1 = L2;
        L2 = temp;
    }
    if (L1 + 1 != L2) { // two consecutive selected lines = no-op (reset is one line)
        char buf[64];
        if (L1 >= L2) {
            L2 = L1 = 0;
            if ((reveal == '+' || reveal == '-') && !gSequence.empty())
                gSequence.clear();
            if (reveal != '+') {
                snprintf(buf, sizeof(buf), "%c*\r\n", reveal);
                gSequence += buf;
            }
        } else {
            snprintf(buf, sizeof(buf), "%c[%ld-%ld]\r\n", reveal, L1, L2);
            gSequence += buf;
        }
        InvertSelectionRoutine(currentEdit, reveal, curline + 1, L1, L2);
        sciMsg(currentEdit, SCI_GOTOPOS, (uintptr_t)curpos);
    }

    panelRefreshSequence();
}

static void doHideSelectedOrAllLines(void)   { InvertSelectedOrAllLines('-'); }
static void doShowSelectedOrAllLines(void)   { InvertSelectedOrAllLines('+'); }
static void doInvertSelectedOrAllLines(void) { InvertSelectedOrAllLines('!'); }

static void doShowAllLines(void) {
    int currentEdit = curEdit();
    doSequenceReset();
    long curpos = (long)sciMsg(currentEdit, SCI_GETCURRENTPOS);
    long curline = (long)sciMsg(currentEdit, SCI_LINEFROMPOSITION, (uintptr_t)curpos);
    InvertSelectionRoutine(currentEdit, '+', curline, 0, 0);
}

static void doInsertSequence(void) {
    int currentEdit = curEdit();
    if (!gSequence.empty()) {
        sciMsg(currentEdit, SCI_REPLACESEL, 0, (intptr_t)gSequence.c_str());
    } else {
        tvAlert(@"You have not performed any show hide operations since your "
                @"last Show All-Reset Lines");
    }
}

/* ============= Sequence part =============

   Commands: \r\n, \r, or \n terminate each command; sequences start with an
   implicit SHOW ALL LINES.
     +:r:searchtext   show lines with found reg-exp text
     +:!:searchtext   show lines without found text
     -:w:searchtext   hide lines with found text whole words only
     -:!^:searchtext  hide lines without found text case insensitive
     +[L1-L2]         show lines between L1-L2
     -[L1-L2]         hide lines between L1-L2
     ![L1-L2]         invert lines L1-L2
     +* / -* / !*     show / hide / invert all lines
*/
static void doSequenceNext(void) {
    int currentEdit = curEdit();
    long curpos = (long)sciMsg(currentEdit, SCI_GETCURRENTPOS);
    long curline = (long)sciMsg(currentEdit, SCI_LINEFROMPOSITION, (uintptr_t)curpos);

    if (gStepPosition < 0) gStepPosition = 0;
    if ((size_t)gStepPosition > gSequence.size()) gStepPosition = (long)gSequence.size();

    size_t eol = (size_t)gStepPosition +
                 strcspn(gSequence.c_str() + gStepPosition, "\r\n");
    std::string cmd = gSequence.substr((size_t)gStepPosition, eol - (size_t)gStepPosition);

    long L1 = 0, L2 = 0;
    char reveal;
    bool complementary = false;
    unsigned searchflags;

    switch (reveal = (cmd.empty() ? '\0' : cmd[0])) {
    case '\0':
        break;
    case '+':
    case '-':
    case '!':
        switch (cmd.size() > 1 ? cmd[1] : '\0') {
        case ':': {
            const char *p = cmd.c_str() + 2;
            searchflags = SCFIND_MATCHCASE;
            const char *end = strchr(p, ':');
            if (!end) {
                tvAlert(@"Can't find : terminator for search text, be sure to "
                        @"use :: if there are no flags");
                break;
            }
            for (; p < end; p++) switch (*p) {
            case 'w': searchflags |= SCFIND_WHOLEWORD; break;
            case 'r': searchflags |= SCFIND_REGEXP; break;
            case '^': searchflags &= ~SCFIND_MATCHCASE; break;
            case '!': complementary = true; break;
            }
            if (strlen(end + 1)) {
                ShowHideLinesRoutine(currentEdit, end + 1, reveal, complementary,
                                     searchflags);
            }
            break;
        }
        case '[':
            if (sscanf(cmd.c_str() + 1, "[%ld-%ld]", &L1, &L2) != 2) {
                L1 = L2 = 0;
            }
            [[fallthrough]];
        case '*':
            InvertSelectionRoutine(currentEdit, reveal, curline + 1, L1, L2);
            break;
        default: {
            char msg[96];
            snprintf(msg, sizeof(msg), "Invalid target %c, try :[*",
                     cmd.size() > 1 ? cmd[1] : '?');
            tvAlert([NSString stringWithUTF8String:msg]);
            break;
        }
        }
        break;
    default: {
        char msg[96];
        snprintf(msg, sizeof(msg), "Invalid reveal %c, try +-!", reveal);
        tvAlert([NSString stringWithUTF8String:msg]);
        break;
    }
    }
    gStepPosition = (long)eol;
    while ((size_t)gStepPosition < gSequence.size() &&
           (gSequence[(size_t)gStepPosition] == '\r' ||
            gSequence[(size_t)gStepPosition] == '\n')) {
        gStepPosition++;
    }
    sciMsg(currentEdit, SCI_GOTOPOS, (uintptr_t)curpos);
    panelUpdateSelected(0);
}

static void doSequenceRest(void) {
    if (gSequence.empty()) {
        tvAlert(@"You have not performed any show hide operations since your "
                @"last Show All Lines");
    } else {
        while ((size_t)gStepPosition < gSequence.size()) doSequenceNext();
    }
    panelUpdateSelected(0);
}

static void doSequenceStart(void) {
    int currentEdit = curEdit();
    long curpos = (long)sciMsg(currentEdit, SCI_GETCURRENTPOS);
    gStepPosition = 0;
    InvertSelectionRoutine(currentEdit, '+', 0, 0, 0);
    sciMsg(currentEdit, SCI_GOTOPOS, (uintptr_t)curpos);
    doSequenceNext();
}

static void doSequenceReset(void) {
    gStepPosition = 0;
    panelUpdateSelected(-1);
}

static void doSequenceAll(void) {
    doSequenceStart();
    doSequenceRest();
}

static void doSequenceClear(void) {
    gSequence.clear();
    panelRefreshSequence();
}

static void doSelectedAsSequence(void) {
    int currentEdit = curEdit();
    // Scintilla 5: returns the bare selection length (0 when empty).
    intptr_t st = sciMsg(currentEdit, SCI_GETSELTEXT, 0, 0);
    if (st > 0) {
        std::string sel((size_t)st + 1, '\0');
        sciMsg(currentEdit, SCI_GETSELTEXT, 0, (intptr_t)sel.data());
        sel.resize(strlen(sel.c_str()));
        gSequence = sel;
        replaceAll(gSequence, "\n", "\r");
        replaceAll(gSequence, "\r\r", "\r");
        replaceAll(gSequence, "\r", "\r\n");
        if (gSequence.empty() || gSequence.back() != '\n') gSequence += "\r\n";
        panelRefreshSequence();
    } else {
        tvAlert(@"No text selected");
    }
}

static void AppendSequence(const char *text) {
    gSequence += text;
    gSequence += "\r\n";
    panelRefreshSequence();
}

// Set the sequence from panel text ("Set Edited"); upstream appends an EOL.
static void SetSequenceFromText(const char *text) {
    gSequence = text ? text : "";
    gSequence += "\r\n";
    panelRefreshSequence();
}

/* ============= menu config / INI ============= */

static unsigned FindMenuItem(PFUNCPLUGINCMD pFunc) {
    for (unsigned itemno = 0; itemno < (unsigned)nbFunc; itemno++)
        if (pFunc == funcItem[itemno]._pFunc) return itemno;
    return 0;
}

static bool AlterMenuCheck(int itemno, char action) {
    switch (action) {
    case '1': funcItem[itemno]._init2Check = true; break;
    case '0': funcItem[itemno]._init2Check = false; break;
    case '!': funcItem[itemno]._init2Check = !funcItem[itemno]._init2Check; break;
    case '-': break; // apply current value only
    }
    if (funcItem[itemno]._cmdID != 0)
        nppMsg(NPPM_SETMENUITEMCHECK, (uintptr_t)funcItem[itemno]._cmdID,
               funcItem[itemno]._init2Check ? 1 : 0);
    return funcItem[itemno]._init2Check;
}

static unsigned miVizWholeWords, miVizRegExp, miVizCaseSens, miVizCapsSeq;
static void doUpdateConfWholeWords(void) { bVizWholeWords = AlterMenuCheck((int)miVizWholeWords, '!'); }
static void doUpdateConfRegExp(void)     { bVizRegExp = AlterMenuCheck((int)miVizRegExp, '!'); }
static void doUpdateConfCaseSens(void)   { bVizCaseSensitive = AlterMenuCheck((int)miVizCaseSens, '!'); }
static void doUpdateCapsSeq(void)        { bVizCapsSeq = AlterMenuCheck((int)miVizCapsSeq, '!'); }

static std::string iniFilePath(void) {
    char dir[MAX_PATH] = {0};
    nppMsg(NPPM_GETPLUGINSCONFIGDIR, MAX_PATH, (intptr_t)dir); // pass a buffer directly — no NULL-lParam length query on this host
    if (!dir[0]) return std::string();
    NSString *nsDir = [NSString stringWithUTF8String:dir];
    [[NSFileManager defaultManager] createDirectoryAtPath:nsDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    return std::string(dir) + "/NppTextViz.ini";
}

static int iniReadInt(const std::string &content, const char *key, int defVal) {
    size_t sec = content.find("[NppTextViz]");
    if (sec == std::string::npos) return defVal;
    size_t pos = content.find(std::string(key) + "=", sec);
    if (pos == std::string::npos) return defVal;
    return atoi(content.c_str() + pos + strlen(key) + 1);
}

static void IniSaveSettings(bool save) {
    miVizWholeWords = FindMenuItem(doUpdateConfWholeWords);
    miVizCaseSens = FindMenuItem(doUpdateConfCaseSens);
    miVizRegExp = FindMenuItem(doUpdateConfRegExp);
    miVizCapsSeq = FindMenuItem(doUpdateCapsSeq);

    std::string path = iniFilePath();
    if (path.empty()) return;

    if (!save) {
        std::string content;
        if (FILE *f = fopen(path.c_str(), "rb")) {
            char buf[4096];
            size_t n;
            while ((n = fread(buf, 1, sizeof(buf), f)) > 0) content.append(buf, n);
            fclose(f);
        }
        bVizWholeWords = AlterMenuCheck((int)miVizWholeWords,
                                        iniReadInt(content, "WholeWordSearch", 0) ? '1' : '0');
        bVizRegExp = AlterMenuCheck((int)miVizRegExp,
                                    iniReadInt(content, "RegExpSearch", 0) ? '1' : '0');
        bVizCaseSensitive = AlterMenuCheck((int)miVizCaseSens,
                                           iniReadInt(content, "CaseSensitiveSearch", 0) ? '1' : '0');
        bVizCapsSeq = AlterMenuCheck((int)miVizCapsSeq,
                                     iniReadInt(content, "CapsSequence", 0) ? '1' : '0');
    } else {
        if (FILE *f = fopen(path.c_str(), "wb")) {
            fprintf(f, "[NppTextViz]\r\n");
            fprintf(f, "WholeWordSearch=%d\r\n", bVizWholeWords ? 1 : 0);
            fprintf(f, "CaseSensitiveSearch=%d\r\n", bVizCaseSensitive ? 1 : 0);
            fprintf(f, "RegExpSearch=%d\r\n", bVizRegExp ? 1 : 0);
            fprintf(f, "CapsSequence=%d\r\n", bVizCapsSeq ? 1 : 0);
            fclose(f);
        }
    }
}

/* ============= About ============= */

static void doAboutDlg(void) {
    tvAlert(@"Version: " @PLUGIN_VERSION
            @"\n\nLicense: GPL\n\n"
            @"Author: Jakub Dvorak <dvorak.jakub@outlook.com>\n"
            @"Based on TextFX plugin v0.25 by Chris Severance\n"
            @"macOS Port Author: Andrew Letov");
}

/* ============= Dockable sequence box ============= */

@interface TvFlippedView : NSView
@end
@implementation TvFlippedView
- (BOOL)isFlipped { return YES; }
@end

@interface TvSequencePanelController : NSObject
@property(nonatomic, strong) NSView *rootView;
@property(nonatomic, strong) NSTextView *textView;
@property(nonatomic, strong) NSButton *btnSet;
@property(nonatomic, strong) NSButton *chkEdit;
- (void)refreshSequence;
- (void)updateSelected:(long)from;
@end

static TvSequencePanelController *gPanel = nil;
static intptr_t gPanelHandle = 0;

@implementation TvSequencePanelController

- (instancetype)init {
    if ((self = [super init])) [self buildUI];
    return self;
}

- (NSButton *)makeButton:(NSString *)title action:(SEL)sel x:(CGFloat)x y:(CGFloat)y w:(CGFloat)w {
    NSButton *b = [NSButton buttonWithTitle:title target:self action:sel];
    b.bezelStyle = NSBezelStyleRounded;
    b.controlSize = NSControlSizeSmall;
    b.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    b.frame = NSMakeRect(x, y, w, 22);
    b.autoresizingMask = NSViewMaxXMargin | NSViewMaxYMargin;
    [self.rootView addSubview:b];
    return b;
}

- (void)buildUI {
    TvFlippedView *root = [[TvFlippedView alloc] initWithFrame:NSMakeRect(0, 0, 300, 420)];
    root.autoresizesSubviews = YES;
    self.rootView = root;

    // Row 1: Reload / Clear / Copy Selected
    [self makeButton:@"Reload" action:@selector(onReload:) x:8 y:6 w:66];
    [self makeButton:@"Clear" action:@selector(onClear:) x:78 y:6 w:58];
    [self makeButton:@"Copy Selected" action:@selector(onCopySelected:) x:140 y:6 w:110];

    // Row 2: transport buttons + Set Edited
    [self makeButton:@"|>" action:@selector(onRunAll:) x:8 y:34 w:34];
    [self makeButton:@"|>||" action:@selector(onRunFirst:) x:44 y:34 w:38];
    [self makeButton:@"X" action:@selector(onShowAll:) x:84 y:34 w:30];
    [self makeButton:@">||" action:@selector(onRunNext:) x:116 y:34 w:36];
    [self makeButton:@">>" action:@selector(onRunRest:) x:154 y:34 w:34];
    self.btnSet = [self makeButton:@"Set Edited" action:@selector(onSetEdited:) x:192 y:34 w:88];
    self.btnSet.enabled = NO;

    // Row 3: label + edit checkbox
    NSTextField *label = [NSTextField labelWithString:@"Sequence:"];
    label.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    label.frame = NSMakeRect(10, 66, 90, 16);
    label.autoresizingMask = NSViewMaxXMargin | NSViewMaxYMargin;
    [root addSubview:label];

    NSButton *chk = [NSButton checkboxWithTitle:@"Edit sequence"
                                         target:self
                                         action:@selector(onCheckEdit:)];
    chk.controlSize = NSControlSizeSmall;
    chk.font = [NSFont systemFontOfSize:[NSFont smallSystemFontSize]];
    chk.frame = NSMakeRect(150, 64, 130, 18);
    chk.autoresizingMask = NSViewMaxXMargin | NSViewMaxYMargin;
    [root addSubview:chk];
    self.chkEdit = chk;

    // Sequence text view (read-only until "Edit sequence" is checked).
    NSScrollView *scroll =
        [[NSScrollView alloc] initWithFrame:NSMakeRect(8, 88, 284, 324)];
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    scroll.borderType = NSBezelBorder;
    scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    NSTextView *tv = [[NSTextView alloc]
        initWithFrame:NSMakeRect(0, 0, scroll.contentSize.width,
                                 scroll.contentSize.height)];
    tv.minSize = NSMakeSize(0, 0);
    tv.maxSize = NSMakeSize(FLT_MAX, FLT_MAX);
    tv.verticallyResizable = YES;
    tv.horizontallyResizable = NO;
    tv.autoresizingMask = NSViewWidthSizable;
    tv.textContainer.widthTracksTextView = YES;
    tv.editable = NO;
    tv.richText = NO;
    tv.font = [NSFont userFixedPitchFontOfSize:[NSFont smallSystemFontSize]];
    tv.textColor = [NSColor textColor];
    tv.backgroundColor = [NSColor textBackgroundColor];
    tv.allowsUndo = YES;
    scroll.documentView = tv;
    self.textView = tv;
    [root addSubview:scroll];
}

- (void)onReload:(id)s { [self refreshSequence]; }                 // IDGET
- (void)onClear:(id)s { doSequenceClear(); }                       // ID_CLEAR
- (void)onCopySelected:(id)s { doSelectedAsSequence(); }           // ID_SETSELECTED
- (void)onRunAll:(id)s { doSequenceAll(); }                        // IDRUNALL
- (void)onRunFirst:(id)s { doSequenceStart(); }                    // IDRUNFIRST
- (void)onShowAll:(id)s { doShowAllLines(); }                      // ID_SHOWALL
- (void)onRunNext:(id)s { doSequenceNext(); }                      // IDRUNNEXT
- (void)onRunRest:(id)s { doSequenceRest(); }                      // IDRUNREST
- (void)onSetEdited:(id)s {                                        // IDSET
    SetSequenceFromText(self.textView.string.UTF8String);
}
- (void)onCheckEdit:(id)s {                                        // ID_CHECKEDIT
    BOOL on = (self.chkEdit.state == NSControlStateValueOn);
    self.btnSet.enabled = on;
    self.textView.editable = on;
}

- (void)refreshSequence {
    NSString *text = [NSString stringWithUTF8String:gSequence.c_str()] ?: @"";
    self.textView.string = text;
}

- (void)updateSelected:(long)from {
    NSUInteger len = self.textView.string.length;
    if (from < 0) {
        [self.textView setSelectedRange:NSMakeRange(0, 0)];
        return;
    }
    // Select the already-executed prefix [0, gStepPosition-1] (byte offsets →
    // UTF-16 indices through the actual prefix substring).
    size_t bytes = gStepPosition > 0 ? (size_t)(gStepPosition - 1) : 0;
    if (bytes > gSequence.size()) bytes = gSequence.size();
    NSString *prefix = [[NSString alloc] initWithBytes:gSequence.data()
                                                length:bytes
                                              encoding:NSUTF8StringEncoding];
    NSUInteger sel = prefix ? prefix.length : 0;
    if (sel > len) sel = len;
    [self.textView setSelectedRange:NSMakeRange(0, sel)];
}

@end

static void panelRefreshSequence(void) {
    if (gPanel) [gPanel refreshSequence];
}
static void panelUpdateSelected(long lParamLike) {
    if (gPanel) [gPanel updateSelected:lParamLike];
}

static void DockableSequenceBox(void) {
    if (!gPanel) gPanel = [[TvSequencePanelController alloc] init];
    if (!gPanelHandle) {
        gPanelHandle = nppMsg(NPPM_DMM_REGISTERPANEL, (uintptr_t)gPanel.rootView,
                              (intptr_t)"Sequence");
        if (gPanelHandle) {
            NppPanelInfo info;
            info.moduleName = PLUGIN_MODULE;
            info.cmdIndex = (int32_t)FindMenuItem(DockableSequenceBox);
            nppMsg(NPPM_DMM_SETPANELINFO, (uintptr_t)gPanelHandle, (intptr_t)&info);
        }
    }
    if (gPanelHandle) nppMsg(NPPM_DMM_SHOWPANEL, (uintptr_t)gPanelHandle);
    panelRefreshSequence();
}

/* ============= plugin scaffolding ============= */

static bool setCommand(size_t index, const char *cmdName, PFUNCPLUGINCMD pFunc,
                       struct ShortcutKey *sk, bool check0nInit) {
    if (index >= (size_t)nbFunc) return false;
    if (!pFunc) return false; // zeroed slot renders as a menu separator

    strncpy(funcItem[index]._itemName, cmdName, NPP_MENU_ITEM_SIZE - 1);
    funcItem[index]._itemName[NPP_MENU_ITEM_SIZE - 1] = '\0';
    funcItem[index]._pFunc = pFunc;
    funcItem[index]._init2Check = check0nInit;
    funcItem[index]._pShKey = sk;
    return true;
}

static void commandMenuInit(void) {
    setCommand(0, "Show selected or reset all lines", doShowSelectedOrAllLines, NULL, false);
    setCommand(1, "Hide selected or hide all lines", doHideSelectedOrAllLines, NULL, false);
    setCommand(2, "Invert selected visibility", doInvertSelectedOrAllLines, NULL, false);
    // 3: separator
    setCommand(4, "Hide lines with clipboard text", doLinesHideWith, NULL, false);
    setCommand(5, "Hide lines without clipboard text", doLinesHideWithout, NULL, false);
    setCommand(6, "Show lines with clipboard text", doLinesShowWith, NULL, false);
    setCommand(7, "Show lines without clipboard text", doLinesShowWithout, NULL, false);
    // 8: separator
    setCommand(9, "Copy hidden selection", doCopyHidden, NULL, false);
    setCommand(10, "Copy visible selection", doCopyVisible, NULL, false);
    setCommand(11, "Copy entire selection", doCopyAll, NULL, false);
    setCommand(12, "Cut hidden selection", doCutHidden, NULL, false);
    setCommand(13, "Cut visible selection", doCutVisible, NULL, false);
    setCommand(14, "Cut entire selection", doCutAll, NULL, false);
    setCommand(15, "Delete hidden selection", doDelHidden, NULL, false);
    setCommand(16, "Delete visible selection", doDelVisible, NULL, false);
    setCommand(17, "Delete entire selection", doDelAll, NULL, false);
    setCommand(18, "Append hidden selection", doAppendHidden, NULL, false);
    setCommand(19, "Append visible selection", doAppendVisible, NULL, false);
    setCommand(20, "Append entire selection", doAppendAll, NULL, false);
    // 21: separator
    setCommand(22, "Hide/Show sequence run all steps", doSequenceAll, NULL, false);
    setCommand(23, "Hide/Show sequence run first step", doSequenceStart, NULL, false);
    setCommand(24, "Hide/Show sequence run next step", doSequenceNext, NULL, false);
    setCommand(25, "Hide/Show sequence run rest steps", doSequenceRest, NULL, false);
    setCommand(26, "Copy selected as sequence", doSelectedAsSequence, NULL, false);
    setCommand(27, "Paste Hide/Show sequence", doInsertSequence, NULL, false);
    // 28: separator
    setCommand(29, "Search Whole Words", doUpdateConfWholeWords, NULL, bVizWholeWords);
    setCommand(30, "Search Case sensitive", doUpdateConfCaseSens, NULL, bVizCaseSensitive);
    setCommand(31, "Search RegEx", doUpdateConfRegExp, NULL, bVizRegExp);
    setCommand(32, "Record Caps unfolding", doUpdateCapsSeq, NULL, bVizCapsSeq);
    // 33: separator
    setCommand(34, "Sequence Box", DockableSequenceBox, NULL, false);
    setCommand(35, "About", doAboutDlg, NULL, false);
}

static void commandMenuCleanUp(void) {
    IniSaveSettings(true);
}

/* ============= exports ============= */

NPP_EXPORT void setInfo(struct NppData notpadPlusData) {
    nppData = notpadPlusData;
    commandMenuInit();
    IniSaveSettings(false);
}

NPP_EXPORT const char *getName(void) {
    return PLUGIN_NAME;
}

NPP_EXPORT struct FuncItem *getFuncsArray(int *nbF) {
    *nbF = nbFunc;
    return funcItem;
}

NPP_EXPORT void beNotified(struct SCNotification *notifyCode) {
    static long prevline = 0;
    if (!notifyCode) return;

    switch (notifyCode->nmhdr.code) {
    case NPPN_SHUTDOWN: {
        commandMenuCleanUp();
        if (gPanelHandle) {
            nppMsg(NPPM_DMM_UNREGISTERPANEL, (uintptr_t)gPanelHandle);
            gPanelHandle = 0;
        }
        break;
    }

    case SCN_UPDATEUI: {
        int currentEdit = curEdit();
        long curpos = (long)sciMsg(currentEdit, SCI_GETCURRENTPOS);
        long curline = (long)sciMsg(currentEdit, SCI_LINEFROMPOSITION, (uintptr_t)curpos);
        // Caps Lock toggle state (macOS does not expose the physically-held
        // key through public APIs; Windows used GetAsyncKeyState).
        bool kscapital =
            ([NSEvent modifierFlags] & NSEventModifierFlagCapsLock) != 0;

        if (kscapital) {
            if (prevline != curline) {
                long dir = curline > prevline ? 1 : -1;
                if (prevline + dir != curline &&
                    !sciMsg(currentEdit, SCI_GETLINEVISIBLE, (uintptr_t)(prevline + dir))) {
                    long col = (long)sciMsg(currentEdit, SCI_GETCOLUMN, (uintptr_t)curpos);
                    curline = prevline + dir;
                    sciMsg(currentEdit, SCI_SHOWLINES, (uintptr_t)curline, curline);
                    sciMsg(currentEdit, SCI_GOTOPOS,
                           (uintptr_t)sciMsg(currentEdit, SCI_FINDCOLUMN,
                                             (uintptr_t)curline, col));
                    if (curline && AlterMenuCheck((int)FindMenuItem(doUpdateCapsSeq), '-')) {
                        char buf[48];
                        snprintf(buf, sizeof(buf), "+[%ld-%ld]", curline, curline + 2);
                        AppendSequence(buf);
                    }
                }
            }
        }
        prevline = curline;
        break;
    }

    default:
        break;
    }
}

NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) {
    return 1;
}
