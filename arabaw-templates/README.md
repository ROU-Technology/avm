# arabaw — per-project Ara toolchain wrapper

`arabaw` (POSIX sh) and `arabaw.ps1` (PowerShell) pin a project to an exact
toolchain version. Drop them — plus `.araba-toolchain` — at a project root
(`avm wrapper init` does this), and anyone can build the project with
`./arabaw …` without avm, Zig, or anything else installed beyond `tar`,
`curl`/`wget`, and a SHA-256 tool.

## Usage

```sh
./arabaw build          # forwards to araba (also: test, run, fmt, check, docs, …)
./arabaw lsp            # exec araba-lsp
./arabaw dap            # exec araba-dap
./arabaw setup          # ensure the pinned toolchain is present; print paths
./arabaw which [tool]   # print the resolved path for tool (default: araba)
```

Windows: `.\arabaw.ps1 build`, `.\arabaw.ps1 lsp`, … (identical semantics).

## Resolution order

For tool = `araba` | `araba-lsp` | `araba-dap`:

1. `<project>/.araba/toolchain/bin/<tool>` — project-local, fully offline.
2. `${AVM_HOME:-$HOME/.avm}/toolchains/<version>/bin/<tool>` — the shared
   avm cache; `<version>` comes from `./.araba-toolchain` (searched upward
   from the script directory, then from the CWD).
3. Auto-download `araba-<host>.tar.gz` from the pin's `dist_url`
   (hosts: `linux-x86_64`, `linux-arm64`, `macos-arm64`; the PowerShell
   wrapper uses `araba-windows-x86_64.zip` + `tar.exe`), verify the
   recorded `sha256.<host>` with `sha256sum`/`shasum` (PowerShell:
   `Get-FileHash`) — a mismatch aborts before anything is extracted — then
   extract into a temp directory under `toolchains/` and `mv` it into
   place atomically. `file://` dist URLs work (used by the tests).
4. Only for *unpinned* projects: the avm default toolchain, then `PATH`.
   A pinned project never falls through silently.

`which` never downloads; it prints the already-resolved path or exits 1.

## `.araba-toolchain` schema

```aon
.{
    .version = "0.1.0",
    .dist_url = "https://github.com/ROU-Technology/araba-dist/releases/download/v0.1.0",
    .sha256 = .{
        .linux_x86_64 = "<sha256 of araba-linux-x86_64.tar.gz>",
        .linux_arm64 = "<sha256>",
        .macos_arm64 = "<sha256>",
        .windows_x86_64 = "<sha256 of araba-windows-x86_64.zip>",
    },
}
```

Bundle layout inside the archive: `bin/araba`, `bin/araba-lsp`,
`bin/araba-dap`, `lib/araba/…` (a single wrapping top-level directory is
also tolerated).

## Tests

```sh
sh tools/arabaw/test_arabaw.sh
```

Self-contained: builds a fake bundle, serves it from a `file://` mirror,
and checks project-local precedence (offline), cache reuse, auto-download
+ SHA verification, tampered-tarball rejection, `which`, and `lsp`
dispatch. Prints PASS/FAIL per case; non-zero exit on any failure.
