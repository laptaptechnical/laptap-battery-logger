# How to release an update (owner)

Every copy of Laptap Battery Logger from v15 on updates itself from this repo's GitHub Releases. When it's opened and
online, it quietly downloads a new version in the background and switches to it the next time it's opened. It never
updates during a test. An update is only accepted if it is signed with one of your two keys.

You need: this PC (it holds your signing key), the repo folder, and GitHub signed in as **laptaptechnical**.

## Once: two-step sign-in for GitHub (5 minutes)

1. Sign in at github.com as **laptaptechnical**.
2. Click your picture (top right) → **Settings** → **Password and authentication**.
3. Under "Two-factor authentication", click **Enable two-factor authentication**.
4. Scan the QR code with an authenticator app on your phone (e.g. Microsoft Authenticator) and type the 6-digit code.
5. **Download the recovery codes** and keep them with the backup-key passphrase in the office safe.

## Once: make your signing keys (5 minutes)

1. Open PowerShell in the repo folder and paste: `powershell -ExecutionPolicy Bypass -File tools\keys.ps1 new`
2. Type a passphrase for the **backup** key (at least 12 characters) twice. Write it on paper; keep it in the office safe.
3. When it asks where to save the backup file, choose the **office-safe USB stick**.
4. Paste the lines it prints into `src/UpdateKeys.cs`. They are public keys and safe to share.

Your **primary** key stays on this PC, locked to your Windows user. Nobody else can sign updates.

## Each update

1. In PowerShell, run `powershell -ExecutionPolicy Bypass -File .\tools\release.ps1`.
   It automatically picks the next patch version. If there are uncommitted changes, it lists them and asks before
   staging and committing all of them. Review the list carefully; answer **Y** only if all listed files belong in
   the release. Then it builds and tests everything, signs the release, checks the signature with the new exe, saves
   the version and tags the release.
2. It asks **"Push to GitHub now? (Y/N)"**. Type **Y** and press Enter.
3. It shows **"Waiting for the Mac build… (GitHub, about 10 minutes)"**. Leave PowerShell open. GitHub builds the Mac
   app and puts it on a release marked "Pre-release". The script then downloads it, checks it and signs it.
4. A folder opens with six files: `Laptap-Battery-Logger.exe`, `update.json`, `update.json.sig`,
   `Laptap-Battery-Logger-mac.zip`, `update-mac.json`, `update-mac.json.sig`.
5. **If Microsoft Defender flags the exe:** submit that exact release file (repeat for any later release that gets
   flagged):
   1. Open https://www.microsoft.com/en-us/wdsi/filesubmission and sign in with a Microsoft account.
   2. Choose **Software developer**, then **Microsoft Defender Antivirus**.
   3. Click **Browse** and pick `Laptap-Battery-Logger.exe` from that folder.
   4. Choose **Incorrectly detected as malware/malicious** (or "not detected" if nothing was flagged yet) and write:
      "In-house battery test tool for Laptap Enterprises. Updates itself from our public GitHub releases."
   5. Click **Continue**, then **Submit**. Microsoft answers by email, usually within a few days.
6. On https://github.com/laptaptechnical/laptap-battery-logger click **Releases**.
7. Open the release named like the version (it says **Pre-release**) and click **Edit** (the pencil).
8. Drag the six files from the opened folder into the box at the bottom. If GitHub asks about the Mac zip that is
   already there, replace it (it is the same file).
9. Untick **Set as a pre-release**, then click **Update release**. Done.
10. **Mac stick:** copy `Laptap-Battery-Logger-mac.zip` onto the USB stick next to the Windows exe.

### If the Mac step doesn't finish

- **You typed N at "Push to GitHub now?":** it says "The Mac step didn't run". When you're ready, run
  `powershell -ExecutionPolicy Bypass -File .\tools\release.ps1 -MacOnly 15.5.0` (your version). It asks to push,
  then waits for the Mac build and signs it.
- **It says "The Mac step didn't finish":** the Windows files are ready. Open **Actions** on GitHub and look at the
  "mac" run. When it's fixed, run the same `-MacOnly` command. To release for Windows only, run
  `powershell -ExecutionPolicy Bypass -File .\tools\release.ps1 -SkipMac 15.5.0` (your version) and publish only the
  three Windows files. Macs stay on their version.
- A planned key change waits until one of those finishes, so both manifests are signed with the same key.

## First time on a Mac

1. Copy `Laptap-Battery-Logger-mac.zip` onto the stick, open the stick in Finder and double-click the zip.
2. Double-click **Laptap Battery Logger**.
3. If the Mac says it "can't be opened", follow [MAC-FIRST-OPEN.md](./MAC-FIRST-OPEN.md).

## If something goes wrong

- A logger that can't update keeps running its old version and tries again next time.
- Hover over the version number at the top right of the logger to see why it didn't update (e.g. "Folder is read-only"
  on a locked stick, "Clock is wrong" on a laptop with a flat clock battery).
- **A stick shows a file ending in `.exe.old` and no logger:** right-click it → **Rename** → remove `.old` so it is
  `Laptap Battery Logger.exe` again. (This only happens if a stick was pulled out in the split second of switching.)
- If an antivirus flags the exe: don't turn the antivirus off. Restore the file from quarantine and note
  which antivirus flagged it and what it said.
- If Smart App Control blocks the exe, don't disable it or ask staff to bypass it. The release executable is currently
  not Authenticode-signed; the signature on `update.json` only verifies the app's self-update metadata. A trusted
  Authenticode code-signing certificate is the long-term way to establish publisher identity, though it cannot
  guarantee that every warning disappears immediately.

## Keys: change, loss, theft

The logger trusts two keys at a time: your **primary** (this PC) and your **backup** (office-safe USB + passphrase).

| What happened | Run | Then |
|---|---|---|
| **Planned change** (primary is fine) | `tools\keys.ps1 rotate` | Paste the printed lines into `src/UpdateKeys.cs`; they go into the next release. Release as usual: it is signed with the current key, and after it the new key takes over by itself. |
| **Primary lost** (Windows profile reset, PC died, new PC) | `tools\keys.ps1 recover` (pick the backup file, type its passphrase) | Paste the printed lines into `src/UpdateKeys.cs`. The next release is signed with the **backup** (it asks for the passphrase) and carries {backup, new primary}. Later, you may run `tools\keys.ps1 roll-backup` to make a fresh backup for the release after. |
| **Primary stolen** | `tools\keys.ps1 stolen` | As "lost", and the next release number jumps by 500 so anything the thief signed is superseded. Also change the GitHub password: a thief needs the GitHub account too to publish anything. |
| See the current public keys again | `tools\keys.ps1 public` | — |

Keys never go into the repo (`*.key` is ignored). The backup file is useless without its passphrase.
