# Verification beyond IPA packaging

The verify-foundry workflow runs the original translation/JIT glue and exception tests on ARM64 macOS. These are genuine runtime tests but are NOT physical iOS tests.

The live-go job compiles the same GoAPI.swift used by the iPhone and runs two real requests. Set the repository Actions secret OPENCODE_GO_API_KEY (never commit it); disable paid extra usage in OpenCode Console before testing. The job explicitly fails if no key is present. It checks exact model, Go billing, zero additional cost, actual function-call arguments, and a randomly generated local file result returned in the next message.

On a real iPhone/iPad, sideload the new IPA, enable JIT, import the private Toolchain and enter the key. Tap Verify on this iPhone in the OpenCode Go tab. The test uses a unique Projects/GoSmoke folder, runs clang, reproduces a compiler error, repairs it inside a live function call, builds and executes the corrected C program, validates the returned result, then builds a minimal UIKit IPA and exports it to Shared. A text evidence report is written to Shared. The app does not upload it. The fixture is not a substitute for a user-generated project, and the test does not sign or install the resulting IPA.

A GitHub-hosted runner cannot attest to the user's iPhone JIT permissions, imported private toolchain or signed app launch. A self-hosted Mac with a connected iPhone can orchestrate a separate device test, but requires actual hardware, signing/pairing and a supported JIT session. Do not report the macOS translation test as physical iPhone execution.
