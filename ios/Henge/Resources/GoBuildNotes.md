# Building things inside Henge — what works and what doesn't

Everything we learned building BCD, MoltenVK, Mesa, m4/bison and llvm-mingw on the phone.
Read this before starting any new build. The settings are in `henge-build-env.sh` next to this file;
load them with `. henge-build-env.sh` at the top of a build script. Python build scripts can
`import henge_env; henge_env.apply()` instead (same settings, plus `henge_env.make([...])`).

## The big rules
- Henge runs every tool inside the app. There is no fork, and **a tool can't start another tool**
  (posix_spawn fails inside compiled tools). Anything that "calls a helper" needs a workaround.
- The app has a 1.5 GB area for program code that **only empties when Henge restarts**. When it fills,
  tools fail with exit code 127 (llvm-ar and llvm-objcopy show this first). Restart Henge, then carry on.
- Keep Henge **in the foreground** during long builds, or the graphics side gets lost.
- **Never run programs that configure builds and runs** (test programs). They crash Henge.
- Use one job only (`JOBS=1`, `make -j1`).
- Don't use paths with spaces for builds (FFmpeg and others break). Use a space-free HOME/build folder.

## Shells
- Run scripts as `nbash script.sh` (`Toolchain/bin-next/nbash`). A script started by its path goes to the
  built-in shell, which has more bugs.
- Bugs in both shells, so avoid them:
  - `shift N` is wrong in the built-in bash (use `shift` N times).
  - Empty arrays turn into one empty word. `<(...)` doesn't work. `for ((...))` doesn't work.
  - Quotes inside a `#` comment within `NAME=( ... )` break parsing.
  - `set -e` plus a last line of `A && B` exits the script when A fails.
  - Plain variables are passed to child programs as if exported.
  - `break 2` only leaves one loop.
  - nbash ignores `-n`. There is no `getconf`.

## autotools (./configure && make)
- make: only `Toolchain/bin-next/gnumake`, by full path, with `SHELL=<nbash>` on its command line
  (`henge_make` in the env file does this). `bin-next/make` crashes Henge.
- configure: `CONFIG_SHELL=nbash`, `cross_compiling=yes` and the "don't test" answers in the env file, so it
  runs no test programs. Also `--disable-nls --disable-dependency-tracking`, `CC=cc`, and
  `CFLAGS=-I Toolchain/stub-include`. Proven by `Shared/bt2.sh` (m4, flex, bison).
- Set GREP/EGREP/FGREP/SED/AWK (done by the env file).
- install: `ac_cv_path_install="bin-next/install -c"`, `MKDIR_P="mkdir -p"` (install-sh hangs), and
  `make install INSTALL=<bin-next/install>`.
- libtool `break 2` bug: move the old `libX.la` aside before relinking.
- bison/m4 from `Toolchain/opt` need `BISON_PKGDATADIR`, `M4` and `HENGE_TOOL_GNULIB_SPAWN=1` (env file).
- Running configure has crashed Henge before. Ask before starting a big configure run.
- Starter script: copy `henge-autotools-template.sh`, fill in the 3 lines at the top, and run it with
  `nbash`. `DRY=1` only prints the commands, so you can check them first.

## cmake
- Its downloader crashes Henge: download files first with the Henge download tool.
- `git` and `curl` aren't real programs: use `-DGIT_EXECUTABLE=python3` and write version headers by hand.
- Toolchain file: `Toolchain/henge.cmake`. Worked example: `Shared/mvk-*.sh` (MoltenVK).

## meson
- Run as `python3 -m mesonbuild.mesonmain` with `PYTHONPATH=Documents/toolchains/mesa-pytools/site`.
- Cross file with full paths and `needs_exe_wrapper = true`; `strip` is a no-op.
  Example: `Shared/mesa-henge-ios-arm64.cross`.

## Windows cross-compiler (llvm-mingw)
- Works from `bcd-fork/toolchains/llvm-mingw-20260421-ucrt-macos-universal`.
- Get it with the Henge download tool and unpack with python `lzma` + `tarfile`.
- windres can't start the preprocessor: run `clang -E -xc -DRC_INVOKED` first, then windres with
  `--no-preprocess`. `Shared/henge-windres.py` does both.

## Archives (ar)
- `ar` is a stand-in: only `ar rcs new.a files...` works. No `d`, `x` or `t`.
- Check or rebuild archives with `Shared/archeck.py` and `Shared/ws-pack.py`.

## Python
- After many python starts, imports of built-in modules fail (`ImportError ... PyInit_`).
  Test with `python3 -I -c "import _struct,math,zlib"`; if it fails, restart Henge.
  Don't write python scripts that start python over and over.
- No `pyexpat`/`plistlib`, no `os.fork`.

## Things the phone can't do (skip checks that need them)
- C++ exceptions can't be caught in programs run inside Henge.
- The `TZ` time zone setting is ignored.
- No `otool`, no `zip` (use `ditto`), `dsymutil` is a stand-in.
- Weak undefined symbols are not NULL.
- swiftc runs out of memory on very big files. A Swift trap kills the terminal (`SWIFTC_SOFT_TRAPS=1`).
- Starting a MoltenVK program a second time in one session crashes.
- Toolkit's `clang.cfg` adds the CoreFoundation and Security frameworks.
- Anything that reserves huge memory windows (BCD step 326, the WoW window guard check) crashes Henge.

## BCD-specific
`Shared/bcd-build` skips 5 phone-impossible steps by name in Henge (307, 320, 326, 333, 383) and lists them
at the end. `HENGE_RUN_ALL=1` runs them anyway — never do that for 326.

## FEX iPhone libraries (bcd step 438) - found 2026-11-29

- Setup: `Shared/fex-ios-configure.sh` (cmake with `henge.cmake`, `-DCMAKE_DISABLE_FIND_PACKAGE_Git=ON`).
- git is not a real program here, so FEX writes a broken `generated/git_version.h` ("0xUn, 0xkn...").
  Pass `-DOVERRIDE_HASH=<40 hex digits>` and `-DOVERRIDE_VERSION=<name>`. The real FEX commit id is not
  in the bcd files, so the script uses 40 zeros and the name `FEX-bcd-phone` (a placeholder, not the real id).
- Compile: `Shared/fex-ios-build.sh` (one job, `-k 0`, safe to rerun; ninja carries on where it stopped).
  Read `bcd-fork/fex-build.log` for the result: the script's own exit code is not enough.
- `ar`/`ranlib` (libtool + `lib/libLTO.dylib`) are the first tools to fail (127) when Henge's code region
  is nearly full, while clang still works. A long compile can therefore finish every object and then fail
  only at the "Linking ... static library" lines. Restart Henge and rerun: only the packing is left.

## cmake cross builds for Windows (FEX xtajit DLLs, bcd steps 442/445)

- The Henge shell sets `CMAKE_TOOLCHAIN_FILE` (iOS) and `CMAKE_GENERATOR=Ninja`.
  cmake's inner test projects read the toolchain file from the environment, so
  `export CMAKE_TOOLCHAIN_FILE=<your file>` as well as passing `-D`.
- cmake cannot start `#!/bin/sh` wrapper scripts (the `<triple>-clang` names in
  llvm-mingw). Point it at the real binaries (`clang --target=<triple>`,
  `llvm-ar`, `llvm-windres`). See `Shared/fex-mingw-phone.cmake`.
- Use `<triple>-dlltool` (a real binary that takes the machine type from its
  name). Plain `llvm-dlltool` makes a non-EC import library and the arm64ec
  link then fails with undefined ntdll symbols "(EC symbol)".
- There is no `dd`. FEX's post-build step (`dd bs=32 count=1 seek=2
  conv=notrunc if=Source/Windows/wine_builtin.bin of=<dll>`) fails with 127
  after the link has finished. Do it by hand: write the first 32 bytes of
  `wine_builtin.bin` at byte offset 64 of the DLL with python.
- Scripts: `Shared/fex-arm64ec-{prepare,configure,build}.sh`,
  `Shared/fex-ec-restore.sh`, `Shared/fex-wow64-{prepare,configure,build}.sh`.

## LLVM 15.0.7 for iOS (bcd steps 447-449), built on the phone 2026-11-29
- Source: official llvm-15.0.7.src.tar.xz + cmake-15.0.7.src.tar.xz (no git), placed at
  bcd-fork/toolchains/llvm-project/{llvm,cmake}. The step's two sed edits applied by hand (.orig backups).
- config.guess runs but returns nonsense (no real uname): pass -DLLVM_HOST_TRIPLE and
  -DLLVM_DEFAULT_TARGET_TRIPLE (arm64-apple-darwin for stage 1, arm64-apple-ios17.0 for stage 2).
- Stage 1 (llvm-tblgen): henge.cmake plus -DCMAKE_CROSSCOMPILING=OFF, so no nested native build. 238 steps.
  The built llvm-tblgen runs fine from ninja.
- Stage 2: henge.cmake, -DLLVM_TABLEGEN=<stage1>/bin/llvm-tblgen. 1,794 steps at -j1, about 2 hours, 76 .a files.
- Code region: the whole build added only ~330 MB (clang twice, libtool, llvm-tblgen); growth is per
  distinct program, but each python3 start still adds ~6 MB.
- Scripts: Shared/llvm-ios-stage{1,2}-{configure,build}.sh

## Madeira Dock host (bcd step 455), built by hand 2026-11-29
- `build/madeira-dock/build.sh` needs `mktemp -d`, `git rev-parse` and `shasum`; do its steps by hand instead.
- Run each `tools/patch-dock-*.py` from the step in order, then compile from the shell:
  `$M/x86_64-w64-mingw32-clang -std=c11 -O2 -Wall -Wextra -Werror -Wno-cast-function-type -static -Wl,--strip-all -Wl,--no-insert-timestamp -o dockhost.exe madeira-dock/src/*.c -ladvapi32`
  (M = the llvm-mingw bin folder). Copy `dockhost.exe` and `dock-notices.txt` to `app/Madeira/arm64ec-windows/`.
- Python check scripts that compile a test program themselves (`check-dock-user-args.py`, `check-dock-ceg-scm-restart.py`)
  end in `FileNotFoundError` from `posix_spawnp`: Python cannot start the `#!` compiler wrapper. Not a source fault.
- Checks that re-apply a patch to a copy of the tree report FAIL once the tree is already patched (no git to restore a clean copy).
- Steps 451 and 453 need Apple's Metal compiler (xcrun metal): not possible on the phone. The three shader headers
  (`air_msad.h air_samplepos.h air_tessellation.h`) must come from a Mac for the DXMT build (592).

## bcd steps 556-587 (2026-11-29)
- 556 left out (suspected hang, unproven). Checks that fail on the phone: 561 (no IOSurface/IOSurface.h), 566 (Swift harness cannot run),
  570 (the openssl stand-in has no genrsa); 558 one present-fx sub-test, cause unknown. A failing check stops the bcd-build batch:
  rerun with --from <next step>.
- 574-586 skipped: i386-farm-only patches, git needed, the wine-i386 cache is already here. Consequence: wine/dlls/kernelbase/file.c
  (overlapped poll, only with MADEIRA_OVERLAPPED_SYSTEM_APC set) and wine/dlls/winegstreamer/wm_reader.c (wmreader-compressed-streams-v1)
  stay patched; the official build reverts them (step 586, git checkout) before later arm64ec builds.
- 587 (d3d9-dxmt.dll): run Shared/build-d3d9-x64-dll.henge.sh with nbash from bcd-fork (one compile at a time, D3D9X64_RESUME=1 after a
  127 stop, version string "unknown" because there is no git, no Metal shaders from the tree).
- command -v finds T/bin/devtools.py for xcrun, git, xxd, diff, cmp, sort, tr, awk, grep: "command -v xcrun" succeeding does not mean
  xcrun works. Force such blocks off in copies.
- cat -n does not work in the Henge shell: use awk '{print NR": "$0}'.

## bcd steps 588-605 (2026-11-29)
- The i386 farm app/Madeira/i386-windows has no Wine DLLs, so the i386 DLL steps were built with NO_SHIP=1 (built, not installed).
- 588 d3d8to9: Shared/build-d3d8to9-dll.henge.sh; built, not shipped, not run.
- 589 cnc-ddraw: Shared/build-cnc-ddraw-dll.henge.sh (MINGW=<llvm-mingw bin> CNCDDRAW_NO_SHIP=1, nbash, from bcd-fork). One compile at a
  time, windres through Shared/henge-windres.py, sources checked with Shared/sha256sums-check.py DIR [SKIPDIR...]. 36 files, all checks ok.
- 590 bcd-smoke: Shared/bcd-smoke-build.henge.sh. d3d9 (i386) and d3d11 (x64) test exes built and installed.
- 591 BCD Host: Shared/bcd-host-build.henge.sh. bcdhost.exe 24064 bytes, x64 GUI, relocatable, installed into arm64ec-windows.
  shasum is not a real file: the copy prints the hash with python hashlib.
- 592 blocked (needs the step-453 headers); 593 (libdxmt_combined.a) blocked as well, because build/dxmt-ios/obj does not exist.
- 594-605 checks all pass. The code region went from 1092 to 1436 MB for these 12 python check steps: restart Henge every ~12 check
  steps when it starts above ~1000 MB.

## bcd checks 629-647 (2026-11-29)
- 629 (check-reloc-walk): its test program dies on a signal on purpose (`ro < 0`). That took Henge down (SIGBUS).
  bcd-build now names it in the fault-skip list, so it is compiled but not run. It is reported as FAIL, which is expected.
- 630-646 pass.
- 647 (check-ilonly-machine): one sub-check fails only because there is no real git (`git ls-files` returns nothing).
  A grep by hand shows only build/wineserver/mapping_ios.c sets the flag, which is what the check expects. Treat this as an environment limit.
- Any check that uses `git ls-files` will act the same way on the phone.
- 648-652 pass. 653 (Dock game end): 6 FAILs show "None" because its Swift part is compiled but not run (same as 620). Not a real failure.
- Memory reached 995 MB after 648-653; restart before 654.
- 654-656, 658 pass. 657 and 659: FAILs show "None" because the program was compiled but not run (Swift / rules). Expected.
- 660 (check-x87-int64-diag): source checks and the math round-trip pass. The "pair" run maps memory at a fixed
  address (HOSTAREA 0x20000000000 = 2 TB on arm64). iPhone apps have a much smaller address space, so mach_vm_allocate
  fails, the program prints "alloc-failed", and the check crashes parsing it (ValueError). Phone limit; carry on with --from 661.
  Any check that maps memory at fixed high addresses (WIN 0x15000000000 etc.) will hit the same limit.

## llvm-readobj returns 127 (code region full) — 2026-11-30
- libLLVM tools (llvm-readobj, llvm-objcopy, Toolchain/opt lld-link) can return 127 once Henge's code region is full. llvm-objdump, clang, ld.lld from the llvm-mingw bin still run.
- For bcd check scripts that call llvm-readobj: `python3 -I Shared/readobj_shim.py <check.py> [args]`. It answers --file-headers and --coff-exports in Python (plus `llvm-objdump -f`) and runs child `python3 x.py` in-process.

## DELAYIMPORTS undelay edits are not picked up by phone make
- tools/build-wine-extra-dlls.sh edits dlls/*/Makefile.in to fold DELAYIMPORTS into IMPORTS, but nbash make does not regenerate the Makefile, so DLLs still link with -Wl,-delayload. Check 810 (check-wine-media-dlls.py) then fails for wmvcore/winegstreamer.
- Fix: copy the winegcc link line from wine/build-arm64ec.build.log, drop the `-Wl,-delayload,X.dll` flags, relink by hand (run from wine/build-arm64ec), copy to app/Madeira/arm64ec-windows. Old files kept in bcd-fork/delayed-media-dll-backup/.

## ICU host build (bcd step 815, 2026-11-30)
- Configure ICU as a *native* build (no --build/--host). With both set, ICU stops with
  "Cross compiling but no --with-cross-build". Native configure's test programs run fine.
- ICU 78 needs C++17: edit host/icudefs.mk CXXFLAGS to add -std=c++17 (backup icudefs.mk.orig).
- Configure finds no ar, so it writes AR = false. Pass on the make line:
  AR=<llvm-mingw>/bin/llvm-ar ARFLAGS=rcs RANLIB=:
- Build only the needed dirs, one by one: stubdata common i18n tools/toolutil tools/icupkg
- Building subdirs one by one skips the top-level step that makes host/lib and host/bin: mkdir -p them first.
- Building host subdirs one by one skips the top-level `config/icucross.mk`, so the cross configure fails with "icucross.mk not found". Fix: `gnumake SHELL=nbash -C host config/icucross.mk config/icucross.inc` (it only runs echo).

## bcd checks that target macOS (seen at 831-835, 2026-11-30)
- Checks that compile with `-target arm64-apple-macos13` fail with `-Wincompatible-sysroot`. Add `+-Wno-incompatible-sysroot`
  to CCC_OVERRIDE_OPTIONS, but KEEP bcd-build's sanitizer-dropping edits, or ASan checks fail to link (no asan dylib):
  `export CCC_OVERRIDE_OPTIONS='# s/^-fsanitize=.*$/-fno-sanitize=all/ s/^-f(no-)?sanitize-recover=.*$/-fno-sanitize=all/ +-Wno-incompatible-sysroot'`
- There is no otool. Checks that run `xcrun otool -tvV` work through a python wrapper that maps it to
  `llvm-objdump --macho -d --no-show-raw-insn --mattr=+lse,+v8.4a` (plain llvm-objdump shows LSE swaps as .long).
  Henge can't start shell-script shims, so it must be python (patch subprocess.run, then runpy the check).

## bcd 847-857 on the phone (2026-11-30)
- 847/849 (VC++ runtime fetch): curl cannot write /tmp/vcr.exe ("Operation not permitted") and there is no cabextract/msitools, so the Microsoft download fails. It only warns (exit 0); the DLLs already in app/Madeira/x86_64-vcruntime stay as they were (not refreshed). 849 falls back to its synthetic package.
- 856: stops early because the public repo lacks tools/fetch-vcruntime.md (not a phone problem).
- 857 (check-steam-session-jobs.py): builds AND runs a Swift program with swiftc, without --require-swift, so bcd-build's NO_SWIFT does not skip it. swiftc's frontend exits 127 with no message in Henge, and Henge does not run Swift check programs anyway. Skip it: continue with --from 858.

## bcd 858-914 on the phone (2026-11-30)
- Swift steps not run (swiftc exits 127): 858 859 861 864 865 873 874 889 891 892 893 894 895. Skip regex in the session notes.
- 869 compiled, test program cannot run in Henge: not really checked. 884 printed no PASS line.
- 897 warnings: i386-windows farm has 12 files (expects 662+), arm64ec opengl32-optin.dll delay-imports glu32.dll which the farm lacks.
- 898 needs rustup/cargo (StikJIT pairing, build/rppairing-ios). No Rust on the phone; no skip switch.
- 899 fails: libntdll_unix.a / libwin32u_unix.a lack the OpenGL symbols (_opengl32_unix_call_funcs, _winios_OpenGLInit). Archive sizes print nonsense (312 GB) - phone ar stand-in may be involved; not looked into.
- 901 would fail: libdxmt_combined.a and libmadeira_rppairing.a missing.
- 904/905 need xcrun swift + xcodebuild: the app itself cannot be built on the phone. 905-913 (archive, IPA, sign, upload) need a Mac or the GitHub runner.
- CORRECTION (2026-11-30): swiftc/swift-frontend exit 127 only because the code region was full after many compiles (clang still starts, Swift is much bigger). Right after a Henge restart, `swiftc -c` and `swiftc file.swift -o prog` both work (Swift 6.4). Do Swift work FIRST after a restart. Running Swift programs inside Henge is still not done.
- 2026-11-30 later: a swiftc-built test program also RAN inside Henge (exit 0). So the skipped Swift bcd checks are worth retrying first thing after a restart.
- 2026-11-30 RESULT: all skipped Swift bcd steps PASS on the phone right after a restart: 857 858 859 861 864 865 873 874 889 891 893 894 895. 892 passes 255 checks; its 1 failure is a doc check (docs/STEAM_DESKTOP.md is missing from the public repo, same as 856). Only 869 left (deliberate-crash C test, unsafe).
  Recipe: HENGE_SWIFT_CHECKS=1 and an xcrun stand-in first on PATH (Python's shutil.which can't see Henge's built-in xcrun):
    xcrunbin/xcrun = `#!/bin/sh` + `exec python3 -I $HENGE_TOOLCHAIN/bin/devtools.py xcrun "$@"`
- bcd-build says Henge HAS an xcodebuild (builds only; no archive, simulator or CocoaPods). 904 may be worth a try; archive/IPA steps still need a Mac or the runner.

## bcd 904 + Henge xcodebuild (2026-11-30)
- Step 904 passes on the phone (rewrites StikJIT .swiftinterface module selectors). Log: bcd-fork/build/step-904.log.
- `xcodebuild` on app/Madeira.xcodeproj exits 65 before compiling: it rejects all 20 .a libs
  ("only system frameworks and .a libraries of the project can be linked here") because it ignores
  LIBRARY_SEARCH_PATHS (FEX/build-ios/...). Also: Madeira/compat missing; build scripts (Bundle Wine Mono,
  Embed StikJIT, Sign bundled dylibs), JITHelper/MemoryHost targets and extensions are not done.
- Still missing for a full link: libdxmt_combined.a (898), libmadeira_rppairing.a (899), Madeira/compat (901).
- Next try: hand-written app/henge-project.json listing the libs by path, then `build`, right after a Henge restart
  (big Swift compile may hit the code-region limit = exit 127).

## 2026-11-30: Madeira app built with the Henge build tool (bcd-fork/henge-project.json)
- All C, ObjC and C++ files compile. MemoryHostTest.m needed `#import <mach/mach_time.h>` (added; .orig backup).
- The crash: all 358 Swift files are compiled in ONE swift-frontend run. It used about 6.5 GB, and iOS killed Henge for memory.
- Next: compile the Swift files in small batches by hand, right after a restart.
- The link will still need libdxmt_combined.a (898), libmadeira_rppairing.a (899) and Madeira/compat (901).

## Madeira Swift compile on the phone (2026-11-30)
- Do not compile all Swift in one swift-frontend job (about 6.5 GB, iOS kills Henge). Use bcd-fork/build/phone-tools/swrun.sh START COUNT (batches of 10 or fewer; it calls swbatch.py, which needs the in-process macro plugin flags).
- ConfigCatalog.generated.swift (a 1019-item array literal) alone used about 6.5 GB. The phone build uses bcd-fork/build/phone-src/ConfigCatalog.generated.swift instead: same items, added one append() at a time. The real source is unchanged.
- Result: all 357 .o files are in bcd-fork/build/swiftobj/ with no errors (41 distinct warnings).
- The link is still blocked: libdxmt_combined.a (step 898), libmadeira_rppairing.a (899) and Madeira/compat (901) are missing; asset catalogs are unsupported, and steps 905–913 need a Mac or the runner.

## Link inputs done on the phone (2026-11-30)
- Correct step numbers: 898 = libmadeira_rppairing.a (Rust), 899 = libdxmt_combined.a, 901 = "all 16 linked archives exist" check. Earlier lines that say 898/899/901 = dxmt/rppairing/compat are wrong.
- libdxmt_combined.a and app/Madeira/compat are now built.
- libmadeira_rppairing.a is now built on the phone WITHOUT cargo: one hand-made rustc script per crate (120 crates, one at a time), then a final staticlib with lto=fat, merged with ring's C/asm objects using Toolchain/bin/libtool -static (real cctools; works for merging .a files, unlike the ar stand-in). Scripts: dl-rust (crates, toolchain, out/). Stub kept as libmadeira_rppairing.a.stub-bak.
- Rust gotchas: expand Cargo feature lists by hand (plist needed its implied features); externs must use the dependency's lib name (e.g. uuid md5).
- legal/LICENSES-rppairing-crates.txt already matches the crate list; no regeneration needed.
- Step 901 now passes: all 16 linked archives present (bcd-fork/build/step-901.log).

## Madeira app linked + bundled by hand (2026-11-30)
- Henge xcodebuild ignores LIBRARY_SEARCH_PATHS and rejects the .a files, so link with Toolchain/bin/clang++ directly:
  -target arm64-apple-ios18.0, -isysroot sdk/iPhoneOS.sdk, -filelist (386 .o), -L for each FEX lib dir + app/Madeira + SDK usr/lib/swift + lib/swift/iphoneos,
  libs/frameworks in the Xcode Frameworks-phase order, exported_symbols_list madeira-exports.txt, rpaths @executable_path/Frameworks and /usr/lib/swift, -dead_strip.
- Must add -framework CoreHaptics (BCDPhoneRumble.m / PadOutput.m), it is auto-linked on a Mac.
- Harmless-looking warnings: duplicate _supported_machines_count/_server_start_time/_native_machine (ntdll_unix vs wineserver), CoreAudioTypes/UIUtilities auto-link not found, SwiftUICore "not an allowed client".
- Bundle: Info.plist with $(…) replaced (version 4 / 0.1.3, bundle id unchanged), PkgInfo, resources from the pbxproj Resources phase (includes compat, which henge-project.json lacks).
- No actool on the phone: Assets.xcassets (AppIcon) is not compiled. Not signed, no IPA. Scripts were in the session scratchpad link/ (mk.py, link.sh, bundle.sh).
