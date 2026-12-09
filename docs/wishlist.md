# Wishlist

Ideas that would make shoji more useful, none of them started. They came out of a review
of the whole codebase and of driving real pages with `shoji ctl` (December 2026, at
0.4.0). Roughly ordered by value within each group; nothing here is a promise.

## For agents (`shoji ctl`)

- **Say what an action changed.** After `click`, `fill` or `key`, reply with what
  happened: the URL changed, a dialog opened, N elements appeared or went, new errors.
  Today an agent takes a new snapshot to find out.
- **More things to wait for.** `wait` takes a selector or the page load. Add: text
  appearing (`wait --text "Saved"`), something going away (`--gone`), the URL matching,
  and the network going quiet.
- **Key combinations.** `key` sends one key. Add modifiers (`key Meta+a`, `Control+Enter`,
  `Shift+Tab`) for shortcuts, select-all and submitting forms.
- **Hover.** `hover <target>` for menus and tooltips that open on hover (the mouse
  already moves in the terminal; `ctl` has no command for it).
- **File upload.** `upload <target> <file>…` for `<input type=file>`; there is no way to
  choose a file today.
- **Screenshot of one element.** `screenshot --of <target>`: smaller pictures, fewer
  tokens for an agent that needs to see one component.
- **Snapshots inside iframes.** The snapshot lists the main frame only; embedded forms
  (payments, sign-in widgets) are invisible to it. Console and network already cover
  frames.
- **Colour scheme and device.** `--dark` / `ctl scheme dark` to check
  `prefers-color-scheme`, and a phone preset (size, user agent, touch) next to `resize`.
- **A profile that is kept.** `--profile <dir>` to keep cookies and storage between
  runs, for pages behind a login. The default stays private.
- **Cookies and storage.** Read, set and clear them from `ctl` (signing in a test user
  without going through the form).
- **Requests in more detail.** Response bodies and headers in `network`, and answering
  a request with a canned reply (testing a page against an API that isn't there).
- **Save as PDF.** `pdf <file>`, as WebKit prints it.
- **Several pages in one browser.** Tabs with names, instead of one `--name` browser per
  page.

## In the terminal

- **Find in page** (`Ctrl+F`), with matches scrolled to and highlighted.
- **Zoom** (`Ctrl +` / `Ctrl -`), remembered per site for the session.
- **Copy**: the selection to the system clipboard (OSC 52), and the current address.
- **Open a link elsewhere**: hand the link under the mouse to the system's browser.
- **Downloads**: they are not handled; save to `~/Downloads` and say so in
  the bar.
- **Tabs**, or at least a way back to the last few pages by title.
- **Linux scale**: find the screen's scale without `SHOJI_SCALE` where the terminal can
  tell (kitty's and Ghostty's size reports).

## Install and release

- **Homebrew tap** (`brew install kunalkushwaha/tap/shoji`).
- **A signed and notarized macOS binary**, so Gatekeeper doesn't stop a downloaded one.
- **AUR package** from `packaging/arch/PKGBUILD`.
- **The PKGBUILD's checksum set by the release workflow** (today: a commit after the tag).
- **One place for the version**: it is written in `Sources/shoji/main.swift` and in the
  PKGBUILD.
- **A published Docker image** (ghcr.io) instead of building it locally.

## Inside the code

- **One browser core for both platforms.** `Browser.swift` (macOS) and
  `BrowserWPE.swift` (Linux) repeat the page log, the frame loop, mouse state, dialogs
  and crash handling; a shared part with a small engine protocol under it would stop
  fixes having to be made twice.
- **`scripts/dist-linux.sh` on a Mac.** It stops at the architecture check on macOS, and
  the Arch image needs pacman's `--disable-sandbox` under x86_64 emulation. The release
  workflow builds the packages on Linux runners, so this only matters for local builds.
- **Tests for the Linux terminal path under a real terminal** (today: a fake kitty over a
  pty, the same as on macOS).
