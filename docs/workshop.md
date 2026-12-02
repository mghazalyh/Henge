# Independent on-device Workshop

Uses the GPL Henge engine by Leviidev. No code from the closed-source Foundry project is used. This first implementation uses a full local macOS guest, not a lightweight standalone toolchain.

1. Sideload the Henge IPA built by GitHub Actions. Enable JIT and install a supported macOS guest.
2. Open Workshop and prepare the guest worker. In the VM, set up Henge sharing (Details). Install Python 3 and the toolchain you need in the guest. For native iOS apps install a compatible Xcode/iPhoneOS SDK from Apple; for C/C++ use clang, for Rust install Rust, etc. The project does not distribute Apple's SDK or Xcode.
3. In guest Terminal run `python3 ~/Henge/Workshop/workshop.py` and enter your OpenCode Go API key. It is not persisted by the worker.
4. Queue a task from the Workshop tab or the running VM's Details > Workshop. The agent uses local guest shell tools to generate code, compile, read errors, repair and rebuild. Projects persist under ~/WorkshopProjects in the guest. Keep the VM running and the worker open. Only use trusted prompts/repos; the agent can execute shell commands as your guest user. No remote build is used for these projects.
5. If an IPA is required, the worker verifies basic ZIP/plist/Mach-O structure and exports it under Files > Henge > Shared > Workshop > job-... > Application.ipa. Use your sideloader to re-sign/install. Structural validation is not a device-install test.

Model: deepseek-v4.1-flash via OpenCode Go's OpenAI-compatible API. See https://opencode.ai/docs/console/go/.

Limitations: this is a VM-backed prototype, not yet device-tested. Storage is the full Henge guest plus toolchain (not the advertised 8 GB). Guest setup is manual. Interrupted running tasks are not automatically retried; queue another task with the same project name. The worker does not enforce a shell sandbox inside the guest. GitHub Actions builds the Henge/Workshop application itself and runs mocked agent tests; it does not prove on-device compilation.
