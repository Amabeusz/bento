# Live window overview (F3 / ctrl+↑) — design

## Intent
Run several Claude Code sessions on separate workspaces, open the overview and see at a glance which one is still working and which one has stopped — by watching the thumbnails move. Bento infers nothing about the sessions; the overview just shows live content instead of a still frame.

## Goals
- Thumbnails in the existing overview update live while it is open.
- Opening stays instant (first frame as today).

## Non-goals
- No status detection, badges or hooks.
- No change to layout (one thumbnail per window, workspace number, title), keys, click, selection or BentoCore.
- No per-workspace "mini screen" view.

## Approaches
- **SCStream per window (picked):** smooth (~10 fps), one stream per thumbnail, output sized to the thumbnail × backing scale. Similar cost to polling, real motion.
- Screenshot every ~1 s: simplest change to `capture()`, but choppy and each shot is a full capture round trip.
- Per-workspace mini screens: not requested; with one session per workspace it looks the same.

## Design
- `OverviewManager.show` keeps the one-shot screenshot as the first frame.
- Then starts one `SCStream` per shown window (`SCContentFilter(desktopIndependentWindow:)`), `minimumFrameInterval` ≈ 1/10 s, width/height = thumbnail rect × max backing scale, no cursor, no shadow. Each frame → `CGImage` → `OverviewView.setImage`, redrawing only that thumbnail's rect.
- `close()` stops all streams (Esc, pick, click on background, toggle).
- Without Screen Recording permission: unchanged (icon + title placeholder), no streams.

## Risk
Windows of hidden workspaces are parked in a screen corner with 1 pt visible. An app may stop redrawing when it considers itself occluded, so its stream would deliver no new frames. Check first with a terminal running Claude Code on a hidden workspace; if it freezes, stop and bring it back to the user before building the rest.

## Left to the builder
Exact frame interval, stream queue, how frames are converted to `CGImage`.
