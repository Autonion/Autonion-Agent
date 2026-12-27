# Portable scroll and false-failure fixes — October 1, 2026

The supplied logs showed the saved IDE window being activated even when the user had arranged a browser underneath the saved points. They also showed wheel input followed by a second accessibility scroll and a `no_movement` failure solely because a large parent PaneControl stayed at 0%. The user's visible movement contradicts that interpretation of the parent metric.

## Changes

- New screen-point nodes default to **Any app at screen position**. Recording skips window/panel capture; execution ignores any old saved binding and resolves the app under the midpoint at run time. The resulting runtime binding is temporary and is never persisted to the node.
- **Recorded app** remains available. Older bound nodes migrate to this option, and selecting it without a captured window requires a fresh pick. JSON save/load, duplication, and reversing the arrow preserve the selected scope.
- Raw wheel-count mode sends the requested count once, including when a stale ancestor reports 0% or 100%. It neither invokes an extra UIA scroll nor reports no movement solely from that value. Unknown movement is informational; input and target failures remain failures.
- Approximate-distance mode still requires actual distance evidence. An ambiguous frame now returns `movedPx: null` with the last measured portion in `confirmedPx`, rather than reporting unknown travel as zero. This does not relax the distance completion requirement.
- Flow tooltips have isolated semantic boundaries and no duplicate nested output-port tooltips. This addresses the sibling-anchor merge failure described in [Flutter issue 182444](https://github.com/flutter/flutter/issues/182444) and [the proposed upstream fix](https://github.com/flutter/flutter/pull/190344). The upstream PR was closed without merging; this is a project-level workaround, not an SDK patch.
- The compact run bar preserves the editor's state at its normal layout size, excludes its hidden focus/semantics, and dismisses tooltips during entry. Accessibility remains enabled.
- MSS uses its supported constructor with compatibility for older environments. The extension recognizes the companion's `flow_trigger_response` broadcast instead of logging it as unknown.

## Evidence

- 57 focused Flutter tests passed, including target scope migration/routing, both scope options, native/browser amounts, and repeated compact/normal transitions with accessibility enabled.
- 45 Python tests passed; five Windows integration tests passed separately using an owned receiving window and tagged native input. [Unit output](../../artifacts/scroll-v5-python-tests.txt), [Windows output](../../artifacts/scroll-v5-native-tests.txt), [Flutter output](../../artifacts/scroll-v5-flutter-tests.txt).
- On the Windows receiver, portable raw input with a simulated stale 0% parent moved +360 pixels for 3 notches and +2400 pixels for 20 notches. Up/left/right also delivered the expected signed input. These pixel distances are the fixture's behavior, not a promise about third-party apps. [Receiving offsets and results](../../artifacts/scroll-distance/native-feedback-v5.json).
- The tooltip regression with the original unisolated Tooltip structure failed because a visible overlay had no reachable traversal parent. The same test with FlowTooltip passed. [Baseline reproduction](../../artifacts/scroll-v5-tooltip-baseline.txt). The test validates the semantics graph; the precise user-session node numbered 645 was not reproduced in a live app session.
- Targeted Dart analysis has no errors or warnings (six pre-existing deprecation notices). Extension JavaScript syntax check passed.
- Windows Debug build succeeded. Source and packaged worker match SHA-256 `C55BA00FA819B44EC4A6634A74794D9E84D29661ACAC71EB38B8F624D1874DC0`. [Build output](../../artifacts/scroll-v5-build.txt).

For portable input across apps, choose **Run scroll in → Any app at screen position**, then **Scroll amount → Wheel notches**, and set 1–20. Use Approximate distance and either arrow length or custom pixels when measured travel is required. The original amount modes remain available.

Fully exit and relaunch the updated Windows build; hot reload does not replace the Python worker. Confirm startup shows `native-feedback-v5`. These results confirm the tested engine paths, not every application's wheel or accessibility implementation.
