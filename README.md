# avm — Araba Version Manager & shim

`avm` is a small, zero-dependency (Zig std only, Zig 0.16) native binary with
two personalities, selected by `argv[0]`:

- **`avm`** — the manager CLI (`install`, `use`, `list`, …).
- **`araba` / `araba-lsp` / `araba-dap`** — a shim (same binary copied or
  hard/symlinked under those names in `~/.avm/bin`) that resolves the real
  tool and `exec`s it.

## Build & install

```sh
zig build-exe tools/avm/avm.zig -femit-bin=avm      # or: zig build (tools/avm/build.zig)
mkdir -p ~/.avm/bin
cp avm ~/.avm/bin/avm
for t in araba araba-lsp araba-dap; do cp avm ~/.avm/bin/$t; done
eval "$(avm env)"        # puts ~/.avm/bin on PATH (see below)
```

`AVM_HOME` overrides `~/.avm` (default `~` from `$HOME`, or `%USERPROFILE%`
on Windows).

## Shim resolution order (strict)

1. `$ARABA_TOOLCHAIN` — `$ARABA_TOOLCHAIN/bin/<tool>` if present, else
   `$ARABA_TOOLCHAIN/<tool>`.
2. Walk up from the CWD for `.araba/toolchain/bin/<tool>` (project-local,
   fully offline).
3. Walk up from the CWD for `.araba-toolchain`; use
   `~/.avm/toolchains/<version>/bin/<tool>`. If that toolchain is missing,
   avm auto-downloads `araba-<host>.tar.gz` from the pin's `dist_url`,
   verifies the pin's SHA-256 for the host, and extracts atomically —
   unless `AVM_NO_AUTO_INSTALL=1` or `--offline` is among the arguments.
   A pin that cannot be satisfied is a **hard error** (avm never silently
   falls through to a different version).
4. The default toolchain (`~/.avm/default`, a file containing the version).
5. Otherwise: exit non-zero with a multi-line message listing everything
   that was searched.

On POSIX the shim replaces its process image (`std.process.replace`); on
Windows it spawns the tool, waits, and exits with the child's code.

## Manager subcommands

| Command | Effect |
| --- | --- |
| `avm install <version> [--dist-url <url>]` | Download `araba-<host>.tar.gz` (hosts: `linux-x86_64`, `linux-arm64`, `macos-arm64`; Windows resolves `araba-windows-x86_64.zip` but avm does not extract zip — use `arabaw.ps1`), SHA-256 verify (pin in CWD, else release `araba-<host>-SHA256SUMS` if fetchable; hard-fail on mismatch), extract to `~/.avm/toolchains/.tmp-<version>-…` then rename into place. `file://` dist URLs are supported (used by tests). HTTPS via `std.http.Client`, falling back to `curl -fsSL`. |
| `avm use <version>` / `avm default <version>` | Write `~/.avm/default` (creates `~/.avm/bin/`). Warns if the toolchain is not installed yet. |
| `avm list` | Installed versions, marking the default. |
| `avm uninstall <version> [--force]` | Remove a toolchain; refuses the default unless `--force`. |
| `avm which [araba\|araba-lsp\|araba-dap]` | Print the resolved path (same order as the shim, without auto-install); exit 1 with the search trace if none. |
| `avm env [--shell bash\|zsh\|fish\|powershell]` | Print the PATH snippet for `~/.avm/bin` (auto-detects from `$SHELL`). |
| `avm setup-editor [zed\|vscode\|winc]` | Print (never write) editor config: Zed `lsp.araba-lsp.binary.path`, VS Code `araba.lsp.path`, Winc PATH-shim explanation. |
| `avm wrapper init [--version <ver>]` | Write `./arabaw`, `./arabaw.ps1`, and `./.araba-toolchain` into the CWD. Version from the flag, else the default toolchain's `araba --version`, else `0.1.0`. Host SHA-256 is filled from the release `SHA256SUMS` when fetchable (skip with `AVM_WRAPPER_SKIP_SHA_FETCH=1`), otherwise left empty with a `// fill via …` comment. |

Versions accept an optional leading `v` (`v0.1.0` ≡ `0.1.0`); toolchain
directories always use the bare form.

## `.araba-toolchain` schema

AON literal data (parsed tolerantly — `//` comments may follow whitespace;
URLs keep their `https://`):

```aon
.{
    .version = "0.1.0",
    .dist_url = "https://github.com/SOG-web/araba-dist/releases/download/v0.1.0",
    .sha256 = .{
        .linux_x86_64 = "<sha256 of araba-linux-x86_64.tar.gz>",
        .linux_arm64 = "<sha256>",
        .macos_arm64 = "<sha256>",
        .windows_x86_64 = "<sha256 of araba-windows-x86_64.zip>",
    },
}
```

## Notes & limitations

- **Extraction is in-memory**: the whole `.tar.gz` is decompressed into RAM
  before parsing (bundles are tens of MB compressed — acceptable, noted
  here so nobody is surprised). The ustar parser handles the `prefix`
  field, GNU `L` longnames, and skips pax `x` headers; absolute paths and
  `..` escapes are rejected; link entries are skipped with a warning.
- **Windows**: zip extraction is out of scope for avm (the URL is resolved
  and printed, then a clear error). Use `tools/arabaw/arabaw.ps1`, which
  extracts with `tar.exe`.
- The `arabaw`/`arabaw.ps1` templates are embedded from
  `arabaw.template`/`arabaw.ps1.template` in this directory (byte-identical
  copies of `tools/arabaw/…`, asserted by `test_avm.sh`).

## Tests

```sh
sh tools/avm/test_avm.sh       # builds avm, fake file:// mirror, shim+manager checks
sh tools/arabaw/test_arabaw.sh # wrapper script checks
```

## Install (recommended)

```sh
curl -fsSL https://github.com/SOG-web/avm/releases/latest/download/install.sh | sh
avm install 0.1.0
avm use 0.1.0
```

`install.sh` (POSIX) / `install.ps1` (Windows) fetch the `avm` binary for
your host from this repo's releases, verify its SHA-256, and install `avm`
plus the `araba` / `araba-lsp` / `araba-dap` shims into `~/.avm/bin`.
`avm` then resolves pinned project toolchains (`.araba-toolchain`,
`.araba/toolchain/`) or the default version — see the shim resolution order
above. Toolchain bundles themselves come from
[SOG-web/araba-dist](https://github.com/SOG-web/araba-dist) (binaries only).

## Repository layout

- `avm.zig` / `build.zig` — the avm source (`zig build` / `zig build-exe avm.zig`)
- `arabaw.template` / `arabaw.ps1.template` — wrapper scripts embedded by
  `avm wrapper init` (canonical copies also live in the compiler repo under
  `tools/arabaw/`; byte-equality is enforced by `test_avm.sh`)
- `arabaw-templates/` — the same wrapper scripts as standalone files for
  projects that prefer to vendor `./arabaw` directly
- `install.sh` / `install.ps1` — release installers
- `test_avm.sh` — end-to-end avm tests (fake `file://` toolchain mirror)
