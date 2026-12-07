# Marketplace submission — petealeon.router

Submitted on **2026-09-29** as
[omacom/omarchy-plugin-marketplace#9263](https://github.com/omacom/omarchy-plugin-marketplace/issues/9263)
(v1.4.3). Automated validation **passed**; the maintainer's security review
found two file-safety blockers, which were fixed and the submission re-run for
a fresh validation + review (see "Review round" below).

Status: **listed on 2026-10-01** as
<https://omarchyplugins.com/plugin.html?id=petealeon.router>, now serving
**v1.4.4** at commit `1dc88a4`, verification method `maintainer-reviewed`.
This file is the only place that tracks marketplace status — the README
deliberately says nothing about it, so a reader's first impression of the
plugin is the plugin rather than its distribution.

## Checklist (all must be true before submitting)

- [x] Repository is **public** on GitHub
- [x] `manifest.json` is at the repository root and passes `omarchy plugin validate`
- [x] `scripts/check-manifest.py` passes (run: `python3 scripts/check-manifest.py`)
- [x] README and LICENSE (MIT) are at the repository root, and the manifest
      declares `license`/`homepage`/`repository`/`keywords`
- [x] `selftest` passes: `python3 assets/omarchy-router selftest`
- [x] `node scripts/model-test.js` passes
- [x] Install/removal is safe: `install.sh` gains `--remove`/`--purge`
- [x] No symlinks in the repository; no secrets; ID not in the `omarchy.*` namespace
- [x] README documents the data the plugin writes, where, and how to remove it
- [x] The commit being submitted is tagged (`v1.4.3`) and pushed — **do this
      last**, after the checklist above passes on that exact tree

## Suggested listing

**Repository URL:** https://github.com/petealeon/audio-router
As submitted in [#9263](https://github.com/omacom/omarchy-plugin-marketplace/issues/9263).

**Category:** Widgets

**Tags:** `bar`, `quickshell`, `media` (lowercase, as submitted; the form's
fixed options — no audio tag exists yet — **"Audio"** was suggested, reviewers
decide on it)

**Name:** Audio Router

**Author:** petealeon

**Version:** 1.4.3

**Description (short):**
`Persistent per-app audio routing: link any app to any output from a
two-column patchbay widget, by mouse or keyboard. Pins survive reboots and are
reasserted live by a self-healing watcher that polls fast only while audio is
playing. Bluetooth rules follow the device rather than PipeWire's unstable
profile index, so a headset that reconnects as a different profile stays
routed; a disconnected device is still shown by name.`

**What it touches:** reads `pactl`; writes `~/.config/omarchy/router-rules.json`
(your pins) and `~/.config/omarchy/petealeon-router.json` (on/off preference and
a cache of Bluetooth device names and MACs), both mode `0600`. No network
access. `bluetoothctl` is optional and used only to resolve a MAC to a name.
`./install.sh --purge` removes both files.

**Manifest (already in the repo):**
```json
{
  "schemaVersion": 1,
  "id": "petealeon.router",
  "name": "Audio Router",
  "version": "1.4.3",
  "author": "petealeon",
  "description": "Persistent per-app audio routing: link any app to any output from a dedicated two-column patchbay widget",
  "license": "MIT",
  "homepage": "https://github.com/petealeon/audio-router",
  "repository": "https://github.com/petealeon/audio-router",
  "keywords": ["audio", "routing", "pipewire", "pulseaudio", "bluetooth", "bar-widget", "patchbay"],
  "kinds": ["bar-widget"],
  "entryPoints": { "barWidget": "BarWidget.qml" },
  "barWidget": {
    "displayName": "Audio Router",
    "description": "Two-column patchbay for routing apps to outputs, with persistent pinned rules",
    "category": "Info",
    "defaultSection": "right",
    "allowMultiple": false
  }
}
```

Copied from the repository's `manifest.json` — re-check it with
`python3 scripts/check-manifest.py` if in doubt, since this block is meant to
be a paste and a paste is only correct if it matches the file.

## Review rounds

### Round 1 (commit `7fb8009`)

Automated validation **passed**; the security baseline posted
`review-required` and the maintainer's review found **two file-safety
blockers**:

- `assets/omarchy-router`: `write_rules()` (and the same pattern in
  `modify_state()`) wrote to a predictable `*.tmp` path with a plain
  `open("w")`, which follows a pre-placed symlink and truncates its target.
  Both now write through an exclusively-created `mkstemp` temp file in the same
  directory (fsynced) and atomically rename over the target; a failed write
  cleans its temp up.
- `install.sh`: `drop_legacy` and `remove` deleted a plugin directory on a
  name/path match alone, without verifying it was this plugin's install.

Also added: a root `preview.png` (the validation bot had fallen back to its
placeholder preview).

### Round 2 (commit `6ab1487`)

Validation and the security baseline re-ran clean on the fixed commit; the
maintainer **confirmed the store-write fix** but found **two more blockers**,
both inside the legacy-id cleanup:

- `install.sh` still removed the whole legacy directory on its manifest id,
  including user-added or modified files, without a separate cleanup decision.
- The shell-layout fallback wrote `shell.json` through a predictable
  `shell.json.router.tmp.<pid>` redirect, following a symlink and truncating
  its target.

**Resolution: delete the legacy code rather than make it safer.** The
superseded `peter.router` id existed only to upgrade machines that had
installed it before v1.3.0; it was never a marketplace listing, so the
published plugin has no second id to reconcile. Removing `LEGACY_IDS` /
`drop_legacy` removes both blockers at the source — the installer can no
longer delete a directory it did not put there, and has no shell-side temp
write at all. The one remaining `rm -rf` is the explicit `--remove`/`--purge`
path, still gated on the directory's `manifest.json` declaring
`petealeon.router`. `install.sh` dropped from 180 to 117 lines.

### Round 3 (commit `1853f62`)

The maintainer confirmed **both installer blockers fixed** and raised one new
blocker, this time in the panel rather than the installer:

- A paired Bluetooth device's **advertised name** reaches a `Text` that kept
  QML's default `textFormat: Text.AutoText`. An `<img src="http://…">` in that
  name made the panel issue an HTTP request — against the documented
  no-network behaviour (`README.md`, "Private").

**Resolution: fix the render boundary, not the source.** The untrusted path is
`bluetooth_labels()` (`assets/omarchy-router`) → `sinkLabels` → `buildRows()`
labels an offline output from it (app rows are named from pactl's
`application.name`, equally untrusted). Escaping in the helper would corrupt both
the label and the cached state file, and would still need repeating for every
other name-bearing site. Every `Text` in `Panel.qml` that binds a label is now
pinned to `Text.PlainText` and shows the name verbatim.

Two selftest source guards hold it: every `Text` block with a `text:` binding
must declare `Text.PlainText`, and no `Text` anywhere in `Panel.qml` may name
`AutoText`/`RichText`/`StyledText`. Both were verified to fail when the pattern
is reintroduced (reverting the cited line, flipping one block back to
`AutoText`, and stripping every `textFormat`).

Each fix carries selftest source guards, so a regression fails
`python3 assets/omarchy-router selftest`; the guards were verified to fail
when each pattern is reintroduced.

After each fix round the `v1.4.3` tag was moved onto the fixed tree (no
version bump — still pre-publication) and the issue was re-edited to re-run
validation on the new commit; then a maintainer approves and lists it.

## Updates

### v1.4.4 (2026-11-02)

- Fixed the panel opening on the opposite side of the screen after Omarchy 4.5
  changed the bar surface to span the whole monitor (see `CHANGELOG.md`).
- Submitted through the same verification form, choosing **Verify and publish a
  newer upstream commit** with the full `v1.4.4` commit SHA. The listed v1.4.3
  snapshot stays live until the new commit passes compatibility validation, the
  Automated Security Baseline review, and promotion.
- `v1.4.3` is a published snapshot: its tag is not moved again.

### v1.4.5 (2026-12-07)

- Fixed the v1.4.4 snapshot's two Omarchy 4.5 / 4.6 compatibility findings:
  `Panel.qml` now qualifies every theme colour as `Commons.Color.*` so Qt 6.12
  cannot shadow it (`qt612-unqualified-color`), and `BarWidget.qml` handles
  vertical bars via `root.vertical` / `root.barSize`
  (`bar-widget-no-vertical-support`). See `CHANGELOG.md`.
- The marketplace's published static checker (<https://plugins.omarchy.org/publish>)
  reports **compatible — 0 errors, 0 warnings** for this tree, where the v1.4.4
  snapshot reported 1 error + 1 warning.
- Submitted through the same verification form, choosing **Verify and publish a
  newer upstream commit** with the full `v1.4.5` commit SHA. The listed v1.4.4
  snapshot stays live until the new commit passes compatibility validation, the
  Automated Security Baseline review, and promotion.
- `v1.4.4` is a published snapshot: its tag is not moved again.

## After submitting

- The automated validation scans the exact commit SHA; then a maintainer
  approves and lists it.
- When you push a newer release, request an update via the marketplace's
  "verify and publish a newer upstream commit" flow.
- Bump `manifest.json` **and** the `version` property in `BarWidget.qml`
  together. `scripts/check-manifest.py` fails when they disagree — that check
  exists because they were previously kept in sync by hand and had already
  drifted once.
