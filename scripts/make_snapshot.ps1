# A goose-pprof snapshot on Windows, as scripts/make_snapshot.sh makes it
# elsewhere: dist\goose-pprof-<version>-windows-x64\ (bin\goose-pprof.exe,
# README.md, LICENSE, docs\design.md, VERSION) and a .zip of it, after the tests
# have passed through the snapshot's own tool.
#
#   powershell -File scripts\make_snapshot.ps1 [-Goose path\to\goose.exe]
#
# The C compiler is the one goose finds (GOOSE_CC chooses: MSVC or clang).
param([string]$Goose = $env:GOOSE)
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $PSScriptRoot
if (-not $Goose) { $Goose = (Get-Command goose).Source }
if (git -C $here status --porcelain --untracked-files=no) { throw "make_snapshot: $here has uncommitted changes" }
$version = git -C $here describe --tags --always
$name = "goose-pprof-$version-windows-x64"
$dist = Join-Path $here dist
$out = Join-Path $dist $name

Remove-Item -Recurse -Force $out, "$out.zip" -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force "$out\bin", "$out\docs" | Out-Null
$log = & $Goose build -o "$out\bin\goose-pprof.exe" (Join-Path $here 'src\main.goose') 2>&1
if ($LASTEXITCODE -ne 0) { $log; throw "make_snapshot: the build failed" }
Copy-Item (Join-Path $here README.md), (Join-Path $here LICENSE) $out
Copy-Item (Join-Path $here docs\design.md) "$out\docs"
$toolchain = (& $Goose toolchain 2>&1 | Select-Object -First 1) -replace '^C compiler:\s*', ''
@"
$(& "$out\bin\goose-pprof.exe" version)
commit:   $(git -C $here rev-parse HEAD)
built by: $(& $Goose version) with $toolchain
platform: windows-x64
built:    $((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))
"@ | Set-Content -Encoding ascii "$out\VERSION"

# The tests, through the snapshot's own tool.
$env:GOOSE = $Goose
$env:GOOSE_PPROF = "$out\bin\goose-pprof.exe"
$tests = python (Join-Path $here tests\run.py) 2>&1 | Out-String
if ($tests -notmatch ' 0 failed') { $tests; throw "make_snapshot: the tests failed" }

# Windows' tar writes the zip: Compress-Archive in PowerShell 5 separates
# the paths with backslashes, which unzip elsewhere keeps in the names.
tar -a -c -f "$out.zip" -C $dist $name
if ($LASTEXITCODE -ne 0) { throw "make_snapshot: the zip failed" }
$out
Get-Content "$out\VERSION"
"tests:    $(($tests.Trim() -split "`n")[-1])"
"archive:  $out.zip"
