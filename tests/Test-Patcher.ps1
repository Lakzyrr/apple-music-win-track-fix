param(
    [string]$OriginalBinary,
    [string]$ExpectedPatchedSha256 = 'E1D42E5143927047D413958F011F5D3F917F58FFAC45A99F3051E0153446B968'
)

$ErrorActionPreference = 'Stop'

$RepoRoot = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$SrcDir = Join-Path $RepoRoot 'src'

if (-not $OriginalBinary) {
    $fallback = Join-Path $env:USERPROFILE 'AppleMusicPatch\AMPLibraryAgent.exe.orig'
    if (Test-Path $fallback) {
        $OriginalBinary = $fallback
    } else {
        $pkg = Get-AppxPackage -Name 'AppleInc.AppleMusicWin' -ErrorAction SilentlyContinue
        if ($pkg) {
            $OriginalBinary = Join-Path $pkg.InstallLocation 'AMPLibraryAgent.exe'
        }
    }
}

if (-not $OriginalBinary -or -not (Test-Path $OriginalBinary)) {
    throw 'Could not locate AMPLibraryAgent.exe to test. Pass -OriginalBinary <path>.'
}

Write-Host '=== 1. Compile PePatcher.cs ==='
Add-Type -Path (Join-Path $SrcDir 'PePatcher.cs')
Write-Host 'PASS: PePatcher.cs compiled cleanly.'

$tmpDir = Join-Path $env:TEMP ('am-patch-test-' + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null

try {
    $patchedPath = Join-Path $tmpDir 'AMPLibraryAgent.patched.exe'
    $repatchedPath = Join-Path $tmpDir 'AMPLibraryAgent.repatched.exe'
    $fixedSrcPath = Join-Path $tmpDir 'AMPLibraryAgent.fixed.exe'
    $fixedOutPath = Join-Path $tmpDir 'AMPLibraryAgent.fixed.out.exe'

    Write-Host '=== 2. Patch original binary & check exact SHA-256 parity ==='
    $res1 = [AppleMusicTrackFix.PePatcher]::PatchFile($OriginalBinary, $patchedPath)
    Write-Host "Status=$($res1.Status) CheckSum=0x$($res1.NewCheckSum.ToString('X')) SHA256=$($res1.PatchedSha256)"
    if ($res1.Status -ne [AppleMusicTrackFix.PatchStatus]::Patched) {
        throw "Expected Patched, got $($res1.Status): $($res1.Message)"
    }
    if ($ExpectedPatchedSha256 -and $res1.PatchedSha256 -ne $ExpectedPatchedSha256) {
        throw "SHA-256 mismatch: expected $ExpectedPatchedSha256, got $($res1.PatchedSha256)"
    }
    Write-Host 'PASS: Exact byte-for-byte SHA-256 parity verified.'

    Write-Host '=== 3. Idempotency check (re-patch already patched binary) ==='
    $res2 = [AppleMusicTrackFix.PePatcher]::PatchFile($patchedPath, $repatchedPath)
    Write-Host "Status=$($res2.Status) Message=$($res2.Message)"
    if ($res2.Status -ne [AppleMusicTrackFix.PatchStatus]::AlreadyPatched) {
        throw "Expected AlreadyPatched, got $($res2.Status)"
    }
    Write-Host 'PASS: AlreadyPatched detected.'

    Write-Host '=== 4. Upstream-fix detection ==='
    # Simulate Apple changing call [rax + 0xe0] to call [rax + 0xe8] at AfterResolved callsite.
    $bytes = [System.IO.File]::ReadAllBytes($OriginalBinary)
    $callsiteFileOff = $res1.AfterResolvedCallsiteRva - 0xC00
    if ($bytes[$callsiteFileOff] -ne 0xFF -or $bytes[$callsiteFileOff + 1] -ne 0x90 -or $bytes[$callsiteFileOff + 2] -ne 0xE0) {
        throw 'Unexpected original bytes at AfterResolved callsite.'
    }
    $bytes[$callsiteFileOff + 2] = 0xE8
    [System.IO.File]::WriteAllBytes($fixedSrcPath, $bytes)
    $res3 = [AppleMusicTrackFix.PePatcher]::PatchFile($fixedSrcPath, $fixedOutPath)
    Write-Host "Status=$($res3.Status) Message=$($res3.Message)"
    if ($res3.Status -ne [AppleMusicTrackFix.PatchStatus]::UpstreamFixedOrChanged) {
        throw "Expected UpstreamFixedOrChanged, got $($res3.Status)"
    }
    Write-Host 'PASS: UpstreamFixedOrChanged detected.'

    Write-Host '=== 5. Microsoft Store FE3 release lookup ==='
    . (Join-Path $SrcDir 'StoreClient.ps1')
    $rel = Get-LatestAppleMusicRelease
    Write-Host "Version=$($rel.Version) SizeMB=$([Math]::Round($rel.SizeBytes / 1MB, 1)) SHA1=$($rel.Sha1Base64)"
    if ([version]$rel.Version -lt [version]'1.1795.15106.0') {
        throw "Unexpected Store version: $($rel.Version)"
    }
    if ($rel.Url -notmatch 'delivery\.mp\.microsoft\.com' -or -not $rel.Sha1Base64) {
        throw 'Invalid release metadata returned by FE3.'
    }
    Write-Host 'PASS: FE3 lookup verified.'

    Write-Host '=== 6. CLI -Action Check ==='
    & (Join-Path $SrcDir 'Patch-AppleMusic.ps1') -Action Check
    Write-Host 'PASS: CLI check verified.'

    Write-Host ''
    Write-Host 'ALL TESTS PASSED.'
} finally {
    if (Test-Path $tmpDir) {
        Remove-Item -Path $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
