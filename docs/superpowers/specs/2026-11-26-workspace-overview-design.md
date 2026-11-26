# Workspace overview (ctrl+cmd+↑) — design

## Intent
See all non-empty workspaces at once as mini screens with their windows in place, live, e.g. 9 Claude Code sessions on 9 workspaces.

## Goals / non-goals
- New view next to F3 / ctrl+↑ (which stay unchanged). Empty workspaces skipped.
- No status detection; live content only (same streams as F3).

## Approaches
- **Mode of the existing overview (picked):** same panels, streams, keys; only layout, hit-testing and drawing differ. Least code.
- Separate manager/panel: duplicates streams, keys and panels.

## Design
- Dispatcher `workspaceoverview` → `Action.workspaceOverview` → `SideEffect.toggleWorkspaceOverview`. Default bind `CTRL SUPER, up`; palette "Workspace overview"; Settings → Tools. User's existing bento.conf gets the line added by hand.
- Per monitor: one cell per non-empty workspace of that monitor (`World::overview` grouping), cells laid out with `overviewGrid`, each with the monitor's usable-area proportions; windows at their layout frames scaled into the cell (BentoCore `workspaceOverviewTiles`). Workspace number badge in the cell corner; icon + title strip inside each window.
- Arrows move between workspaces; Return / click on cell background → go to workspace (as clicking the number on the island); click on a window → focus that window. Esc / same shortcut closes; the other overview shortcut switches mode.
