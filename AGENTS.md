# Foundry engineering constraints

- Development, source edits, dependency resolution, compilation and tests run on GitHub-hosted infrastructure only. Never delegate builds/tests to mac-Macmini, a self-hosted runner, SSH, SentinelX or OpenCode on that host.
- The Mac mini is for signing/profile inspection, final code signing, packaging, verification and OTA hosting only. Do not export private keys or send profiles/private signing assets to GitHub.
- Preserve com.henge.app, com.henge.app.JITHelper, com.henge.opencode and executable Henge. No identity substitution, unauthorized entitlement insertion or profile modification.
- Use the Foundry-unsigned artifact, checksum and exact commit from hosted Actions. User installs manually; never install, uninstall or reset the phone.
- Use tools/sign-foundry.py to preflight existing profiles and sign only if both targets are authorized. Explicit and compatible wildcard profiles are supported. Require a common authorized development certificate, registered device, debugger permission and main memory/VA capabilities. The iOS 26 route uses debugger attach, not dynamic-codesigning. This is deliberate; older JIT routes are not guaranteed by this signing policy.
- Historic Caroseekerell is read-only; its successful shared-profile signing is not proof of authorization for Foundry's separate extension. Preserve its release directory, services and tunnel.
- Do not publish until strict signed bundle and archive verification pass. Verify real HTTPS manifest and IPA checksum and LAN page. Use a dedicated Foundry directory and immutable versioned files.
- No paid runners or billing changes. Do not redistribute Apple toolchains or private API keys. No automatic physical installation; user confirmation required.

## Signing-only interface

Run on macOS using the standard Python 3, security, codesign and ditto commands, with explicit profile directories and the physical device UDID:

    python3 tools/sign-foundry.py --profile-dir ~/Desktop/certs --profile-dir "$HOME/Library/MobileDevice/Provisioning Profiles" --device-udid "$DEVICE_UDID" --preflight

If both targets are authorized, download the exact hosted unsigned artifact and verify the checksum. Run the same command without --preflight, adding --ipa, --sha256, --commit (full SHA), and --output-dir. For publication add --publish-dir, --https-base and --lan-base pointing to an already configured dedicated Foundry endpoint. The script refuses mismatched profile identifiers and does not provision or create paid infrastructure. No build tools are invoked. The user must manually install via the returned Safari URL.

If publication fails after a signed release was created, use --publish-only with the already signed IPA and its signed SHA256. The script rechecks the current authorization, embedded profiles and signatures before publishing; no recompilation or repeat signing is necessary. Pass --run-id to preserve hosted build provenance in the report.
