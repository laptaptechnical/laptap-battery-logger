# tools/size-gates.ps1 — v16 §6 (I1, I2): the build's size gates, in one place (build.ps1 calls it; tests call it too).
# Reports the packaged video / executable sizes. There is intentionally no fixed size limit.
param(
    [Parameter(Mandatory = $true)][string]$Exe,
    [string]$Video,
    [long]$MaxVideo = [long]::MaxValue,
    [long]$MaxExe = [long]::MaxValue
)
$ErrorActionPreference = 'Stop'
if ($Video) {
    $v = (Get-Item -LiteralPath $Video).Length
    if ($v -gt $MaxVideo) { throw "video is $v bytes (optional cap: <= $MaxVideo)" }
    Write-Host "video $(Split-Path -Leaf $Video) = $v bytes"
} else { Write-Host 'no packaged video (the player shows the logo still + Open file)' }
$e = (Get-Item -LiteralPath $Exe).Length
if ($e -gt $MaxExe) { throw "exe is $e bytes (optional cap: <= $MaxExe)" }
Write-Host "exe $(Split-Path -Leaf $Exe) = $e bytes"
