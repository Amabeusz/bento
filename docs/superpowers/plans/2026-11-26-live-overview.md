# Live Window Overview Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Thumbnails in the F3 / ctrl+↑ overview update live while it is open.

**Architecture:** `OverviewManager` keeps the one-shot screenshot as the first frame, then runs one `SCStream` per shown window and pushes each frame into `OverviewView.setImage`. Streams stop in `close()`. AppKit target only; BentoCore untouched.

**Tech Stack:** Swift 6.2, AppKit, ScreenCaptureKit (macOS 14+).

**Spec:** `docs/superpowers/specs/2026-11-26-live-overview-design.md`

## Global Constraints
- macOS 14+ (`platforms: [.macOS(.v14)]`); only APIs available on 14.
- No change to layout, keys, click, selection, `World::overview`, `overviewGrid`, `overviewNeighbor`.
- Without Screen Recording permission (`CGPreflightScreenCaptureAccess()` false): no streams, placeholder as today.
- Frame interval ≈ 1/10 s; stream size = thumbnail rect × max `backingScaleFactor`.

## Review Focus
- Overview closed while streams are still starting (async `startCapture`) → stream must not keep running after close.
- Window closed while overview open → its stream stops with an error; no crash, last frame stays.
- Reopening overview quickly (toggle twice) → old streams stopped, no frames land in the new panels from old streams.
- Parked window of a hidden workspace (Claude Code in a terminal) → frames keep arriving (spec risk).
- Many windows (9+) → CPU stays reasonable; redraw only the changed thumbnail.

The `bento` target has no test target; all of the above are manual checks in Task 1 Step 3.

---

### Task 1: Live streams in OverviewManager

**Files:**
- Modify: `Sources/bento/Render/OverviewWindow.swift`

**Interfaces:**
- Produces: `OverviewManager.close()` also stops streams; `OverviewView.setImage(_:for:)` invalidates only that thumbnail's rect.

- [ ] **Step 1: Add a stream owner** — a private `final class ThumbnailStream: NSObject, SCStreamOutput, SCStreamDelegate` holding one `SCStream`, converting each `.screen` sample buffer with status `.complete` to `CGImage` (via `CIContext`/`CVPixelBuffer`) and calling back on the main actor with `(WindowID, CGImage)`. `stop()` calls `stopCapture`.
- [ ] **Step 2: Wire it in `OverviewManager`** — after the screenshot in `capture()`, start one `ThumbnailStream` per wanted window with `minimumFrameInterval = CMTime(value: 1, timescale: 10)`, size from that window's thumbnail rect × scale, `showsCursor = false`, `ignoreShadowsSingleWindow = true`, `queueDepth = 3`. Keep them in `streams`; `close()` stops and clears them. Guard against frames/starts after close with a generation counter.
- [ ] **Step 3: Build and check manually**
  Run: `swift build` → builds clean; `scripts/test.sh` → all pass; `scripts/build-app.sh`, run the app, put Claude Code working in a terminal on a hidden workspace, press ctrl+↑: thumbnail moves; Esc stops streams (no CPU from bento afterwards); Review Focus items above.
- [ ] **Step 4: Update KB** — `.claude/kb/bento-podglad-okien-pod-f3.md` new dated section (live streams, contract "zrzuty raz przy otwarciu" replaced), INDEX hook.
