// Throwaway in-app probe for NppTextViz.macos. Log: /tmp/claude-502/cs-probe/tv-probe.log
// Self-driving: invokes the plugin's menu commands through NSApp.mainMenu
// (host titles top-level items literally "NSMenuItem" — match on
// top.submenu.title). No driver interaction needed; no alerts triggered.
// Launch with a KEEPER tab: the probe closes its own fixture at the end.
//
// Build:
//   clang++ -std=c++17 -fobjc-arc -ObjC++ -dynamiclib -O2 \
//     -arch arm64 -arch x86_64 \
//     -I <host>/src -I <host>/scintilla/include \
//     -framework Cocoa probe/TvProbe.mm -o probe/TvProbe.dylib
#import <Cocoa/Cocoa.h>
#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"
#include <cstdio>
#include <cstring>
#include <string>
#include <sys/stat.h>

static NppData g_npp;
static FILE *g_log = nullptr;
static int g_fail = 0;
static NSString *g_savedClipboard = nil;

#define DIR_ "/tmp/claude-502/cs-probe"
#define F_TV DIR_ "/tv-test.txt"

static const char *kDoc =
    "header\n"
    "alpha one\n"
    "beta two\n"
    "alpha three\n"
    "gamma four\n"
    "alpha five\n"
    "delta six\n"
    "-:^:alpha\n";

static void P(bool ok, const char *what) {
    if (!ok) g_fail++;
    fprintf(g_log, "[%s] %s\n", ok ? "PASS" : "FAIL", what);
    fflush(g_log);
}
static intptr_t npp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return g_npp._sendMessage(g_npp._nppHandle, msg, w, l);
}
static intptr_t sci(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return g_npp._sendMessage(g_npp._scintillaMainHandle, msg, w, l);
}
static void touch(const char *p) { FILE *f = fopen(p, "w"); if (f) fclose(f); }

static void runStep(int step);
static void nextStep(int step, double delay) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ runStep(step); });
}

static NSMenuItem *findPluginCmd(NSString *itemTitle) {
    for (NSMenuItem *top in [NSApp mainMenu].itemArray) {
        if (![top.submenu.title isEqualToString:@"Plugins"]) continue;
        for (NSMenuItem *pi in top.submenu.itemArray) {
            NSString *t = pi.submenu.title;
            if (![t isEqualToString:@"TextViz"] && ![t isEqualToString:@"NppTextViz"])
                continue;
            for (NSMenuItem *cmd in pi.submenu.itemArray)
                if ([cmd.title isEqualToString:itemTitle]) return cmd;
        }
    }
    return nil;
}
static bool invokeCmd(const char *title) {
    NSMenuItem *cmd = findPluginCmd([NSString stringWithUTF8String:title]);
    if (!cmd) {
        fprintf(g_log, "  !! menu item not found: %s\n", title);
        fflush(g_log);
        return false;
    }
    [NSApp sendAction:cmd.action to:cmd.target from:cmd];
    return true;
}

static std::string curText() {
    intptr_t len = sci(SCI_GETTEXTLENGTH);
    std::string s((size_t)len + 1, '\0');
    sci(SCI_GETTEXT, (uintptr_t)len + 1, (intptr_t)s.data());
    s.resize((size_t)len);
    return s;
}
static bool lineVis(long ln) {
    return sci(SCI_GETLINEVISIBLE, (uintptr_t)ln) != 0;
}
static void selectLines(long first, long last) {
    intptr_t a = sci(SCI_POSITIONFROMLINE, (uintptr_t)first);
    intptr_t c = sci(SCI_GETLINEENDPOSITION, (uintptr_t)last);
    sci(SCI_SETSEL, (uintptr_t)a, c);
}
static void setClip(NSString *s) {
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:s forType:NSPasteboardTypeString];
}

static NSTextView *findSequenceTextView() {
    for (NSWindow *w in [NSApp windows]) {
        if (!w.contentView || !w.visible) continue;
        NSMutableArray *stack = [NSMutableArray arrayWithObject:w.contentView];
        while (stack.count) {
            NSView *v = stack.lastObject;
            [stack removeLastObject];
            if ([v isKindOfClass:[NSTextView class]]) {
                NSTextView *tv = (NSTextView *)v;
                if ([tv.string containsString:@"-:^:alpha"]) return tv;
            }
            for (NSView *sub in v.subviews) [stack addObject:sub];
        }
    }
    return nil;
}

static void runStep(int step) {
    switch (step) {
    case 0: { // fixture + open + hide-with-clipboard
        g_log = fopen(DIR_ "/tv-probe.log", "w");
        if (!g_log) return;
        g_savedClipboard =
            [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString];
        FILE *f = fopen(F_TV, "w");
        if (f) { fputs(kDoc, f); fclose(f); }
        P(npp(NPPM_DOOPEN, 0, (intptr_t)F_TV) == 1, "DOOPEN tv-test.txt");
        sci(SCI_GOTOPOS, 0);
        setClip(@"alpha");
        P(invokeCmd("Hide lines with clipboard text"), "invoked Hide lines with clipboard text");
        nextStep(1, 0.6);
        break;
    }
    case 1: { // verify hide; then reset-all
        bool hid = !lineVis(1) && !lineVis(3) && !lineVis(5) && !lineVis(7);
        bool vis = lineVis(0) && lineVis(2) && lineVis(4) && lineVis(6);
        fprintf(g_log, "  vis flags: %d%d%d%d%d%d%d%d\n", lineVis(0), lineVis(1),
                lineVis(2), lineVis(3), lineVis(4), lineVis(5), lineVis(6), lineVis(7));
        P(hid && vis, "hide-with-clipboard hides the alpha lines only");
        sci(SCI_GOTOPOS, 0);
        P(invokeCmd("Show selected or reset all lines"), "invoked reset all lines");
        nextStep(2, 0.6);
        break;
    }
    case 2: { // verify reset; hide selected lines 2..4
        P(lineVis(1) && lineVis(3) && lineVis(5) && lineVis(7),
          "reset shows all lines again");
        selectLines(2, 4);
        P(invokeCmd("Hide selected or hide all lines"), "invoked Hide selected lines");
        nextStep(3, 0.6);
        break;
    }
    case 3: { // verify interior hide; reset; copy-selected-as-sequence + run all
        P(!lineVis(3) && lineVis(2) && lineVis(4),
          "hide-selected hides the interior line (upstream semantics)");
        sci(SCI_GOTOPOS, 0);
        invokeCmd("Show selected or reset all lines");
        selectLines(7, 7); // the "-:^:alpha" line
        P(invokeCmd("Copy selected as sequence"), "invoked Copy selected as sequence");
        sci(SCI_GOTOPOS, 0);
        P(invokeCmd("Hide/Show sequence run all steps"), "invoked sequence run all steps");
        nextStep(4, 0.6);
        break;
    }
    case 4: { // verify replay; copy visible
        bool hid = !lineVis(1) && !lineVis(3) && !lineVis(5) && !lineVis(7);
        bool vis = lineVis(0) && lineVis(2) && lineVis(4) && lineVis(6);
        P(hid && vis, "sequence replay hides the alpha lines");
        sci(SCI_SETSEL, 0, (intptr_t)sci(SCI_GETLENGTH));
        P(invokeCmd("Copy visible selection"), "invoked Copy visible selection");
        nextStep(5, 0.6);
        break;
    }
    case 5: { // verify clipboard; delete hidden
        NSString *clip =
            [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString] ?: @"";
        const char *want = "header\nbeta two\ngamma four\ndelta six\n";
        fprintf(g_log, "  clip: '%s'\n", clip.UTF8String);
        P(strcmp(clip.UTF8String, want) == 0, "copied visible selection text matches");
        sci(SCI_SETSEL, 0, (intptr_t)sci(SCI_GETLENGTH));
        P(invokeCmd("Delete hidden selection"), "invoked Delete hidden selection");
        nextStep(6, 0.6);
        break;
    }
    case 6: { // verify delete; paste sequence
        std::string t = curText();
        fprintf(g_log, "  text after delete: '%s'\n", t.c_str());
        P(t == "header\nbeta two\ngamma four\ndelta six\n",
          "delete-hidden removed exactly the hidden lines");
        sci(SCI_GOTOPOS, (uintptr_t)sci(SCI_GETLENGTH));
        P(invokeCmd("Paste Hide/Show sequence"), "invoked Paste sequence");
        nextStep(7, 0.6);
        break;
    }
    case 7: { // verify paste; open panel
        std::string t = curText();
        P(t.find("-:^:alpha") != std::string::npos,
          "pasted sequence appears in the document");
        P(invokeCmd("Sequence Box"), "invoked Sequence Box");
        nextStep(8, 0.9);
        break;
    }
    case 8: { // verify panel content; toggle a config check
        NSTextView *tv = findSequenceTextView();
        P(tv != nil, "Sequence Box panel shows the recorded sequence");
        NSMenuItem *chk = findPluginCmd(@"Search Case sensitive");
        P(chk != nil, "found Search Case sensitive menu item");
        NSInteger before = chk ? chk.state : -1;
        invokeCmd("Search Case sensitive");
        NSMenuItem *chk2 = findPluginCmd(@"Search Case sensitive");
        NSInteger after = chk2 ? chk2.state : -1;
        fprintf(g_log, "  check state before=%ld after=%ld\n", (long)before, (long)after);
        P(before != after && after >= 0, "Search Case sensitive checkmark toggled");
        invokeCmd("Search Case sensitive"); // restore
        nextStep(9, 0.4);
        break;
    }
    case 9: { // cleanup: restore clipboard, close fixture (keeper remains)
        if (g_savedClipboard) setClip(g_savedClipboard);
        else [[NSPasteboard generalPasteboard] clearContents];
        sci(SCI_SETSAVEPOINT);
        npp(NPPM_MENUCOMMAND, 0, 41003 /*IDM_FILE_CLOSE*/);
        nextStep(10, 0.6);
        break;
    }
    case 10: {
        fprintf(g_log, "RESULT: %s\n", g_fail == 0 ? "ALL PASS" : "FAILURES");
        fclose(g_log);
        g_log = nullptr;
        touch(DIR_ "/tv-probe-done");
        break;
    }
    }
}

static void noop(void) {}
static FuncItem g_items[1];

NPP_EXPORT void setInfo(struct NppData d) { g_npp = d; }
NPP_EXPORT const char *getName(void) { return "TvProbe"; }
NPP_EXPORT FuncItem *getFuncsArray(int *count) {
    strncpy(g_items[0]._itemName, "TvProbe noop", sizeof(g_items[0]._itemName) - 1);
    g_items[0]._pFunc = noop;
    *count = 1;
    return g_items;
}
NPP_EXPORT void beNotified(SCNotification *n) {
    if (n && n->nmhdr.code == NPPN_READY) {
        mkdir(DIR_, 0755);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ runStep(0); });
    }
}
NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) { return 1; }
