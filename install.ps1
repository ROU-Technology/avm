# One-command installer for avm (Araba Version Manager) + toolchain shims (Windows).
#
#   irm https://github.com/ROU-Technology/avm/releases/latest/download/install.ps1 | iex
#   .\install.ps1 -Version 0.1.0 -NoModifyPath
#
# Downloads avm-windows-x86_64.zip and avm-windows-x86_64-SHA256SUMS from a
# ROU-Technology/avm release, verifies the SHA-256, installs `avm.exe` plus the
# `araba`/`araba-lsp`/`araba-dap` shims into %USERPROFILE%\.avm\bin, and
# (unless -NoModifyPath) adds that directory to the user PATH. The shims
# resolve the pinned toolchain per project (.araba-toolchain /
# .araba\toolchain) or the avm default version.
#
# Environment:
#   AVM_HOME                 install root (default: %USERPROFILE%\.avm)
#   AVM_REPO                 GitHub owner/name (default: ROU-Technology/avm)
#   AVM_DOWNLOAD_BASE_URL    directory URL holding release assets (https://
#                            or file://); overrides -Version.
[CmdletBinding()]
param(
    [string]$Version = 'latest',
    [switch]$NoModifyPath
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Say([string]$Message) { Write-Host "avm-install: $Message" }
function Fail([string]$Message) { throw "avm-install: error: $Message" }

$Repo = if ($env:AVM_REPO) { $env:AVM_REPO } else { 'ROU-Technology/avm' }
$AvmHome = if ($env:AVM_HOME) { $env:AVM_HOME } else { Join-Path $env:USERPROFILE '.avm' }

if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') {
    Fail "no avm release binary is published for Windows $($env:PROCESSOR_ARCHITECTURE); build from source"
}
$Host_ = 'windows-x86_64'

if ($env:AVM_DOWNLOAD_BASE_URL) {
    $Base = $env:AVM_DOWNLOAD_BASE_URL.TrimEnd('/')
} elseif ($Version -eq 'latest') {
    $Base = "https://github.com/$Repo/releases/latest/download"
} else {
    $Base = "https://github.com/$Repo/releases/download/v$($Version.TrimStart('v'))"
}

function Get-Asset([string]$Url, [string]$Destination) {
    if ($Url.StartsWith('file://')) {
        $src = $Url.Substring('file://'.Length)
        Copy-Item -LiteralPath $src -Destination $Destination -Force
    } else {
        Invoke-WebRequest -Uri $Url -OutFile $Destination -UseBasicParsing
    }
}

$Work = Join-Path $env:TEMP ("avm-install-" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $Work | Out-Null
try {
    $Archive = "avm-$Host_.zip"
    Say "downloading $Archive"
    Get-Asset "$Base/$Archive" (Join-Path $Work $Archive)

    $SumsPath = Join-Path $Work 'sums'
    $haveSums = $false
    try {
        Get-Asset "$Base/avm-$Host_-SHA256SUMS" $SumsPath
        $haveSums = $true
    } catch {
        Say "warning: no published SHA256SUMS found; skipping checksum verification"
    }
    if ($haveSums) {
        $line = Get-Content $SumsPath | Where-Object { $_ -match [regex]::Escape($Archive) } | Select-Object -First 1
        if ($line) {
            $expected = ($line -split '\s+')[0].ToLowerInvariant()
            $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $Work $Archive)).Hash.ToLowerInvariant()
            if ($actual -ne $expected) {
                Fail "SHA-256 mismatch for $Archive (expected $expected, got $actual); refusing to install"
            }
            Say "SHA-256 verified"
        }
    }

    $Unpack = Join-Path $Work 'unpack'
    New-Item -ItemType Directory -Path $Unpack | Out-Null
    Expand-Archive -LiteralPath (Join-Path $Work $Archive) -DestinationPath $Unpack -Force
    $AvmExe = Join-Path $Unpack 'avm.exe'
    if (-not (Test-Path -LiteralPath $AvmExe)) { Fail "archive did not contain avm.exe" }

    $Bin = Join-Path $AvmHome 'bin'
    New-Item -ItemType Directory -Path $Bin -Force | Out-Null
    Copy-Item -LiteralPath $AvmExe -Destination (Join-Path $Bin 'avm.exe') -Force
    foreach ($tool in 'araba', 'araba-lsp', 'araba-dap') {
        Copy-Item -LiteralPath (Join-Path $Bin 'avm.exe') -Destination (Join-Path $Bin "$tool.exe") -Force
    }
    Say "installed avm and shims into $Bin"

    if (-not $NoModifyPath) {
        $userPath = [Environment]::GetEnvironmentVariable('PATH', 'User')
        $entries = @($userPath -split ';' | Where-Object { $_ })
        if ($entries -notcontains $Bin) {
            $newPath = (@($Bin) + $entries) -join ';'
            [Environment]::SetEnvironmentVariable('PATH', $newPath, 'User')
            Say "added $Bin to the user PATH (restart your shell)"
        } else {
            Say "PATH already contains $Bin"
        }
    }

    Say "done. Next steps:"
    Say "  avm install <version>   # fetch a toolchain (see ROU-Technology/araba-dist)"
    Say "  avm env --shell powershell   # print the PATH snippet"
} finally {
    Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction SilentlyContinue
}
