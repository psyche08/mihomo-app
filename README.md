# MihomoBox

An open-source native macOS menu-bar controller for Mihomo.

- Pure Swift/AppKit menu-bar shell with a hidden-by-default SwiftUI main window.
- App artwork is derived from Mihomo's official `Meta.png`; the tray embeds
  that exact pinned artwork as its template icon.
- The seven-page dashboard follows MetaCubeXD's information architecture and
  Sunset visual language, implemented natively with SwiftUI.
- Tray controls include Enhanced TUN, outbound mode, proxy selection with
  latency, local and authenticated HTTP(S) YAML import/switch, network
  recovery, daemon installation, and exit.
- The App bundle contains architecture-matched `mihomo`, `mihomo-daemon`,
  `mihomo-agent`, and `mihomoboxctl` executables under `Contents/MacOS`.
- The root daemon supervises Mihomo. Turning on Enhanced TUN also takes over
  macOS Global DNS, sending system DNS through a loopback bridge to Mihomo's
  Fake-IP resolver; with TUN off, Mihomo stays up in standby for App Proxy and
  system DNS is left untouched.
- Sparkle verifies and atomically installs signed App updates; desktop control
  goes directly from Swift to authenticated Mach XPC.

## Build

Requirements: macOS 14+, Xcode/Swift, `pnpm` for refreshing the pinned visual
reference, `minisign` for the temporary 0.7 updater compatibility asset, and
`dig`.

Compilation is intentionally operator-executed outside agent sandboxes. Use the
native build command documented in [docs/build-release.md](docs/build-release.md).

The build pins Mihomo `v1.19.35` with two patches (MASQUE CONNECT-UDP, and
rebinding after a detached default interface on macOS), built
reproducibly from a pinned source commit and checked against a pinned SHA-256
before bundling. MetaCubeXD `v1.271.0` remains pinned as the reproducible design and
interaction reference for the native UI.

Install or repair the privileged daemon from the tray, or inspect the operation
first:

```bash
scripts/install-daemon.sh --app-bundle ./build/MihomoBox.app --dry-run
```

Remove the helper, any profile/certificate left by the retired Local DoH
feature, and any legacy system-DNS residue through the signed bundled CLI:

```bash
/Applications/MihomoBox.app/Contents/MacOS/mihomoboxctl uninstall
```

Import and transactionally activate a local profile over authenticated XPC:

```bash
/Applications/MihomoBox.app/Contents/MacOS/mihomoboxctl \
  profile import /path/to/profile.yaml --activate
```

After installation, the same safe operations are available through the CLI:

```bash
mihomoboxctl status
mihomoboxctl profile list
mihomoboxctl profile import ~/Desktop/profile.yaml --activate
mihomoboxctl profile import-url https://example.invalid/profile.yaml \
  --name remote.yaml --auth bearer --activate
mihomoboxctl restart
mihomoboxctl stop
```

Read-only and normal runtime/profile mutations use authenticated XPC without
elevation. Only `install`, `uninstall`, and explicit repair enter the verified
App-snapshot installer boundary and request administrator authorization.

## Documentation

Start with [AGENTS.md](AGENTS.md). It routes architecture, daemon/DNS, tray API,
build/release, operations, security, and decision records without loading all
implementation context at once.

This project is MIT licensed. MetaCubeXD and Mihomo remain independent upstream
projects; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

### 1.1.0 defaults and local releases

Fresh App Proxy settings route OpenAI (`2DC432GLL2`, ChatGPT/Codex), Anthropic
(`Q6L2SF6YDW`, Claude) and JetBrains (`2ZEFAR8TH3`, IntelliJ IDEA/Toolbox) by
verified Team ID. Choose a proxy node and approve the
code scope before activation. Existing customized routes and approvals are preserved. Untouched four-entry presets
can be migrated with “Use Team ID Defaults” or `mihomoboxctl app-proxy policy migrate-defaults`.
Configured settings gain missing built-in entries, such as JetBrains, through
“Restore Team ID Defaults” or `mihomoboxctl app-proxy policy add-defaults <node>`.
Team discovery covers Applications, conventional CLI locations and the known
vendor runtime locations; code elsewhere needs an explicit directory scope.

Production signing/notarization now uses `scripts/release-local.zsh prepare`
and `resume`. See [Build and Release](docs/build-release.md) for credentials,
profiles, increasing build numbers and separate GitHub publication. Historical
Sparkle keys, certificate compatibility and the ZIP/appcast format are retained.
