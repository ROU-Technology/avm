#!/bin/sh
# Self-contained test harness for tools/avm/avm.zig.
#
# Builds avm with the system zig, installs it (plus araba/araba-lsp/araba-dap
# shim copies) into a temporary AVM_HOME/bin, serves a fake toolchain bundle
# from a file:// mirror, and verifies manager subcommands + shim resolution.
set -u

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(CDPATH='' cd -- "$script_dir/../.." && pwd)

pass_count=0
fail_count=0
pass() { pass_count=$((pass_count + 1)); printf 'PASS %s\n' "$1"; }
fail() { fail_count=$((fail_count + 1)); printf 'FAIL %s\n' "$1"; }

check() {
    # $1 = label, $2 = expected substring, $3 = actual output, $4 = exit code
    label=$1; expected=$2; out=$3; code=$4
    if [ "$code" -ne 0 ]; then
        fail "$label (exit $code: $out)"; return
    fi
    case $out in
        *"$expected"*) pass "$label" ;;
        *) fail "$label (expected to contain '$expected', got: $out)" ;;
    esac
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT INT TERM

# --- template sync: embedded copies must match tools/arabaw/ ----------------------
if cmp -s "$repo_root/tools/arabaw/arabaw" "$script_dir/arabaw.template" \
    && cmp -s "$repo_root/tools/arabaw/arabaw.ps1" "$script_dir/arabaw.ps1.template"; then
    pass "embedded arabaw templates match tools/arabaw/"
else
    fail "embedded arabaw templates match tools/arabaw/ (re-copy tools/arabaw/arabaw{,.ps1} to tools/avm/*.template)"
fi

# --- build avm ----------------------------------------------------------------------
mkdir -p "$tmp/bin"
if zig build-exe "$script_dir/avm.zig" -femit-bin="$tmp/bin/avm" 2>"$tmp/build.log"; then
    pass "zig build-exe avm.zig"
else
    fail "zig build-exe avm.zig"; cat "$tmp/build.log" >&2; exit 1
fi

case "$(uname -s):$(uname -m)" in
    Linux:x86_64|Linux:amd64) host=linux-x86_64; host_key=linux_x86_64 ;;
    Linux:aarch64|Linux:arm64) host=linux-arm64; host_key=linux_arm64 ;;
    Darwin:arm64) host=macos-arm64; host_key=macos_arm64 ;;
    *) echo "SKIP: unsupported host $(uname -sm)" >&2; exit 0 ;;
esac

# --- fake bundle + file:// mirror ------------------------------------------------------
make_fake_tool() {
    mkdir -p "$(dirname -- "$3")"
    {
        printf '#!/bin/sh\n'
        # shellcheck disable=SC2016 # $0/$* belong to the generated script
        printf 'printf "%%s marker=%s args=%%s\\n" "$0" "$*"\n' "$2"
    } > "$3"
    chmod +x "$3"
}

bundle=$tmp/bundle-src
for t in araba araba-lsp araba-dap; do
    make_fake_tool "$t" "fake-$t" "$bundle/bin/$t"
done
mkdir -p "$bundle/lib/araba"
printf 'x\n' > "$bundle/lib/araba/placeholder.txt"

mirror=$tmp/mirror
mkdir -p "$mirror"
# Archive with `tar -C bundle .` (leading ./ entries, incl. the ./ root
# entry) to match the real published bundles — regression coverage for the
# UnsafeTarPath root-entry bug.
(cd "$bundle" && tar -czf "$mirror/araba-$host.tar.gz" .)
if command -v sha256sum >/dev/null 2>&1; then
    sha=$(sha256sum "$mirror/araba-$host.tar.gz" | awk '{print $1}')
else
    sha=$(shasum -a 256 "$mirror/araba-$host.tar.gz" | awk '{print $1}')
fi
printf '%s  %s\n' "$sha" "araba-$host.tar.gz" > "$mirror/araba-$host-SHA256SUMS"

# --- install avm + shims into temp AVM_HOME ---------------------------------------------
avm_home=$tmp/avm-home
mkdir -p "$avm_home/bin"
cp "$tmp/bin/avm" "$avm_home/bin/avm"
for t in araba araba-lsp araba-dap; do cp "$tmp/bin/avm" "$avm_home/bin/$t"; done
chmod +x "$avm_home/bin"/*
export AVM_HOME="$avm_home"
export PATH="$avm_home/bin:$PATH"

# --- avm install (file:// dist-url, SHA256SUMS verified) -----------------------------------
out=$(cd "$tmp" && avm install 0.1.0 --dist-url "file://$mirror" 2>&1); code=$?
check "avm install from file:// mirror" "installed toolchain 0.1.0" "$out" "$code"
if [ -x "$avm_home/toolchains/0.1.0/bin/araba" ] && [ -x "$avm_home/toolchains/0.1.0/bin/araba-lsp" ]; then
    pass "install extracted bundle into ~/.avm/toolchains/0.1.0"
else
    fail "install extracted bundle into ~/.avm/toolchains/0.1.0"
fi

# --- pin-file resolution (no default set yet) ------------------------------------------------
proj=$tmp/proj
mkdir -p "$proj"
cat > "$proj/.araba-toolchain" <<EOF
.{
    .version = "0.1.0",
    .dist_url = "file://$mirror",
    .sha256 = .{
        .$host_key = "$sha",
    },
}
EOF
out=$(cd "$proj" && araba --version 2>&1); code=$?
check "shim resolves .araba-toolchain pin" "marker=fake-araba args=--version" "$out" "$code"
out=$(cd "$proj" && avm which araba-lsp 2>&1); code=$?
check "avm which araba-lsp in pinned project" "$avm_home/toolchains/0.1.0/bin/araba-lsp" "$out" "$code"

# --- ARABA_TOOLCHAIN env (order 1) --------------------------------------------------------------
alt=$tmp/alt-toolchain
make_fake_tool araba "alt-araba" "$alt/bin/araba"
make_fake_tool araba "alt-direct" "$alt/araba-lsp"
out=$(cd "$tmp" && ARABA_TOOLCHAIN="$alt" araba hello 2>&1); code=$?
check "ARABA_TOOLCHAIN bin/<tool> wins" "marker=alt-araba args=hello" "$out" "$code"
out=$(cd "$tmp" && ARABA_TOOLCHAIN="$alt" araba-lsp --stdio 2>&1); code=$?
check "ARABA_TOOLCHAIN <tool> directly wins" "marker=alt-direct args=--stdio" "$out" "$code"

# --- use / list / env / setup-editor ---------------------------------------------------------------
out=$(avm use 0.1.0 2>&1); code=$?
check "avm use" "default toolchain set to 0.1.0" "$out" "$code"
out=$(avm list 2>&1); code=$?
check "avm list marks default" "0.1.0 (default)" "$out" "$code"
out=$(cd "$tmp" && araba outside-project 2>&1); code=$?
check "shim outside project uses default" "marker=fake-araba args=outside-project" "$out" "$code"
out=$(avm env --shell bash 2>&1); code=$?
check "avm env --shell bash" "$avm_home/bin" "$out" "$code"
out=$(avm env --shell fish 2>&1); code=$?
check "avm env --shell fish" 'set -gx PATH' "$out" "$code"
out=$(avm setup-editor zed 2>&1); code=$?
check "avm setup-editor zed" 'araba-lsp.binary' "$out" "$code"
case $out in
    *"$avm_home/bin/araba-lsp"*) pass "setup-editor zed path is absolute shim path" ;;
    *) fail "setup-editor zed path is absolute shim path (got: $out)" ;;
esac
out=$(avm setup-editor vscode 2>&1); code=$?
check "avm setup-editor vscode" 'araba.lsp.path' "$out" "$code"
out=$(avm setup-editor winc 2>&1); code=$?
check "avm setup-editor winc explains PATH shims" 'PATH' "$out" "$code"

# --- shim failure is loud, never silent wrong version -----------------------------------------------
out=$(cd "$tmp" && AVM_HOME="$tmp/empty-avm" araba --version 2>&1); code=$?
if [ "$code" -ne 0 ]; then
    case $out in
        *"searched"*) pass "shim fails loudly when nothing resolves" ;;
        *) fail "shim fails loudly when nothing resolves (output: $out)" ;;
    esac
else
    fail "shim fails loudly when nothing resolves (exit 0: $out)"
fi

# --- pinned but uninstalled + auto-install disabled => hard fail -------------------------------------------
out=$(cd "$proj" && AVM_HOME="$tmp/empty-avm2" AVM_NO_AUTO_INSTALL=1 araba --version 2>&1); code=$?
if [ "$code" -ne 0 ]; then
    case $out in
        *"not installed"*) pass "pin with AVM_NO_AUTO_INSTALL=1 fails instead of falling through" ;;
        *) fail "pin with AVM_NO_AUTO_INSTALL=1 fails instead of falling through (output: $out)" ;;
    esac
else
    fail "pin with AVM_NO_AUTO_INSTALL=1 fails instead of falling through (exit 0: $out)"
fi
out=$(cd "$proj" && AVM_HOME="$tmp/empty-avm2" araba --offline --version 2>&1); code=$?
if [ "$code" -ne 0 ] && [ ! -e "$tmp/empty-avm2/toolchains/0.1.0" ]; then
    pass "--offline shim arg suppresses auto-install"
else
    fail "--offline shim arg suppresses auto-install (exit $code: $out)"
fi

# --- uninstall: refuses default, --force works ----------------------------------------------------------
out=$(avm uninstall 0.1.0 2>&1); code=$?
if [ "$code" -ne 0 ]; then
    pass "avm uninstall refuses the default toolchain"
else
    fail "avm uninstall refuses the default toolchain (exit 0: $out)"
fi
out=$(avm uninstall 0.1.0 --force 2>&1); code=$?
check "avm uninstall --force" "removed toolchain 0.1.0" "$out" "$code"

# --- wrapper init (hermetic: skip SHA256SUMS fetch) --------------------------------------------------------
proj2=$tmp/proj2
mkdir -p "$proj2"
out=$(cd "$proj2" && AVM_WRAPPER_SKIP_SHA_FETCH=1 avm wrapper init --version 0.1.0 2>&1); code=$?
check "avm wrapper init" "wrote" "$out" "$code"
if [ -x "$proj2/arabaw" ] && [ -f "$proj2/arabaw.ps1" ] && grep -q 'version = "0.1.0"' "$proj2/.araba-toolchain" 2>/dev/null; then
    pass "wrapper init dropped executable arabaw + arabaw.ps1 + pin"
else
    fail "wrapper init dropped executable arabaw + arabaw.ps1 + pin"
fi
if cmp -s "$proj2/arabaw" "$repo_root/tools/arabaw/arabaw"; then
    pass "wrapper init arabaw matches tools/arabaw/arabaw"
else
    fail "wrapper init arabaw matches tools/arabaw/arabaw"
fi

printf '\n%d passed, %d failed\n' "$pass_count" "$fail_count"
[ "$fail_count" -eq 0 ]
