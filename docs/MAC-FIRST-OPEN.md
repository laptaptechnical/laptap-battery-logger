# Opening Laptap Battery Logger on a Mac the first time

The Mac app isn't notarized by Apple, so a Mac may refuse it the first time. This usually happens only when the zip
was downloaded or AirDropped. A copy straight from the USB stick normally opens with a double-click.

## Normal start

1. Plug in the USB stick and open it in **Finder**.
2. Double-click **Laptap-Battery-Logger-mac.zip**. An app called **Laptap Battery Logger** appears next to it.
3. Double-click **Laptap Battery Logger**. The logger window opens.

## If it says "can't be opened"

Check the Mac's version first:  → **About This Mac**.

### macOS 12, 13 or 14

1. Click **OK** (or **Cancel**) on the message.
2. Hold **Control** and click **Laptap Battery Logger**.
3. Click **Open** in the menu.
4. Click **Open** in the box that appears. The logger opens, and from now on a double-click is enough.

### macOS 15 or newer

1. Click **Done** on the message.
2. Open  → **System Settings** → **Privacy & Security**.
3. Scroll down to the **Security** part. You'll see "Laptap Battery Logger was blocked…".
4. Click **Open Anyway**.
5. Type the Mac's password and click **OK**.
6. Click **Open Anyway** once more. The logger opens, and from now on a double-click is enough.

## Laptap Diagnostics on a Mac

**Execute Laptap Diagnostics** opens **Terminal**, downloads Laptap Diagnostics and runs it. It may ask for the Mac's
password; type it (nothing shows while you type) and press Return. When it finishes, Terminal says "Press Return to
close this window." If the download fails, Terminal says so, and the logger shows "Laptap Diagnostics didn't start."
with a **Try again** button.

## Closing

Clicking the red close button during a test asks **"Test still running. Keep logging in the background?"**

- **Keep logging** hides the window; the test continues. Click the logger in the Dock to see it again.
- **Stop test** ends the test and saves the report.
