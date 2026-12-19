# Scroll Node issue report

**Date:** 2026-10-02  
**Scope:** Read-only review of the supplied application log and agent report, plus the current Autonion Agent and Autonion Extension source. This report records the diagnosis; it does not implement fixes.

## Executive summary

There are three separate primary problems:

1. **Native distance scrolling can fail after sending input** because the Python worker cannot confidently measure the movement and returns `unverified`. The Dart runner turns any unverified distance result into a failed node. The worker exits after its first inconclusive observation, so a request for 1,000 px can stop after one 120-unit wheel notch.
2. **The logged Browser DOM request is incompatible with the extension behavior that handled it.** The log shows the extension rejecting a request for an invalid/missing wheel amount. Current Dart and extension source agree on `distancePx` for distance mode, so the log most likely came from mismatched running components or an older build. The extension handshake does not identify a version.
3. **The Scroll settings panel exposes too many interacting choices and too much explanatory text at once.** Several settings alter the meaning of others, and repicking screen points silently changes a legacy wheel node into distance mode.

The supplied evidence does **not** establish a 100 px cap in the current Browser DOM implementation. The current extension source accepts up to 100,000 CSS px and requests the configured distance directly. The installed build could not be confirmed in this review.

## Findings

### 1. Native distance mode reports a failure after input was sent — confirmed

The worker sends a first wheel probe, waits, and measures screen content translation. If its visual observer is inconclusive, it returns `status: unverified` immediately with `movedPx: null`; it does not send the remaining input needed to approach the requested distance. See `../python/desktop_agent.py:1626–1757`, especially the inconclusive-observation return around line 1715.

The flow runner requires a verified visual translation and movement within tolerance. It throws for an unverified result. See `../lib/features/desktop_automation/services/flow_execution_service.dart:1250–1286`.

The log supports that distinction:

- At **19:12:25** and **19:12:30**, the accessibility percentage changed while the worker still returned `unverified` because visible pixel travel was not confidently measured.
- At **19:10:21**, one `-120` wheel event was sent for a 1,000 px request, then the node failed as unverified.
- At **19:12:20**, a selected `PaneControl` reported no movement. That may be a wrong or stationary panel and should not be treated as the same false-negative case.

This is partly an outcome/reporting problem and partly a measurement/targeting limitation. A distance goal should not be marked complete without evidence. The interface should distinguish **input sent, distance unknown** from **confirmed no movement**, and the flow should preserve a failure outcome when it cannot establish the requested distance. The existing **Wheel notches** mode is the input-only path.

### 2. Native target binding and panel selection fail separately — confirmed symptoms, cause not fully isolated

The log includes:

- **19:10:02:** “The saved scroll window is no longer available.”
- **19:12:20:** no movement on a `PaneControl`.
- **19:12:58:** `target_lost` after the selected panel identity changed.
- Different observations select `PaneControl` and `DocumentControl`/`RootWebArea` for browser windows.

These indicate stale bindings or selection of a non-scrolling ancestor in some runs. The changing UI Automation runtime IDs are evidence of target identity churn, but do not alone prove that runtime IDs are generally unstable or that the same physical panel was selected each time. The report’s claim that “Recorded app” steals focus is also not established by the provided log: the log shows window activation changes, but not enough flow configuration or foreground-window context to attribute them to that option.

### 3. Browser extension request mismatch — high-confidence diagnosis, exact stale component unknown

At **19:16:26**, the Browser DOM request fails with `Scroll amount must be 1–20 wheel clicks` before any successful movement result is logged.

In the current source, Dart sends `distancePx` for distance mode and a 1–20 `amount` for wheel mode (`../lib/features/desktop_automation/services/flow_execution_service.dart:1141–1151`). The current extension handles `distancePx` up to 100,000 CSS px and only validates `amount` when no distance was supplied (`../../Autonion-Extension/utils/flow-browser.js:225–240`). With the current request path, the logged validation error is inconsistent with a valid distance request. A stale app or extension build, or a different node mode/configuration at run time, is the likely explanation; the log cannot identify which one.

The extension hello currently sends a browser ID and browser name, and the agent stores those fields; it does not send or compare an extension protocol/build version (`../../Autonion-Extension/background.js:261–264`, `../lib/features/connection/services/websocket_service.dart:400–402`). Thus the app cannot warn that a connected extension is incompatible.

### 4. Suspected Browser DOM 100 px limit — not supported by current source; live installed behavior unverified

The current Browser DOM implementation accepts distances from 1 to 100,000 CSS px, then calls `scrollBy` with the requested value. The wheel-count mode converts each step to 120 CSS px. The extension tests include exact 450 px and 900 px scrolls in a nested panel (`../../Autonion-Extension/tests/flow-browser.test.cjs:92–106`). The workspace contains an earlier test output showing 15 tests passing, including that distance test (`../../artifacts/scroll-browser-tests.txt`).

The supplied log has no successful Browser DOM result with requested and observed pixel distances; its logged browser request is rejected. Therefore it does not show that the live extension scrolls only 100 px. Chrome was available and the Scroll Test page opened, but this review could not launch a Flow Builder request or inspect the installed extension manager. A focused local test rerun was blocked before test execution by `spawn EPERM`. The actual installed build and its behavior remain to be checked after the runtime mismatch is resolved.

### 5. Scroll settings panel is overloaded — confirmed

The current panel can expose target type, run scope, point-picking controls, point coordinates, remembered target, direction, amount mode, distance source, custom distance, input validation, multiple instructional paragraphs, reversal/clear controls, and a test/result area. See `../lib/ui/screens/flow_builder_screen.dart:2776–3148`.

The same panel mixes native screen pixels, approximate native travel, wheel notches, Browser DOM CSS pixels, and Browser DOM steps. This makes it hard to understand which controls affect travel and which choose the target. The point coordinates and repeated implementation details compete with the actions needed to configure and test the node.

### 6. Amount semantics change unexpectedly when repicking points — confirmed

New Scroll nodes are set to distance mode with a 500 px fallback (`../lib/features/desktop_automation/providers/flow_builder_provider.dart:197–202`). Older saved nodes without a mode load as wheel mode (`../lib/features/desktop_automation/models/desktop_flow_models.dart:1046–1050`). Re-picking Start/End points unconditionally changes the node to distance mode (`../lib/ui/screens/flow_builder_screen.dart:3170–3187`).

For screen-point distance mode, the default distance source is arrow length; the arrow span becomes the requested travel unless the user changes the source to custom distance. This is valid configuration but is not obvious from the point picker and can make an arrow that looks like a target marker unexpectedly control amount.

### 7. Unconnected Scroll nodes can make a flow appear successful while doing nothing — confirmed, separate issue

At **19:14:00**, the log says the flow completed successfully with **0 steps**. This means the Scroll node was unreachable from Start and was not executed. It is not a successful scroll. A graph validation warning for unreachable action nodes would prevent this from looking like a passing run.

## Review of the prior report’s claims

| Claim | Assessment |
|---|---|
| Distance mode turns inconclusive measurement into a node failure | Confirmed in current Dart and Python paths. |
| Re-picking points switches legacy wheel mode to distance | Confirmed. |
| Arrow length determines screen-point distance by default | Confirmed. |
| Browser extension request likely used an incompatible payload/build | Strongly indicated; exact runtime component is unknown. |
| Current Browser DOM code caps distance at 100 px | Not supported; current source allows 100,000 CSS px. Live installed behavior remains unverified. |
| UI Automation runtime IDs are always unstable | Not proven; the log shows identities changing in these runs. |
| “Recorded app” mode caused the focus changes | Not proven from the supplied log. |
| Unconnected node can appear to complete successfully | Confirmed as a zero-step flow completion, separate from scroll execution. |

The historical `scroll-node-plan.md` discusses a PyAutoGUI wheel-unit scaling defect. The current native wheel path explicitly converts notches to 120-unit Windows deltas, so that older finding should not be treated as the cause of the current verification failures.

## Recommended fix order

1. **Align and identify runtime versions.** Add extension protocol/build information to the hello message and surface a clear compatibility error. Recheck the installed app and extension together before interpreting further Browser DOM results.
2. **Make native outcomes honest and actionable.** Keep distance verification strict, but present “input sent; travel unverified” distinctly from no movement and target loss. Improve measurement/target diagnosis before sending additional unmeasured input. Keep wheel-count mode clearly labeled as input-only.
3. **Simplify the side panel.** Show the shortest setup for the selected target type. Put secondary target scope, custom distance source, and detailed diagnostics under Advanced settings. Make native screen px, browser CSS px, and wheel notches explicit in the labels.
4. **Harden target selection and flow validation.** Improve stale target recovery and panel selection, and warn when action nodes are not reachable from Start.
5. **Reproduce the 100 px concern with a connected, version-confirmed extension.** Use a known scroll container with sufficient remaining range and compare requested CSS px to the returned `requestedPx`, `moved`, and `status` values.

## Verification limits

- No code changes were made during the investigation.
- Chrome opened the public Scroll Test page, but no Autonion Flow Builder request was run from the available browser session.
- Chrome’s extension-manager URL was blocked by the browser access policy, so the installed Autonion extension version was not inspected.
- The local focused extension test rerun did not start because the sandbox denied a child-process spawn (`EPERM`). The passing test output cited above is existing workspace evidence, not a fresh run.
- The Autonion Agent working tree already had extensive uncommitted changes before this report was created.

## Implementation status (2026-10-02)

The following source fixes were made after the read-only review:

| Finding | Change | Remaining limit |
|---|---|---|
| Native distance verification can fail after sending input | New Scroll nodes default to **Wheel notches**. Point repicking preserves the chosen mode. Distance failures now include any reported UI Automation percentage change and explain that it does not prove pixel travel. | Explicit native distance mode remains strict. Existing saved distance nodes retain their mode; select Wheel notches when the goal is a fixed input count. |
| Scroll panel is overloaded | Removed coordinate and repeated helper text. Target scope and distance source are collapsed under **Advanced**. New distance-mode nodes use a typed amount independent of marker length. | Browser DOM target selection still requires its browser, tab, frame, and element controls. |
| Browser request mismatch | Extension hello now advertises its version and Flow Browser protocol. Browser CSS-pixel distance requests stop early with reload instructions when the connected extension does not advertise protocol version 1. The source extension manifest and the new clean package are version 1.0.1. | The installed Chrome extension has not been confirmed to be the updated source build. |
| Saved panel runtime ID changes | A regenerated UI Automation runtime ID can be refreshed only when accessibility identity, control type, and saved bounds still match. | Changed, ambiguous, or unlabelled panels still require repicking. |
| Unconnected actions appear to succeed | Flow execution now rejects action nodes that cannot be reached from Start before preparing the app window. | None identified in the source review. |
| Suspected browser 100 px cap | The extension still requests the configured CSS distance directly, and its existing fixture covers distances above 300 px. | Chrome was opened to the Scroll Test page, but the running Autonion process had no listener on port 4545 during this check. No Flow Builder request could be sent, so installed-extension behavior remains unverified. |

Source checks completed: Dart format parsed the edited files, Python byte-compilation succeeded, Node syntax checks succeeded, and `git diff --check` reported no whitespace errors. Dart analysis could not start because the sandbox denied creation of its analysis-server child process. Automated tests were not run in this implementation pass. A previous extension test rerun also failed at startup with `spawn EPERM`; its older checked-in output is not fresh verification evidence.
