# Build or publish a release

Choose what you need:

- **Just make an executable** to test locally: follow [Build the app](#1-build-the-app).
- **Publish an update** for GitHub and staff laptops: follow [Publish a release](#2-publish-a-release). This also
  builds and tests the app; you do not need to build it separately first.

Run commands in PowerShell from the repository folder. In VS Code, use **Terminal > New Terminal** to open one there.

## 1. Build the app

Run:

```powershell
powershell -ExecutionPolicy Bypass -File .\build.ps1
```

Wait for `BUILD OK`. The finished executable is:

```text
dist\Laptap Battery Logger.exe
```

The script runs the tests and checks the executable, logo, and bundled video. The executable is a local build; it
does **not** publish a GitHub release or update staff laptops. A normal build needs the two public update keys in
`src\UpdateKeys.cs`.

## 2. Publish a release

### Before you start

1. The release command checks for uncommitted changes and lists them. It asks before staging and committing all listed
   files; review the list and answer **Y** only if you want all of them included in the release.
2. Make sure the owner's signing key is available on this Windows account. If this is the first release on this PC,
   follow the key setup in [HOW-TO-RELEASE.md](./HOW-TO-RELEASE.md).
3. The release command automatically fetches tags and increments the patch number from the latest version. Use it for
   normal patch releases.

### Create the release files

Run this one command. It builds and tests the app, creates the next patch release, and asks whether to push it:

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\release.ps1
```

Leave PowerShell open and follow its prompts. After any confirmed changes are committed, the script runs the tests
and build, checks that the new app starts, signs the update files, updates `VERSION` to the selected version,
automatically increments the internal `release=` number, then creates a Git commit and matching `v` tag.

When asked `Push to GitHub now? (Y/N)`, type `Y` and press Enter. The script pushes the commit and tag. The tag
starts the **mac** workflow on GitHub (`.github/workflows/mac.yml`), which builds the Mac app, tests it on Apple
Silicon and Intel runners, and attaches `Laptap-Battery-Logger-mac.zip` to a pre-release for the tag. The script
waits for that zip (a HEAD request every minute, up to 25 minutes), checks that it was built from the tag's commit and
carries the same update keys, then writes and signs `update-mac.json` with the same key as `update.json`. A planned key
rotation happens only after that. Then it opens the release folder for the version it selected:

```text
release\v<your-version>
```

It contains these six files:

```text
Laptap-Battery-Logger.exe
update.json
update.json.sig
Laptap-Battery-Logger-mac.zip
update-mac.json
update-mac.json.sig
```

`-MacOnly <version>` resumes a tagged release from the push (push, wait, sign the Mac manifest, rotate).
`-SkipMac` makes a Windows-only release; with the version of an already tagged release it finishes that release
Windows-only.

### Upload to GitHub

1. Open the repository on GitHub and select **Releases**, then open the pre-release named like the tag and click
   **Edit**.
2. Add all six files from the opened release folder. Do not rename them.
3. Untick **Set as a pre-release** and click **Update release**.

`releases/latest` ignores pre-releases, so no laptop or Mac sees the release until this step.

The release is now available to staff laptops for self-update. If you answered `N` at the push prompt, the commit
and tag are still only on this PC; push them before creating the GitHub release.

For a major or minor release, choose that version deliberately instead of using the automatic patch increment:

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\release.ps1 X.Y.Z
```

Replace `X.Y.Z` with the new version (without a `v` prefix).

## Mac app

The Mac app is in `mac/` (Swift package: `LaptapBatteryLoggerCore` + the app). It is built only on GitHub's macOS
runners; this PC has no Swift toolchain. To make a test build without a release, open **Actions** → **mac** → **Run
workflow**; the zip is attached to the run as an artifact. `mac/bundle/make-app.sh` assembles the universal
`Laptap Battery Logger.app` (ad-hoc signed, icon from `src\laptap.ico`, video `assets\video\loop-mac.mp4`) and
zips it. The Mac reads `update-mac.json`; Windows reads `update.json`.

## Bundled video (only when replacing it)

The existing `assets\video\loop.webm` is ready to embed. If you replace the video, install FFmpeg so both `ffmpeg`
and `ffprobe` work in PowerShell, then run:

```powershell
powershell -ExecutionPolicy Bypass -File .\tools\prepare-video.ps1 -Source "C:\path\to\your-video.mp4"
```

The script writes `assets\video\loop.webm`, keeps the full video runtime (within one second of the source), and preserves
stereo audio as Opus. There is no fixed size cap on the video, executable, or signed update download. Existing installs
with older updater size caps may need a one-time manual installation of a larger release. Do not commit the original
large video unless it is needed separately.

The Mac video is made from the same source with `-Platform mac` (H.264 + AAC in `assets\video\loop-mac.mp4`).
The Windows exe never embeds it.

The current clip is Windows 7's "Wildlife" sample video (30 s). A short clip needs a higher bitrate than the script's
defaults, which are meant for a 10-minute video: both files were made with `-Kbps 1200`. The source's two black opening
frames were cut first, so the loop doesn't flash black.
