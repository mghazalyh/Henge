# Direct on-device workshop (experimental)
The main tab now opens a native OpenCode Go workshop. Henge macOS is optional. Enter the API key in the SecureField; it remains in process memory. The Go endpoint and DeepSeek V4.1 Flash are fixed; the agent stops subsequent calls if billing is not Go at zero extra cost.

Enable JIT, import a trusted ARM64 macOS toolchain folder (bin/ with real executables, plus required dylibs and SDKs), and submit a prompt. The agent writes source files, runs imported binaries with explicit arguments in fresh loader namespaces, captures logs/exit codes, retries, and packages an existing thin arm64 iPhoneOS .app to Shared/Workshop/*.ipa. No shell or subprocesses in direct mode yet: separate compiler and linker invocations are required. The original VM path remains optional.

The translation layer is in-process, not a security sandbox. Only import trusted toolchains and work on trusted projects. Images are not unloaded; the existing finite namespace and JIT memory budgets require restarting the app when exhausted. Swift/Objective-C runtime isolation, child processes, compiler-driver compatibility, toolchain preparation/distribution, device testing and the 8 GB target remain unresolved. The CI test uses small Mach-O programs on a Mac runner, not an iPhone. The archive test checks ZIP structure, not device installability. No Apple SDK is distributed.

## Preparing your own initial C toolchain

On your Mac or optional Henge macOS guest with Xcode installed, run `bash tools/prepare_workshop_toolchain.sh ~/Desktop/Toolchain` and privately transfer that folder into Files. Import it from Workshop. This copies Clang, the linker, toolchain resources, and your local iPhoneOS SDK. It is a candidate toolchain, not proven compatible on the phone; Swift, Rust, Python, CMake and Make need further integration. Do not publish your Apple SDK or Xcode binaries.
