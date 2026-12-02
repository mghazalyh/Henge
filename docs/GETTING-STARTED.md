# Getting started with Foundry — OpenCode Go edition

Foundry lets you build and port apps **on your iPhone**, with Claude Code doing most of the work.
You describe what you want ("port this game to iPhone"), Claude writes the code, builds it
right on the phone and fixes the errors. No Mac needed once the toolchain is set up.

This page is for beginners. You do not need to know C, Swift or build systems to start.

---

## 1. What you need

- An iPhone or iPad with an **A14 or M1 chip or newer**, on iOS/iPadOS 17 or later.
- A sideloader: SideStore, AltStore, Feather, FlareStore or similar.
- A way to turn on **JIT**: StikDebug, TrollStore, or Foundry's own helper on iOS 26 or later.
- A Mac with Xcode **once**, to make the toolchain (step 3).
- A Claude account, and the macOS `claude` program from Anthropic's download (not included).
- About **8 GB free** storage for the toolchain and your projects.

## 2. Install Foundry

1. Download `Foundry-0.4.0-101.207-unsigned.ipa` from the Releases page.
2. Install it with your sideloader. If your certificate allows it, add the **increased memory limit** entitlement.
3. Open Foundry, go to Settings and **set up JIT**. The first screen says **JIT on** when it works.
   Do this every time you open Foundry. Without JIT, compilers cannot run.

## 3. Add the toolchain

Foundry needs a folder of compilers (clang, Swift, Python, cmake and more) called the **Toolchain**.
We cannot ship it, because it contains Apple's iPhone SDK. You make your own once:
see **[BUILD-YOUR-TOOLCHAIN.md](BUILD-YOUR-TOOLCHAIN.md)**.

When it is done you will have this inside Foundry's Documents folder (Files app > Foundry):

```
Documents/
  Projects/       your code goes here; Projects/Toolchain holds the compilers
  Shared/         files you want to move in or out (IPAs, zips, logs)
```

## 4. Start the OpenCode Go workshop

Open the first tab, **OpenCode Go**, enter your own Go API key, and optionally save it in the device-only Keychain. The native agent uses DeepSeek V4.1 Flash and the existing Foundry tools directly; no Claude executable or account is required. It can download a public repository, edit files, run shell commands, build, inspect errors, and export an unsigned IPA. Keep the app in the foreground. Continue an interrupted task after reopening using its saved project history. The Go endpoint is fixed; the app stops subsequent requests if the response does not report Go billing with zero additional charge. Disable paid extra usage in Console if you want to prevent overages.

### Original upstream Claude instructions (not needed for this edition)

1. Turn on Settings › **Mac apps without macOS**.
2. Bring in Claude Code: put the macOS arm64 `claude` program file in Files › Foundry › Mac Apps.
   It is Anthropic's program, so it is not included.
3. Open the **Claude** tab and sign in the way it asks.
4. Type what you want in plain words. Examples:
   - "Make a hello world iPhone app and build an IPA into Shared."
   - "Download the source of <open-source game> and port it to iPhone."
   - "This build failed, here is the log, fix it."

Claude reads `Projects/CLAUDE.md` and the build notes before each build. Keep those files:
they are how Claude remembers the phone's quirks between sessions.

## 5. Get your app out

Builds end as an **unsigned IPA** in `Shared/`. Install it with your sideloader.
Foundry never signs or installs apps by itself.

---

## Tips that save hours

| If you see | Do this |
|---|---|
| A tool exits with code **127** | The phone's code memory is full. **Close and reopen Foundry** (and turn JIT on again). This is normal. |
| Foundry closes during a build | Reopen it, tell Claude "Foundry crashed during the build". It will resume from where it stopped. |
| A build hangs in the background | Keep Foundry **on screen** while building. iOS pauses apps in the background. |
| `./configure` crashes or hangs | Never let configure run test programs. Ask Claude to use the recipes in the build notes. |

Rules Claude already follows (good to know):

- **One job at a time.** Use `make -j1`. Parallel builds run out of memory.
- **No spaces** in project folder names.
- Run shell scripts as `nbash script.sh`, not `./script.sh`.
- Use GNU make by its full path: `Projects/Toolchain/bin-next/gnumake`.
- A compiled program cannot start another program on the phone. Shims in `tools/foundry/`
  work around the common cases (for example `henge-windres.py`, `readobj_shim.py`).
- Large downloads: use Foundry's download tool, not `curl` or `git clone` inside a build.

## Where to read more

- [BUILD-NOTES.md](BUILD-NOTES.md): every phone workaround we found, with the reason.
- [BUILD-YOUR-TOOLCHAIN.md](BUILD-YOUR-TOOLCHAIN.md): how to make the Toolchain folder.
- [install.md](install.md): more install detail.
- [mac-apps-terminal.md](mac-apps-terminal.md): how the Claude Code terminal works.
- [../RELEASES.md](../RELEASES.md): what changed in each version.

Have fun, and share your ports.
