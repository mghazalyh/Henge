/* Mac apps without macOS (experimental): the translation layer (../../../tl) as the Swift side sees it. */
#ifndef HENGE_TL_H
#define HENGE_TL_H

#include <stddef.h>
#include <stdint.h>

/* Copies what a .dmg holds at its top level into dir: every .app folder, and every lone Mach-O program. Returns how
   many it copied (0 if the image holds neither), or -1 with a reason in err. */
int henge_tl_import_dmg(const char *dmg, const char *dir, char *err, size_t errlen);
/* The same for a .zip (its .app folders at any depth, and lone programs at its top) and a flat .pkg installer (the
   .app folders and the programs in bin folders its payloads install). Same results. */
int henge_tl_import_zip(const char *zip, const char *dir, char *err, size_t errlen);
int henge_tl_import_pkg(const char *pkg, const char *dir, char *err, size_t errlen);

/* What an app or program is. kind: what its code needs, worst first (an app linking AppKit is HENGE_TL_APPKIT even
   if it also links Foundation). 0, or -1 with a reason in err. */
enum HengeTlKind {
    HENGE_TL_PROGRAM,   /* a command-line program: libSystem, Foundation, Swift and the like, all on iOS */
    HENGE_TL_SWIFTUI,   /* a SwiftUI app without AppKit's own calls */
    HENGE_TL_CATALYST,  /* a Mac Catalyst app (UIKit) */
    HENGE_TL_APPKIT,    /* an AppKit app: needs an AppKit, which iOS lacks */
    HENGE_TL_INTEL,     /* no arm64 code at all */
};
typedef struct HengeTlInfo {
    char name[256], identifier[256], min_macos[32];
    char executable[1024]; /* the Mach-O to run */
    int arm64, x86_64, kind;
    int libraries;         /* how many libraries it links */
} HengeTlInfo;
int henge_tl_info(const char *path, HengeTlInfo *info, char *err, size_t errlen);

/* Runs a program's main on a thread of its own, in this process, through Henge's own loader, its standard output
   and error going to the file out_path. Needs JIT on, and no Mac started in this launch (the loader takes the far
   end of the JIT region and remaps part of it). Returns main's result (or the code it passed to exit), or -1 with a
   reason in err if it could not be loaded. Blocks until it returns. */
int henge_tl_run(const char *path, const char *out_path, char *err, size_t errlen);
/* A Mac app ran in this launch: no Mac can start, and no other program run, until Henge is opened again. */
int henge_tl_used(void);
int henge_tl_ran_program(void);

/* ---- a command-line program in a terminal (experimental; henge-tl-term.c), one per launch, no Mac after it ---- */
typedef void (*HengeTlTermOutput)(const char *bytes, size_t len); /* what it draws; on a thread of its own */
typedef void (*HengeTlTermOpen)(const char *url);                 /* a web page it wants opened */
typedef void (*HengeTlTermExit)(int code);
/* Loads and starts path with args (NULL-terminated, without the program's name), env ("NAME=value", NULL-terminated,
   set in this process) and dir as the current folder, in a terminal of cols by rows. 0 once it runs, or -1 with a
   reason in err. */
int henge_tl_term_start(const char *path, const char *const *args, const char *const *env, const char *dir, int cols, int rows,
                        HengeTlTermOutput output, HengeTlTermOpen open_url, HengeTlTermExit ended, char *err, size_t errlen);
void henge_tl_term_write(const char *bytes, size_t len);
void henge_tl_term_resize(int cols, int rows);
/* Initialize the same translation host for native coding agents, without a terminal. Seed is loaded, not executed. */
int henge_tl_tools_start(const char *seed, char *err, size_t errlen);
/* Runs a compiler or linker (a Mac command-line program) in the app beside the terminal's program, once that is
   loaded: its exit code, -1 when it could not be loaded. Again and again, one at a time. */
typedef void (*HengeTlToolOutput)(void *context, const char *bytes, size_t len);
int henge_tl_tool_run(const char *path, int argc, const char *const *argv, const char *const *env, const char *cwd,
                      HengeTlToolOutput output, void *context);
/* Where tools are found by name (ended by NULL), and how many compilers may run at once. After henge_tl_term_start. */
void tl_tool_main_executor(void *identity, void *witness);
void tl_tool_main_job(void *job);
int tl_tool_on_main(void); /* this thread runs a tool's main actor */
void tl_tool_off_main(void); /* says once that @MainActor code ran elsewhere */
long tl_tool_stream_read(char *p, size_t n); /* from the calling tool's input */
int tl_tool_std(int n, const void *caller); /* the descriptor 0-2 of the tool caller is in; -1 its output callback, -2 no tool */
void tl_tool_print(const char *bytes, size_t len); /* tl_loader.h */
void henge_tl_tool_setup(const char *const *folders, int copies, const char *const *env);
/* Runs the program at path from its function entry until it ends (a game without its window); a later call loads a
   newer build in its place. argv0: where it believes to be. env: variables over the app's. While it runs no tool does. */
int henge_tl_program_run(const char *path, const char *argv0, const char *entry, const char *const *env, HengeTlToolOutput output, void *context);
/* Makes the running program end; the running tools that henge_tl_tool_run started in this folder, and theirs. */
void henge_tl_program_stop(void);
void henge_tl_tool_stop(const char *cwd);
/* Whether Henge is in the background: said with the exception that ended a program. */
void henge_tl_tool_away(int away);

/* ---- Mac apps with windows (experimental; henge-tl-app.m): an AppKit app runs on the main thread against Henge's
   AppKit, one per launch, and no Mac can start after it. ---- */
/* The screen the app sees, in points, and its scale. Before henge_tl_app_load. */
void henge_tl_app_set_screen(double width, double height, double scale);
/* Called on the main thread whenever a window appears, goes, or changes. */
void henge_tl_app_on_change(void (*callback)(void));
/* Loads the app (any thread; it takes a while for a big one). 0, or -1 with a reason in err. */
int henge_tl_app_load(const char *app_path, char *err, size_t errlen);
/* Runs the app's main on the calling thread, which must be the main thread; returns when the app quits. */
int henge_tl_app_run(void);
/* The same, entered from a run-loop timer on the main thread shortly (see henge-tl-app.m); finished gets main's result. */
void henge_tl_app_run_soon(void (*finished)(int));
/* The app's windows on screen, back to front: count, the layer to show (a CALayer *), and the frame in screen points
   (origin at the bottom left, as the app sees it). */
int henge_tl_app_window_count(void);
void *henge_tl_app_window_layer(int index);
int henge_tl_app_window_frame(int index, double *x, double *y, double *w, double *h);
double henge_tl_app_screen_height(void);
/* Input in screen points, origin at the bottom left. type is AppKit's NSEventType (1 left down, 2 left up, 5 moved,
   6 left dragged, 3/4 right down/up); phase is NSEventPhase; flags AppKit's modifier flags. */
void henge_tl_app_mouse(int type, double x, double y, int clicks, unsigned long flags);
void henge_tl_app_scroll(double x, double y, double dx, double dy, int phase);
void henge_tl_app_key(int down, unsigned short keycode, const char *chars, unsigned long flags);
/* The app's menu bar menus, for the screen's menu button (a Mac app's menu bar has no place on iOS): a retained
   NSArray of items, each a dictionary with "title", "enabled", "state" (1 on, -1 mixed), "separator", "path" (the
   item's indices from the menu bar down, for henge_tl_app_menu_choose) and, for a submenu, "children". The menus are
   brought up to date (enabled items, menus an app fills as they open) as AppKit does before showing them. NULL
   without a menu bar. Main thread. */
const void *henge_tl_app_main_menu(void);
/* Chooses the item at a path from henge_tl_app_main_menu: its action is sent, as AppKit does. Main thread. */
void henge_tl_app_menu_choose(const int *path, int depth);

#endif
