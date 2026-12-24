# Apple Music for Windows — Album Track Off-by-One Fix

Fixes the Apple Music for Windows bug where clicking a track on a streaming album plays the **previous track** (`track N - 1` instead of `track N`), forcing you to click one row below.

Zero external dependencies: uses only built-in Windows PowerShell and a small C# 5 PE64 patcher (`src/PePatcher.cs`).

> **Note:** This project (both the reverse-engineering investigation and the patcher/updater code) was **vibe-coded** with AI assistance. It is intentionally small, readable, and dependency-free — feel free to review every file in `src/` before running it.

## Root Cause

The UI (`AppleMusic.exe`) sends the exact clicked track index to `AMPLibraryAgent.exe`. The off-by-one bug is inside `AMPLibraryAgent.exe` (`StoreFeedTrackList`):

1. When you click a track on a streaming album, `StoreFeedTrackList::Init` inserts a placeholder item at `mTracks[0]` and starts async item resolution.
2. `PlayQueue` immediately calls `GetNextItem()` and begins playing the placeholder.
3. When async resolution finishes *after* the placeholder has already started, `StoreFeedTrackList::OnResolved` appends all album tracks after index `0` and calls `StoreFeedTrackList::AfterResolved`.
4. `AfterResolved` calls `vtable[+0xe0]` (`SeekBeforeStartItem`), which calls `GetStartItemIndex()` and then `vtable[+0xf0]` (`SetBeforeStartIndex(idx)`), setting:
   ```text
   mCurrentIndex = MapIndex(idx) - 1
   ```
   That `- 1` convention is meant for `GetNextItem()`, which increments `mCurrentIndex` before reading.
5. Immediately afterward, `AfterResolved` notifies `PlayQueue` -> `Controller::OnQueueFeederLoaded`, which calls `Controller::SkipBy(delta = 0)` -> `GetCurrentItem()` **without** incrementing `mCurrentIndex`. It therefore plays `mTracks[startIndex - 1]` (the previous song), and `OnItemStartedPlaying` then removes the placeholder at index `0`.

This explains why the bug only affects streaming albums when resolution finishes after the placeholder starts (not Favorite Songs or already-cached tracks), and why `SeekBeforeStartItem` must **not** be changed globally (`GetNextItem()` legitimately depends on the `- 1` behavior).

## How the Fix Works

`src/PePatcher.cs` applies a minimal, dynamic PE64 patch to `AMPLibraryAgent.exe` with no hardcoded RVAs or vtable offsets:

1. **Locate `SeekBeforeStartItem`** in `.text` via an AOB byte pattern and confirm it in `.rdata` by verifying the adjacent vtable slots (`[+0] = SeekBeforeStartItem`, `[+8] = SetCurrentIndex`, `[+16] = SetBeforeStartIndex`, where `SetBeforeStartIndex` contains `lea edx, [rax - 1]` / `8D 50 FF` and `SetCurrentIndex` does not).
2. **Locate `StoreFeedTrackList::AfterResolved`** in `.text` via AOB byte pattern and verify the call site invokes `SeekBeforeStartItem`.
   - If it already points to our relocated stub, returns `AlreadyPatched`.
   - If Apple changed or fixed that call site, returns `UpstreamFixedOrChanged` and aborts without modifying your install.
3. **Create a 44-byte `SeekToStartItem` stub** in 16-byte aligned zero slack at the end of `.text`: identical to `SeekBeforeStartItem`, except it calls `SetCurrentIndex` instead of `SetBeforeStartIndex`. Bump `.text` `VirtualSize`.
4. **Redirect only `AfterResolved`'s call site** to `SeekToStartItem` (`call rel32; nop`), leaving `GetNextItem()` and all other callers untouched.
5. **Register the stub's `.pdata` unwind entry** (`RUNTIME_FUNCTION`) in strictly sorted order, reusing `SeekBeforeStartItem`'s unwind info since the prologue is identical. Update `.pdata` `VirtualSize` and `DataDirectory[3].Size`.
6. **Strip the invalidated Authenticode directory** (`DataDirectory[4]`) at EOF and **recompute the PE optional header `CheckSum`**.

Because Windows 11 Process Trust Labels and `AppxMetadata\CodeIntegrity.cat` block in-place modification inside `C:\Program Files\WindowsApps`, `src/Patch-AppleMusic.ps1` copies the package to `%LOCALAPPDATA%\AppleMusicTrackFix\App`, removes the Store signature files (`AppxSignature.p7x`, `AppxBlockMap.xml`, `AppxMetadata\CodeIntegrity.cat`), grants read/execute permissions to the locale-independent AppContainer SIDs (`*S-1-15-2-1`, `*S-1-15-2-2`), preserves your app data, and registers the patched package via Windows Developer Mode (`Add-AppxPackage -Register`).

## Quick Start

1. Download or clone this repository.
2. Double-click **`install.cmd`**, or run from PowerShell:
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\src\Patch-AppleMusic.ps1 -Action Install -EnableAutoUpdate
   ```
3. Accept the UAC prompt if Windows Developer Mode is not already enabled.

## How to Compile

### Option 1: No compilation needed (default)

`src/Patch-AppleMusic.ps1` compiles `src/PePatcher.cs` in memory on the fly using Windows PowerShell's built-in `Add-Type`. You do not need Visual Studio, .NET SDK, or any external tools.

### Option 2: Compile a standalone `PePatcher.exe`

`src/PePatcher.cs` is strictly C# 5 and compiles with the built-in .NET Framework 4 compiler included with Windows:

```powershell
C:\Windows\Microsoft.NET\Framework64\v4.0.30319\csc.exe /target:exe /optimize+ /out:PePatcher.exe src\PePatcher.cs
```

Run it directly on any unpatched `AMPLibraryAgent.exe`:

```powershell
.\PePatcher.exe .\AMPLibraryAgent.exe .\AMPLibraryAgent.patched.exe
```

Exit codes: `0` = `Patched` or `AlreadyPatched`, `3` = `UpstreamFixedOrChanged`, `2` = bad arguments, `1` = error.

## Updating & Auto-Update

Developer Mode packages are no longer updated by the Microsoft Store. `src/StoreClient.ps1` queries Microsoft's official FE3 endpoint for product `9PFHDD62MXS1`, downloads the latest `.msixbundle`, verifies its Microsoft SHA-1 `FileDigest`, extracts the `x64` `.msix`, and re-applies the patch dynamically.

- **Manual update**: double-click **`update.cmd`**, or run:
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File .\src\Patch-AppleMusic.ps1 -Action Update
  ```
- **Check installed vs. latest Store version**:
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File .\src\Patch-AppleMusic.ps1 -Action Check
  ```
- **Manage the per-user auto-update task** (runs at logon + weekly when Apple Music is closed):
  ```powershell
  powershell -NoProfile -ExecutionPolicy Bypass -File .\src\Patch-AppleMusic.ps1 -Action EnableAutoUpdate
  powershell -NoProfile -ExecutionPolicy Bypass -File .\src\Patch-AppleMusic.ps1 -Action DisableAutoUpdate
  ```

Update logs are written to `%LOCALAPPDATA%\AppleMusicTrackFix\updater.log`.

## Reverting to the Official Store App

Double-click **`uninstall.cmd`**, or run:

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\src\Patch-AppleMusic.ps1 -Action Uninstall
```

This removes the scheduled task, uninstalls the Developer Mode registration, keeps a backup of your app data in `%LOCALAPPDATA%\AppleMusicTrackFix\AppDataBackup`, and opens the Apple Music page in the Microsoft Store so you can reinstall the official version.

## Tests

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\tests\Test-Patcher.ps1
```

Checks `PePatcher.cs` compilation, exact byte-for-byte SHA-256 parity against the verified patch on `1.1795.15106.0`, idempotency (`AlreadyPatched`), upstream-fix detection (`UpstreamFixedOrChanged`), live Microsoft Store FE3 lookup, and `-Action Check`.

## Notes

- Verified on `AppleInc.AppleMusicWin` `1.1795.15106.0` (Windows 11 x64).
- All user data, logs, backups, and staged app files live under `%LOCALAPPDATA%\AppleMusicTrackFix`.
- This project is not affiliated with or endorsed by Apple Inc. or Microsoft. No proprietary binaries are included in this repository.

## License

[MIT](LICENSE)
