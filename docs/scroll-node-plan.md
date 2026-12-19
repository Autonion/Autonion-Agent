# Scroll node: measured movement and predictable controls

Status (September 29): the native runtime now uses bounded wheel input with independent visual translation and adaptive amount, plus same-panel relative accessibility fallback after confirmed no movement. Absolute UIA percentage-to-pixel estimation is removed from the execution path. The picker saves window/panel binding, and Test/Run share awaited preparation and restoration. Amount settings explicitly choose arrow length, custom distance, or wheel count. Existing flows preserve their amount semantics. Panel presets and scroll-until-visible below remain future proposals. See [current usage](flow-builder-browser.md#scroll) and [research findings](scroll-research-2026-09-28.md).

## Original diagnosis (historical)

- The supplied logs repeatedly request three downward wheel steps and report success without measuring movement. The selected position changes, but the amount remains three.
- The installed `python/desktop_agent.py` matches the workspace source (SHA-256 `DA20783399FCE0E35638F1E530287D4AD26840D0D14E26F74AA7FFCCCAEDED47`). Its vertical path converts the request to a count of three and calls `pyautogui.scroll(-3)`.
- The installed PyAutoGUI 0.9.54 Windows implementation passes that argument straight to the Windows wheel event. Executing its actual `_scroll` function with the OS call replaced by a recorder captured `dwData=-3`.
- Windows defines one wheel notch as 120 units. Three downward notches require -360 units. The current vertical event is therefore 120 times smaller than intended in wheel units; actual screen movement depends on the receiving application. Horizontal scrolling already uses native wheel units.
- The current Start/End arrow determines direction and midpoint only. Its length does not affect distance, which makes a long arrow appear misleadingly powerful.
- The logs also say no extension client is connected. DOM measurement cannot be used for that session without connecting the extension.

Reference: [Microsoft MOUSEINPUT documentation](https://learn.microsoft.com/en-us/windows/win32/api/winuser/ns-winuser-mouseinput). The [PyAutoGUI Windows implementation](https://github.com/asweigart/pyautogui/blob/master/pyautogui/_pyautogui_win.py) likewise passes its argument to the native wheel event.

## Design direction and future work

Keep one Scroll node and the draggable Start/End picker. Do not require a drawn rectangle.

1. Place both points in the intended panel. Highlight the detected scroll container when it can be identified, and keep the yellow midpoint as the wheel target.
2. The original design proposal defaulted new nodes to **Distance from arrow**. The current editor defaults to **Wheel notches** and preserves the chosen amount mode when points are picked again; users can explicitly select distance mode when they need a measured travel goal.
3. Provide simple alternatives: **Half a panel**, **One panel** (80% of the visible container for overlap), and **Until element is visible**. Pixel distance and raw wheel steps belong in advanced settings. Panel-relative presets require known container bounds.
4. Show a **Test Scroll** button beside the settings. It performs this node once without running subsequent flow nodes, and uses the same runner and stopping rules as execution. Show requested distance, observed distance, and result in the editor.
5. Keep **Adjust points**, **Reverse direction**, and cancellation. For Browser DOM targets, retain the existing element picker and explicit browser/tab/frame identity.

Example: an arrow spanning 450 screen pixels asks to advance about 450 screen pixels through the selected panel. A browser backend converts that distance into its own CSS coordinate units using verified viewport/zoom mapping; it must not assume desktop pixels and CSS pixels are interchangeable. Desktop wheel-based movement is approximate and visibly labeled as such.

## Execution and verification

Use an observe–scroll–observe loop within the selected container:

1. Resolve the saved target, verify it is still available, and observe its current state. Bind the run to that target; do not redirect to another window or tab if focus changes.
2. Prefer DOM offsets for a selected, connected browser target. For native applications, use Windows accessibility scroll position and bounds where supported. If the backend cannot identify a container reliably, report the limitation instead of guessing another pane.
3. For desktop wheel input, send small, correctly scaled native events, wait for the panel to settle, and observe again. Calibrate movement per step from the observed response, adjust subsequent batches, and reduce batch size near the requested distance. Cap input and elapsed time; Stop must interrupt between batches.
4. Where position APIs are unavailable, estimate directional translation in a bounded image region of the target. Ignore cursor, overlay, and unrelated animation changes. Only accept estimates with sufficient confidence; arbitrary pixel changes do not prove scrolling. If a dependable region or estimate is unavailable, report unverified movement.
5. Stop when the requested distance is reached within a stated tolerance, the sought element is visibly inside the container, a boundary is confirmed, the target disappears, or the attempt/time limit is reached. Suggested initial limits: 10 seconds and three consecutive attempts without measurable progress, configurable for slower applications. Loading and animation need a bounded settling period before evaluating progress.

The backend stays explicit during a run. A disconnected DOM target should report that error; it must not silently fall back to input on whichever desktop window happens to occupy its old coordinates.

## Results and flow routing

Return structured data: requested distance and unit, observed distance and unit, backend, verification confidence, attempts, elapsed time, and stop reason. Logs must distinguish requested wheel steps, native wheel units, and measured movement.

| Result | Meaning and routing |
| --- | --- |
| Target reached | Requested distance or visible target reached; follow the normal edge. |
| End reached | Confirmed by position/bounds. Report any partial distance; follow normal only for an explicit scroll-to-end goal, otherwise Failure. |
| No movement detected | No reliable progress after bounded retries; follow Failure. This alone does not prove the end was reached. |
| Movement unverified | Input was sent but measurement is unavailable or inconclusive. Smart mode follows Failure; advanced legacy input-only mode can explicitly allow continuation. |
| Target lost / timeout / cancelled | Stop sending input and return the corresponding result. |

Example editor feedback: `Requested 450 px; moved approximately 438 px; complete (visual estimate).` DOM/UIA results should use their actual measured units and should not claim exact desktop pixels when only percentages are available.

## Implementation sequence

1. **Correct the input engine first.** Use native Windows vertical wheel events with signed `steps × 120`, matching the horizontal approach. Verify the actual OS event payload and return value. Do not compensate by raising the default amount.
2. **Add Test Scroll and honest outcomes.** Wire structured results through Python, Dart execution, node progress, and editor feedback. Measure browser/native positions where available before introducing visual estimation.
3. **Add distance-based scrolling and adaptation.** Extend the node's persisted configuration with an explicit distance mode and unit, backend/verification preference, tolerance, and limits. Add measured visual fallback only after it passes translation/confidence tests.
4. **Add scroll-until-visible.** Reuse explicit DOM/UIA/image targets and the same bounded execution loop. An existing DOM element below the viewport does not satisfy the goal until it is visible within the intended container. Dynamic/virtualized lists must be re-observed between steps.

Existing flows keep their saved wheel-step count and target; apply the unit bug fix without silently reinterpreting old arrows as pixel distances. Offer an explicit switch to the new distance mode. Preserve existing browser targets, picker behavior, flow import/export, and unrelated Swipe behavior.

## Acceptance checks

- Verify the native event payload: three down/up notches produce -360/+360; left/right produce the corresponding horizontal values. Include a controlled receiving-window test so mocking PyAutoGUI cannot hide this defect again.
- Verify Test Scroll and full-flow execution use identical settings and behavior.
- Test longer/shorter arrows, all directions, horizontal panels, negative monitor coordinates, display scaling, browser zoom, and nested scroll containers.
- Verify before/after movement against known scroll offsets in a local browser fixture and a local Windows test window. No live form submission is needed.
- Test boundaries, partial travel, delayed rendering, stationary content, animations, disconnected extensions, and disappeared targets. Distinguish confirmed boundaries from inconclusive screenshots.
- Verify Stop, attempt limits, time limits, failure edges, saved-flow migration, and visible result messages.
