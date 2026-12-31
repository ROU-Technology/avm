#!/bin/sh
# Self-contained test harness for tools/arabaw/arabaw.
#
# Builds a fake toolchain bundle (shell-script tools that echo their
# identity + args), serves it from a file:// mirror, and verifies:
#   (a) project-local .araba/toolchain/bin takes precedence (offline)
#   (b) cached avm-home toolchain is used when project-local is absent
#   (c) auto-download from file:// mirror + SHA-256 verification
#   (d) tampered pin SHA-256 is rejected, nothing extracted
#   (e) `which` prints the resolved path
#   (f) `lsp` subcommand dispatches to araba-lsp
set -u

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(CDPATH='' cd -- "$script_dir/../.." && pwd)
arabaw_src=$repo_root/tools/arabaw/arabaw

pass_count=0
fail_count=0
pass() { pass_count=$((pass_count + 1)); printf 'PASS %s\n' "$1"; }
fail() { fail_count=$((fail_count + 1)); printf 'FAIL %s\n' "$1"; }

check() {
    # $1 = label, $2 = expected substring ('' = only exit code), $3 = actual output, $4 = exit code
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

# --- host triple (mirrors arabaw's mapping) -----------------------------------
case "$(uname -s):$(uname -m)" in
    Linux:x86_64|Linux:amd64) host=linux-x86_64; host_key=linux_x86_64 ;;
    Linux:aarch64|Linux:arm64) host=linux-arm64; host_key=linux_arm64 ;;
    Darwin:arm64) host=macos-arm64; host_key=macos_arm64 ;;
    *) echo "SKIP: unsupported host $(uname -sm)" >&2; exit 0 ;;
esac

# --- fake bundle ---------------------------------------------------------------
make_fake_tool() {
    # $1 = tool name, $2 = marker, $3 = destination file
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
printf 'fake runtime\n' > /dev/null
mkdir -p "$bundle/lib/araba"
printf 'x\n' > "$bundle/lib/araba/placeholder.txt"

mirror=$tmp/mirror
mkdir -p "$mirror"
(cd "$bundle" && tar -czf "$mirror/araba-$host.tar.gz" bin lib)
if command -v sha256sum >/dev/null 2>&1; then
    sha=$(sha256sum "$mirror/araba-$host.tar.gz" | awk '{print $1}')
else
    sha=$(shasum -a 256 "$mirror/araba-$host.tar.gz" | awk '{print $1}')
fi

write_pin() {
    # $1 = project dir, $2 = sha256 value
    mkdir -p "$1"
    cat > "$1/.araba-toolchain" <<EOF
.{
    .version = "9.9.9",
    .dist_url = "file://$mirror",
    .sha256 = .{
        .$host_key = "$2",
    },
}
EOF
}

make_project() {
    # $1 = project dir, $2 = sha256 value
    write_pin "$1" "$2"
    cp "$arabaw_src" "$1/arabaw"
    chmod +x "$1/arabaw"
}

# --- (a) project-local precedence, offline -------------------------------------
proj=$tmp/proj-a
make_project "$proj" "$sha"
avm_home_a=$tmp/avm-a
mkdir -p "$avm_home_a"
for t in araba araba-lsp araba-dap; do
    make_fake_tool "$t" "local-$t" "$proj/.araba/toolchain/bin/$t"
done
out=$(cd "$proj" && AVM_HOME="$avm_home_a" ./arabaw first-arg second 2>&1); code=$?
check "(a) project-local beats download" "marker=local-araba args=first-arg second" "$out" "$code"
if [ -e "$avm_home_a/toolchains/9.9.9" ]; then
    fail "(a) project-local must not download (cache was populated)"
else
    pass "(a) project-local left avm cache untouched"
fi

# --- (b) cached avm-home toolchain ---------------------------------------------
rm -rf "$proj/.araba"
for t in araba araba-lsp araba-dap; do
    make_fake_tool "$t" "cached-$t" "$avm_home_a/toolchains/9.9.9/bin/$t"
done
out=$(cd "$proj" && AVM_HOME="$avm_home_a" ./arabaw build 2>&1); code=$?
check "(b) cached toolchain used" "marker=cached-araba args=build" "$out" "$code"

# --- (c) auto-download from file:// mirror + SHA verify -------------------------
proj_c=$tmp/proj-c
make_project "$proj_c" "$sha"
avm_home_c=$tmp/avm-c
mkdir -p "$avm_home_c"
out=$(cd "$proj_c" && AVM_HOME="$avm_home_c" ./arabaw setup 2>&1); code=$?
check "(c) setup auto-downloads" "toolchain ready" "$out" "$code"
out=$(cd "$proj_c" && AVM_HOME="$avm_home_c" ./arabaw --version 2>&1); code=$?
check "(c) auto-downloaded araba runs" "marker=fake-araba args=--version" "$out" "$code"
if [ -x "$avm_home_c/toolchains/9.9.9/bin/araba-lsp" ]; then
    pass "(c) bundle extracted into avm cache"
else
    fail "(c) bundle extracted into avm cache (missing $avm_home_c/toolchains/9.9.9/bin/araba-lsp)"
fi

# --- (e) which -------------------------------------------------------------------
out=$(cd "$proj_c" && AVM_HOME="$avm_home_c" ./arabaw which araba-lsp 2>&1); code=$?
check "(e) which araba-lsp" "$avm_home_c/toolchains/9.9.9/bin/araba-lsp" "$out" "$code"
out=$(cd "$proj_c" && AVM_HOME="$avm_home_c" ./arabaw which 2>&1); code=$?
check "(e) which defaults to araba" "$avm_home_c/toolchains/9.9.9/bin/araba" "$out" "$code"

# --- (f) lsp dispatch --------------------------------------------------------------
out=$(cd "$proj_c" && AVM_HOME="$avm_home_c" ./arabaw lsp --stdio 2>&1); code=$?
check "(f) lsp dispatches to araba-lsp" "marker=fake-araba-lsp args=--stdio" "$out" "$code"

# --- (d) tampered SHA rejected --------------------------------------------------------
proj_d=$tmp/proj-d
make_project "$proj_d" "0000000000000000000000000000000000000000000000000000000000000000"
avm_home_d=$tmp/avm-d
mkdir -p "$avm_home_d"
out=$(cd "$proj_d" && AVM_HOME="$avm_home_d" ./arabaw build 2>&1); code=$?
if [ "$code" -ne 0 ]; then
    case $out in
        *"SHA-256 mismatch"*) pass "(d) tampered tarball rejected loudly" ;;
        *) pass "(d) tampered tarball rejected (exit $code)"; printf '       output: %s\n' "$out" ;;
    esac
else
    fail "(d) tampered tarball rejected (exit 0, output: $out)"
fi
if [ -e "$avm_home_d/toolchains/9.9.9" ]; then
    fail "(d) nothing extracted on SHA mismatch"
else
    pass "(d) nothing extracted on SHA mismatch"
fi

printf '\n%d passed, %d failed\n' "$pass_count" "$fail_count"
[ "$fail_count" -eq 0 ]
