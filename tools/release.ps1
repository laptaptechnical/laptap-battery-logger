# tools/release.ps1 [version] — make a signed release (plan §5.5). Owner-run, on the owner's PC.
#  1. offers to commit a dirty tree   2. writes VERSION (version, release + 1)   3. builds + tests (build.ps1)
#  4. writes + signs update.json   5. checks it with the new exe's --verify-release   6. commits "Release vX" + tag vX
#  7. asks "Push to GitHub now? (Y/N)"   8. waits for GitHub's Mac build (the "mac" workflow attaches the zip to a
#     pre-release), checks it, writes + signs update-mac.json with the same key   9. only then rotates a pending key
#  10. opens the folder with the six files to upload.
# It never publishes the GitHub release itself (that's the owner's drag-and-drop, HOW-TO-RELEASE.md).
# -MacOnly <ver>: resume from the push for a tagged release (push, wait, sign the Mac manifest, rotate).
# -SkipMac: a Windows-only release; with the version of an already tagged release, finish it Windows-only (rotate).
# Test mode (the local end-to-end test only): -NoGit -KeyFile <test key> [-TestHooks] [-Release n] -OutDir <dir>:
# no git, VERSION untouched, signed with a throwaway test key.
param(
    [Parameter(Position = 0)][string]$Version,
    [string]$KeyFile,
    [switch]$TestHooks,
    [switch]$NoGit,
    [int]$Release = 0,
    [string]$OutDir,
    [switch]$NoVideo,    # v16 (M7): allow a release with no packaged video (never for the fleet)
    [switch]$MacOnly,
    [switch]$SkipMac
)
$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
Set-Location -LiteralPath $repo
if ($Version -and $Version -notmatch '^\d+\.\d+\.\d+$') { throw 'Version must look like 15.0.1' }
# U3: the test switches can never make a real (committed, tagged) release.
if (($TestHooks -or $KeyFile -or $Release -gt 0 -or $OutDir) -and -not $NoGit) { throw '-TestHooks, -KeyFile, -Release and -OutDir are for the local test only (with -NoGit).' }
if ($NoGit -and -not $Version) { throw 'A version is required when using -NoGit.' }
if (($MacOnly -or $SkipMac) -and $NoGit) { throw '-MacOnly and -SkipMac are for real releases (not with -NoGit).' }
if ($MacOnly -and $SkipMac) { throw 'Use either -MacOnly or -SkipMac.' }
if ($MacOnly -and -not $Version) { throw 'Say which release: tools\release.ps1 -MacOnly 15.5.0' }
if (-not ('KeyTools' -as [type])) { Add-Type -Path (Join-Path $repo 'tools\KeyTools.cs') -ReferencedAssemblies System.Core }
Add-Type -AssemblyName System.Security
$keyDir = Join-Path $env:APPDATA 'Laptap\BatteryLogger'
# A failed run puts VERSION back, so the next run isn't refused for "uncommitted changes".
$restoreVersion = $false
trap { if ($restoreVersion) { git checkout -q -- VERSION 2>$null }; break }

function Get-KeyPairs([string]$text) {
    [regex]::Matches($text, 'new string\[\]\s*\{\s*"([0-9a-fA-F]{64})"\s*,\s*"([0-9a-fA-F]{64})"\s*\}') | ForEach-Object { ($_.Groups[1].Value + ':' + $_.Groups[2].Value).ToLowerInvariant() }
}
# The key that signs this release (the backup key while signing.use-backup is set). The same bytes sign both manifests.
function Get-SigningKey {
    if ($KeyFile) { return [KeyTools]::FromTestKeyFile([IO.File]::ReadAllBytes($KeyFile)) }   # test keys only
    if (Test-Path (Join-Path $keyDir 'signing.use-backup')) {
        $bk = (Get-Content (Join-Path $keyDir 'signing.use-backup')).Trim()
        $s = Read-Host 'Passphrase of the BACKUP key (this release is signed with it)' -AsSecureString
        $pass = [Runtime.InteropServices.Marshal]::PtrToStringBSTR([Runtime.InteropServices.Marshal]::SecureStringToBSTR($s))
        return [KeyTools]::UnprotectBackup([IO.File]::ReadAllBytes($bk), $pass)
    }
    $pf = Join-Path $keyDir 'signing.key'
    if (-not (Test-Path $pf)) { throw "No signing key on this PC ($pf). Run tools\keys.ps1 new first." }
    return [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($pf), [Text.Encoding]::ASCII.GetBytes('laptap-battery-logger-signing'), 'CurrentUser')
}
# The keys the laptops in the field have now: those of the newest tag older than $ver (this build's keys if none).
function Get-FieldKeys([string]$ver, [string[]]$fallback) {
    foreach ($t in (git tag --list 'v*' --sort=-v:refname)) {
        if ($t -match '^v(\d+\.\d+\.\d+)$' -and [version]$Matches[1] -lt [version]$ver) {
            return @{ keys = @(Get-KeyPairs ((git show "${t}:src/UpdateKeys.cs") -join "`n")); from = "the keys in $t" }
        }
    }
    return @{ keys = $fallback; from = 'this build''s keys (first release)' }
}
# Planned key rotation and flag cleanup: only after both manifests are signed (or the release is finished Windows-only).
function Invoke-KeyRotation {
    $next = Join-Path $keyDir 'signing.next.key'
    if (Test-Path $next) {   # planned rotation: the new key takes over after this release
        Move-Item (Join-Path $keyDir 'signing.key') (Join-Path $keyDir ('signing.retired-' + (Get-Date -Format yyyyMMddHHmm) + '.key'))
        Move-Item $next (Join-Path $keyDir 'signing.key')
    }
    foreach ($f in 'signing.use-backup', 'signing.bump') { $x = Join-Path $keyDir $f; if (Test-Path $x) { Remove-Item $x } }
}
# The Mac step. Returns $null when update-mac.json is signed and verified, else the reason it stopped.
function Invoke-MacStep([string]$ver, [int]$rel, [string]$dir, [byte[]]$priv, [string[]]$current, [string[]]$field, [string]$from) {
    $asset = 'Laptap-Battery-Logger-mac.zip'
    $url = "https://github.com/laptaptechnical/laptap-battery-logger/releases/download/v$ver/$asset"
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $ProgressPreference = 'SilentlyContinue'
    # A HEAD request a minute (the download URL, not the rate-limited API), for up to 25 minutes.
    $deadline = (Get-Date).AddMinutes(25); $found = $false; $said = $false
    while ((Get-Date) -lt $deadline) {
        try { Invoke-WebRequest -Uri $url -Method Head -UseBasicParsing -TimeoutSec 30 | Out-Null; $found = $true; break } catch { }
        if (-not $said) { Write-Host ('Waiting for the Mac build' + [char]0x2026 + ' (GitHub, about 10 minutes)'); $said = $true }
        Start-Sleep -Seconds 60
    }
    if (-not $found) { return 'the Mac zip did not appear on GitHub within 25 minutes (see the "mac" run under Actions on GitHub)' }
    $zip = Join-Path $dir $asset
    try { Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing -TimeoutSec 900 } catch { return "could not download the Mac zip: $($_.Exception.Message)" }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $info = $null; $keysTxt = $null
    $z = [IO.Compression.ZipFile]::OpenRead($zip)
    try {
        foreach ($e in $z.Entries) {
            if ($e.FullName -like '*.app/Contents/Resources/BUILD-INFO.txt') { $r = New-Object IO.StreamReader($e.Open()); $info = $r.ReadToEnd(); $r.Close() }
            elseif ($e.FullName -like '*.app/Contents/Resources/update-keys.txt') { $r = New-Object IO.StreamReader($e.Open()); $keysTxt = $r.ReadToEnd(); $r.Close() }
        }
    } finally { $z.Dispose() }
    if (-not $info) { return 'BUILD-INFO.txt is missing from the Mac zip' }
    $kv = @{}; foreach ($l in ($info -split "`n")) { if ($l -match '^\s*(\w+)=(.*)$') { $kv[$Matches[1]] = $Matches[2].Trim() } }
    $tagCommit = (git rev-parse "refs/tags/v$ver^{commit}" | Out-String).Trim()
    if ($kv['commit'] -ne $tagCommit) { return "the Mac zip was built from commit $($kv['commit']), not the tag's commit $tagCommit" }
    if ($kv['version'] -ne $ver -or $kv['release'] -ne [string]$rel) { return "the Mac zip is v$($kv['version']) release $($kv['release']), not v$ver release $rel" }
    if (-not $keysTxt) { return 'update-keys.txt is missing from the Mac zip' }
    $zk = @($keysTxt -split "`r?`n" | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ } | Sort-Object)
    $ck = @($current | Sort-Object)
    if (($zk -join ',') -ne ($ck -join ',')) { return 'the Mac app''s update keys don''t match src\UpdateKeys.cs' }
    $sha = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
    $size = (Get-Item -LiteralPath $zip).Length
    $published = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
    $json = "{ `"format`": 1, `"product`": `"laptap-battery-logger`", `"platform`": `"mac`", `"release`": $rel, `"version`": `"$ver`", `"tag`": `"v$ver`",`n" +
            "  `"published`": `"$published`",`n  `"zip`": { `"asset`": `"$asset`", `"sha256`": `"$sha`", `"size`": $size } }`n"
    $bytes = (New-Object Text.UTF8Encoding($false)).GetBytes($json)
    $sig = [Convert]::ToBase64String([KeyTools]::Sign($priv, $bytes))
    if (-not [KeyTools]::Verify($bytes, $sig, $field)) { return "update-mac.json does not verify with $from. The Macs in the field would refuse it." }
    [IO.File]::WriteAllBytes((Join-Path $dir 'update-mac.json'), $bytes)
    [IO.File]::WriteAllText((Join-Path $dir 'update-mac.json.sig'), $sig, [Text.Encoding]::ASCII)
    Write-Host "Mac: update-mac.json signed and verified against ${from} (zip $size bytes)"
    return $null
}

# ---- -MacOnly <ver> / -SkipMac <ver>: finish an already tagged release ----
$tagged = $false
if ($Version -and -not $NoGit) { $tagged = [bool](git tag --list "v$Version") }
if ($MacOnly -or ($SkipMac -and $tagged)) {
    if (-not $tagged) { throw "There is no tag v$Version on this PC. Run the normal release first." }
    $dir = Join-Path $repo "release\v$Version"
    if (-not (Test-Path (Join-Path $dir 'update.json'))) { throw "release\v$Version has no Windows files (update.json). Run the normal release for v$Version first." }
    $rel = 0
    foreach ($line in (git show "v${Version}:VERSION")) { if ($line -match '^\s*release\s*=\s*(\d+)') { $rel = [int]$Matches[1] } }
    if ($rel -le 0) { throw "No release= in VERSION at v$Version." }
    if ($SkipMac) {
        Invoke-KeyRotation
        Write-Host "v$Version finished Windows-only. Macs stay on their version."
        Start-Process explorer.exe -ArgumentList "`"$dir`""; return
    }
    $a = Read-Host 'Push to GitHub now? (Y/N)'
    if ($a -notmatch '^[Yy]') { Write-Host "Not pushed. The Mac step didn't run."; return }
    git push origin HEAD; git push origin "refs/tags/v$Version"
    $priv = Get-SigningKey
    $current = @(Get-KeyPairs ((git show "v${Version}:src/UpdateKeys.cs") -join "`n"))
    $fk = Get-FieldKeys $Version $current
    $why = Invoke-MacStep $Version $rel $dir $priv $current $fk.keys $fk.from
    if ($why) { Write-Warning "The Mac step didn't finish: $why"; Write-Host "Try again later: tools\release.ps1 -MacOnly $Version   (or finish Windows-only: tools\release.ps1 -SkipMac $Version)"; return }
    Invoke-KeyRotation
    Write-Host "Six files ready in $dir"
    Start-Process explorer.exe -ArgumentList "`"$dir`""; return
}

# ---- 1-2. clean tree, VERSION ----
$vf = @{}
foreach ($line in Get-Content -LiteralPath (Join-Path $repo 'VERSION')) { if ($line -match '^\s*(\w+)\s*=\s*(\S+)\s*$') { $vf[$Matches[1]] = $Matches[2] } }
$bump = 1
if (-not $NoGit) {
    git fetch --tags
    if ($LASTEXITCODE -ne 0) { throw 'Could not fetch Git tags; refusing to guess the release version.' }
    if (-not $Version) {
        if ($vf['version'] -notmatch '^\d+\.\d+\.\d+$') { throw 'VERSION has no valid version= entry.' }
        $latest = [version]$vf['version']
        $tags = git tag --list 'v*'
        if ($LASTEXITCODE -ne 0) { throw 'Could not read Git tags; refusing to guess the release version.' }
        foreach ($tag in $tags) {
            if ($tag -match '^v(\d+\.\d+\.\d+)$') {
                $tagVersion = [version]$Matches[1]
                if ($tagVersion -gt $latest) { $latest = $tagVersion }
            }
        }
        $Version = '{0}.{1}.{2}' -f $latest.Major, $latest.Minor, ($latest.Build + 1)
        Write-Host "Next release version: $Version"
    }
    $status = @(git status --short)
    if ($LASTEXITCODE -ne 0) { throw 'Could not check the working tree status.' }
    if ($status.Count -gt 0) {
        Write-Host ''
        Write-Host 'Uncommitted changes detected:'
        $status | ForEach-Object { Write-Host $_ }
        $answer = Read-Host "Stage and commit ALL listed changes before release v$Version? (Y/N)"
        if ($answer -notmatch '^[Yy]$') { throw 'Release cancelled; no changes were staged or committed.' }
        git add -A
        if ($LASTEXITCODE -ne 0) { throw 'Could not stage all changes.' }
        git commit -m "Prepare release v$Version"
        if ($LASTEXITCODE -ne 0) { throw 'Could not commit the staged changes.' }
    }
    $bf = Join-Path $keyDir 'signing.bump'
    if (Test-Path $bf) { $bump += [int](Get-Content $bf) }
}
if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw 'Version must look like 15.0.1' }
$rel = if ($Release -gt 0) { $Release } else { [int]$vf['release'] + $bump }
if (-not $NoGit) {
    [IO.File]::WriteAllText((Join-Path $repo 'VERSION'), "version=$Version`nrelease=$rel`n", (New-Object Text.UTF8Encoding($false)))
    $restoreVersion = $true
}
$dir = if ($OutDir) { $OutDir } else { Join-Path $repo "release\v$Version" }
if (Test-Path $dir) { Remove-Item -Recurse -Force $dir }
New-Item -ItemType Directory -Force -Path $dir | Out-Null

# ---- v16 (M7): the packaged video is embedded by build.ps1; say which, and refuse a release without one ----
$video = $null
foreach ($v in @('assets\video\loop.webm', 'assets\video\loop.mp4')) { $p = Join-Path $repo $v; if (Test-Path -LiteralPath $p) { $video = $p; break } }
if (-not $video -and -not $NoVideo) { throw 'No packaged video (assets\video\loop.webm). Make it with tools\prepare-video.ps1, or pass -NoVideo.' }
if ($video) {
    $dur = 'n/a (ffprobe not found)'
    $fp = Get-Command ffprobe -ErrorAction SilentlyContinue
    if ($fp) { $d = & $fp.Source -v error -show_entries format=duration -of default=nw=1:nk=1 "$video" 2>$null; if ($d) { $dur = ($d | Select-Object -First 1).Trim() + ' s' } }
    Write-Host ('video: ' + (Split-Path -Leaf $video) + ', ' + (Get-Item -LiteralPath $video).Length + ' bytes, sha256 ' + (Get-FileHash -LiteralPath $video -Algorithm SHA256).Hash.ToLowerInvariant() + ', ' + $dur)
} else { Write-Host 'video: none (-NoVideo)' }

# ---- 3. build + test ----
$build = Join-Path $dir 'build'
$bargs = @{ Out = $build; Version = $Version; Release = $rel }
if ($TestHooks) { $bargs.TestHooks = $true; $bargs.SkipTests = $true }
& (Join-Path $repo 'build.ps1') @bargs
$asset = Join-Path $dir 'Laptap-Battery-Logger.exe'
Move-Item -LiteralPath (Join-Path $build 'Laptap Battery Logger.exe') -Destination $asset
Remove-Item -Recurse -Force $build
if ((Get-Item -LiteralPath $asset).Length -gt 5MB) {
    Write-Warning 'Older installs with a fixed updater size cap may need a one-time manual installation; this build accepts any positive signed update size.'
}

# U3: a real release is scanned again for test-hook text, whatever build.ps1 did.
if (-not $NoGit) {
    $raw = [IO.File]::ReadAllBytes($asset)
    $latin = [Text.Encoding]::GetEncoding(28591).GetString($raw)
    $utf16 = [Text.Encoding]::Unicode.GetString($raw) + [Text.Encoding]::Unicode.GetString($raw, 1, $raw.Length - 1)
    foreach ($needle in @('LAPTAP_BL_TEST_BASE', 'LAPTAP_BL_TEST_PUBKEYS', 'LAPTAP_BL_TEST_NS', '/api/start(?!-anyway)')) {   # v16: /api/start-anyway is a real route
        if ([regex]::IsMatch($latin, $needle) -or [regex]::IsMatch($utf16, $needle)) { throw "The release exe contains test-hook text ($needle). Nothing was signed." }
    }
}
# U1: the new exe must start its engine, server and page (a broken release would strand every laptop).
$st = Start-Process -FilePath $asset -ArgumentList '--self-test' -Wait -PassThru -WindowStyle Hidden
if ($st.ExitCode -ne 0) { throw "--self-test of the new exe failed (exit $($st.ExitCode)). Nothing was signed." }
Write-Host 'self-test ok'

# ---- 4. update.json + signature ----
$sha = (Get-FileHash -LiteralPath $asset -Algorithm SHA256).Hash.ToLowerInvariant()
$size = (Get-Item -LiteralPath $asset).Length
$published = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
$json = "{ `"format`": 1, `"product`": `"laptap-battery-logger`", `"release`": $rel, `"version`": `"$Version`", `"tag`": `"v$Version`",`n" +
        "  `"published`": `"$published`",`n  `"exe`": { `"asset`": `"Laptap-Battery-Logger.exe`", `"sha256`": `"$sha`", `"size`": $size } }`n"
$bytes = (New-Object Text.UTF8Encoding($false)).GetBytes($json)
[IO.File]::WriteAllBytes((Join-Path $dir 'update.json'), $bytes)

$priv = Get-SigningKey
$sig = [Convert]::ToBase64String([KeyTools]::Sign($priv, $bytes))
[IO.File]::WriteAllText((Join-Path $dir 'update.json.sig'), $sig, [Text.Encoding]::ASCII)

# ---- 5. verify ----
if ($NoGit) {
    # Test mode: the TESTHOOKS exe trusts the test key from the environment.
    if ($KeyFile) { $env:LAPTAP_BL_TEST_PUBKEYS = [KeyTools]::Hex([KeyTools]::PublicX($priv)) + ':' + [KeyTools]::Hex([KeyTools]::PublicY($priv)) }
    $p = Start-Process -FilePath $asset -ArgumentList @('--verify-release', "`"$dir`"") -Wait -PassThru -WindowStyle Hidden
    if ($p.ExitCode -ne 0) { throw "--verify-release failed (exit $($p.ExitCode))." }
    Write-Host "verified: v$Version, release $rel"
    Write-Host "Release files in $dir"; return
}
# U2 (a): the laptops in the field must accept this signature: check it against the keys of the last released version.
$current = @(Get-KeyPairs (Get-Content -LiteralPath (Join-Path $repo 'src\UpdateKeys.cs') -Raw))
$fkInfo = Get-FieldKeys $Version $current
$field = @($fkInfo.keys); $from = $fkInfo.from
if ($field.Count -eq 0) { throw "No public keys found in $from." }
$fk = Join-Path $env:TEMP ('laptap-field-keys-' + [guid]::NewGuid().ToString('N') + '.txt')
[IO.File]::WriteAllLines($fk, $field)
try {
    $p = Start-Process -FilePath $asset -ArgumentList @('--verify-release', "`"$dir`"", '--keys-file', "`"$fk`"") -Wait -PassThru -WindowStyle Hidden
    if ($p.ExitCode -ne 0) { throw "--verify-release failed against $from (exit $($p.ExitCode)). The laptops in the field would refuse this update." }
} finally { Remove-Item -LiteralPath $fk -ErrorAction SilentlyContinue }
Write-Host "verified against ${from}: v$Version, release $rel"
# U2 (b): the key that will sign the NEXT release must be in this exe, or the fleet is stranded after this one.
$nextSigner = Join-Path $keyDir 'signing.next.key'
if (-not (Test-Path $nextSigner)) { $nextSigner = Join-Path $keyDir 'signing.key' }
$np = [Security.Cryptography.ProtectedData]::Unprotect([IO.File]::ReadAllBytes($nextSigner), [Text.Encoding]::ASCII.GetBytes('laptap-battery-logger-signing'), 'CurrentUser')
$npKey = ([KeyTools]::Hex([KeyTools]::PublicX($np)) + ':' + [KeyTools]::Hex([KeyTools]::PublicY($np))).ToLowerInvariant()
if ($current -notcontains $npKey) { throw "The key that will sign the next release is not in src\UpdateKeys.cs. Paste the lines tools\keys.ps1 printed, then run this again." }
Write-Host 'the next release''s signing key is in this exe'

# ---- 6-8. commit + tag locally, ask before pushing, open the folder ----
git add VERSION
git commit -m "Release v$Version"
if ($LASTEXITCODE -ne 0) { throw 'git commit failed.' }
$restoreVersion = $false
git tag "v$Version"
# ---- 7-10. push, the Mac step, then (only then) a pending key rotation ----
$a = Read-Host 'Push to GitHub now? (Y/N)'
if ($a -match '^[Yy]') {
    git push origin HEAD; git push origin "refs/tags/v$Version"   # full ref: a branch may share the tag name
    if ($SkipMac) { Invoke-KeyRotation; Write-Host 'Windows-only release (-SkipMac). Macs stay on their version.' }
    else {
        $why = Invoke-MacStep $Version $rel $dir $priv $current $field $from
        if ($why) {
            Write-Warning "The Mac step didn't finish: $why"
            Write-Host "The Windows files are ready. Later: tools\release.ps1 -MacOnly $Version   (or finish Windows-only: tools\release.ps1 -SkipMac $Version)"
        } else { Invoke-KeyRotation; Write-Host "Six files ready in $dir" }
    }
} else {
    Write-Host "Not pushed. Later: git push origin HEAD; git push origin refs/tags/v$Version"
    if ($SkipMac) { Invoke-KeyRotation } else { Write-Host "The Mac step didn't run. To push and finish it: tools\release.ps1 -MacOnly $Version" }
}
Start-Process explorer.exe -ArgumentList "`"$dir`""
