# arabaw.ps1 — per-project Ara toolchain wrapper (Windows).
#
# Resolution order for a tool (araba, araba-lsp, araba-dap):
#   1. <project>/.araba/toolchain/bin/<tool>.exe        (project-local)
#   2. ${env:AVM_HOME} or $HOME/.avm -> toolchains/<version>/bin/<tool>.exe
#      (<version> parsed from ./.araba-toolchain beside this script)
#   3. Auto-download araba-windows-x86_64.zip from dist_url, verify the
#      SHA-256 recorded in .araba-toolchain, extract atomically into the
#      cache above (extraction uses tar.exe, shipped with Windows 10+).
#   4. Unpinned project only: the avm default toolchain, then PATH.
#
# Subcommands: lsp, dap, setup, which [tool]; anything else is forwarded
# verbatim to `araba` (build, test, run, fmt, check, docs, ...).
#
# Usage:  .\arabaw.ps1 build    |    .\arabaw.ps1 lsp
$ErrorActionPreference = 'Stop'

function Die([string]$Message) {
    Write-Host "arabaw: $Message" -ForegroundColor Red
    exit 1
}

$Root = $PSScriptRoot
if (-not $Root) { $Root = (Get-Location).Path }

# --- host ---------------------------------------------------------------------
$arch = $env:PROCESSOR_ARCHITECTURE
if ($arch -ne 'AMD64' -and $arch -ne 'x86_64') {
    Die "unsupported host architecture '$arch' (supported: windows-x86_64)"
}
$HostKey = 'windows_x86_64'
$ArchiveName = 'araba-windows-x86_64.zip'

$AvmHome = $env:AVM_HOME
if (-not $AvmHome) { $AvmHome = Join-Path $HOME '.avm' }

function ExeName([string]$Tool) { return "$Tool.exe" }

# --- find + parse .araba-toolchain --------------------------------------------
function Find-PinFile {
    foreach ($start in @($Root, (Get-Location).Path)) {
        $dir = $start
        while ($dir) {
            $candidate = Join-Path $dir '.araba-toolchain'
            if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
            $parent = Split-Path $dir -Parent
            if ($parent -eq $dir -or -not $parent) { break }
            $dir = $parent
        }
    }
    return $null
}

$PinFile = Find-PinFile
$PinVersion = $null
$PinDistUrl = $null
$PinSha = $null
if ($PinFile) {
    # Strip // comments that follow whitespace (URLs contain https://).
    $text = (Get-Content -LiteralPath $PinFile -Raw) -replace '[ \t]+//[^\r\n]*', ''
    if ($text -match '\.version\s*=\s*"([^"]*)"') { $PinVersion = $Matches[1].TrimStart('v') }
    if ($text -match '\.dist_url\s*=\s*"([^"]*)"') { $PinDistUrl = $Matches[1] }
    if ($text -match [regex]::Escape(".$HostKey") + '\s*=\s*"([^"]*)"') { $PinSha = $Matches[1] }
}

# --- download helpers -----------------------------------------------------------
function Fetch-To([string]$Url, [string]$Dest) {
    if ($Url.StartsWith('file://')) {
        $src = $Url.Substring('file://'.Length)
        if ($src.StartsWith('localhost/')) { $src = $src.Substring('localhost'.Length) }
        if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { Die "file:// source not found: $src" }
        Copy-Item -LiteralPath $src -Destination $Dest -Force
        return
    }
    if (Get-Command curl.exe -ErrorAction SilentlyContinue) {
        & curl.exe -fsSL -o $Dest $Url
        if ($LASTEXITCODE -ne 0) { Die "download failed: $Url" }
    } else {
        Invoke-WebRequest -Uri $Url -OutFile $Dest
    }
}

function Download-Toolchain {
    if (-not $PinVersion) {
        Die "no .araba-toolchain pin found beside $Root; run 'avm wrapper init' or create one"
    }
    $distUrl = $PinDistUrl
    if (-not $distUrl) {
        $distUrl = "https://github.com/ROU-Technology/araba-dist/releases/download/v$PinVersion"
    }
    $distUrl = $distUrl.TrimEnd('/')
    $url = "$distUrl/$ArchiveName"

    $toolchainsDir = Join-Path $AvmHome 'toolchains'
    New-Item -ItemType Directory -Force -Path $toolchainsDir | Out-Null
    $tmpDir = Join-Path $toolchainsDir (".tmp-$PinVersion-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
    try {
        Write-Host "arabaw: downloading $url" -ForegroundColor DarkYellow
        Fetch-To $url (Join-Path $tmpDir $ArchiveName)

        if ($PinSha) {
            $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $tmpDir $ArchiveName)).Hash.ToLowerInvariant()
            $expected = $PinSha.ToLowerInvariant()
            if ($actual -ne $expected) {
                Die "SHA-256 mismatch for $ArchiveName`: expected $expected, got $actual (nothing extracted)"
            }
            Write-Host 'arabaw: SHA-256 verified' -ForegroundColor DarkYellow
        } else {
            Write-Host "arabaw: warning: no SHA-256 recorded for $HostKey in .araba-toolchain; skipping verification" -ForegroundColor Yellow
        }

        $extract = Join-Path $tmpDir 'extract'
        New-Item -ItemType Directory -Force -Path $extract | Out-Null
        # tar.exe ships with Windows 10+ (bsdtar) and reads both .tar.gz and .zip.
        & tar.exe -xf (Join-Path $tmpDir $ArchiveName) -C $extract
        if ($LASTEXITCODE -ne 0) { Die "failed to extract $ArchiveName" }

        $bundleRoot = $extract
        if (-not (Test-Path -LiteralPath (Join-Path $bundleRoot 'bin\araba.exe'))) {
            $found = $null
            foreach ($cand in (Get-ChildItem -LiteralPath $extract -Directory)) {
                if (Test-Path -LiteralPath (Join-Path $cand.FullName 'bin\araba.exe')) { $found = $cand.FullName; break }
            }
            if (-not $found) { Die "archive $ArchiveName does not contain bin\araba.exe" }
            $bundleRoot = $found
        }

        $destDir = Join-Path $toolchainsDir $PinVersion
        if (Test-Path -LiteralPath $destDir) {
            Write-Host "arabaw: toolchain $PinVersion already present (keeping existing)" -ForegroundColor DarkYellow
        } else {
            Move-Item -LiteralPath $bundleRoot -Destination $destDir
            Write-Host "arabaw: installed toolchain $PinVersion to $destDir" -ForegroundColor DarkYellow
        }
    } finally {
        if (Test-Path -LiteralPath $tmpDir) { Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

# --- resolution -------------------------------------------------------------------
function Resolve-Tool([string]$Tool, [bool]$AllowDownload) {
    $exe = ExeName $Tool

    $local = Join-Path $Root ".araba\toolchain\bin\$exe"
    if (Test-Path -LiteralPath $local -PathType Leaf) { return $local }

    if ($PinVersion) {
        $cached = Join-Path $AvmHome "toolchains\$PinVersion\bin\$exe"
        if (Test-Path -LiteralPath $cached -PathType Leaf) { return $cached }
        if ($AllowDownload) {
            Download-Toolchain
            if (Test-Path -LiteralPath $cached -PathType Leaf) { return $cached }
        }
        return $null
    }

    $defaultFile = Join-Path $AvmHome 'default'
    if (Test-Path -LiteralPath $defaultFile -PathType Leaf) {
        $defVersion = (Get-Content -LiteralPath $defaultFile -Raw).Trim().TrimStart('v')
        if ($defVersion) {
            $defaultTool = Join-Path $AvmHome "toolchains\$defVersion\bin\$exe"
            if (Test-Path -LiteralPath $defaultTool -PathType Leaf) { return $defaultTool }
        }
    }
    $onPath = Get-Command $exe -ErrorAction SilentlyContinue
    if ($onPath) { return $onPath.Source }
    return $null
}

function Assert-Tool([string]$Tool) {
    if ($Tool -notin @('araba', 'araba-lsp', 'araba-dap')) {
        Die "unknown tool '$Tool' (expected araba, araba-lsp, or araba-dap)"
    }
}

function Show-Usage {
    Write-Host @'
Usage: .\arabaw.ps1 <command> [args...]
       .\arabaw.ps1 lsp [args...]     exec araba-lsp
       .\arabaw.ps1 dap [args...]     exec araba-dap
       .\arabaw.ps1 setup             ensure the pinned toolchain is present
       .\arabaw.ps1 which [tool]      print the resolved tool path

Any other arguments are forwarded to `araba` (build, test, run, fmt,
check, docs, ...). The toolchain version is pinned by .araba-toolchain;
see tools/arabaw/README.md.
'@
}

# --- dispatch ---------------------------------------------------------------------
$Command = if ($args.Count -gt 0) { $args[0] } else { $null }
$Rest = if ($args.Count -gt 1) { $args[1..($args.Count - 1)] } else { @() }

switch ($Command) {
    'lsp' {
        $toolPath = Resolve-Tool 'araba-lsp' $true
        if (-not $toolPath) { Die "araba-lsp not found for pinned version '$PinVersion'; run .\arabaw.ps1 setup" }
        & $toolPath @Rest
        exit $LASTEXITCODE
    }
    'dap' {
        $toolPath = Resolve-Tool 'araba-dap' $true
        if (-not $toolPath) { Die "araba-dap not found for pinned version '$PinVersion'; run .\arabaw.ps1 setup" }
        & $toolPath @Rest
        exit $LASTEXITCODE
    }
    'setup' {
        if ($Rest.Count -gt 0) { Die 'setup takes no arguments' }
        $arabaPath = Resolve-Tool 'araba' $true
        if (-not $arabaPath) { Die 'failed to obtain araba' }
        foreach ($t in @('araba-lsp', 'araba-dap')) {
            if (-not (Resolve-Tool $t $false)) { Die "$t missing from toolchain '$PinVersion' under $AvmHome\toolchains\" }
        }
        Write-Host 'arabaw: toolchain ready'
        Write-Host "  araba:     $arabaPath"
        Write-Host "  araba-lsp: $(Resolve-Tool 'araba-lsp' $false)"
        Write-Host "  araba-dap: $(Resolve-Tool 'araba-dap' $false)"
        Write-Host "  version:   $PinVersion"
    }
    'which' {
        $tool = if ($Rest.Count -gt 0) { $Rest[0] } else { 'araba' }
        Assert-Tool $tool
        if ($Rest.Count -gt 1) { Die 'which takes at most one argument' }
        $toolPath = Resolve-Tool $tool $false
        if (-not $toolPath) { Die "no $tool found (project-local, cache, or PATH); run .\arabaw.ps1 setup to download the pinned toolchain" }
        Write-Host $toolPath
    }
    { $_ -in @('--help', '-h', 'help') } { Show-Usage }
    $null { Show-Usage; exit 1 }
    default {
        $toolPath = Resolve-Tool 'araba' $true
        if (-not $toolPath) { Die "araba not found for pinned version '$PinVersion'; run .\arabaw.ps1 setup" }
        & $toolPath @args
        exit $LASTEXITCODE
    }
}
