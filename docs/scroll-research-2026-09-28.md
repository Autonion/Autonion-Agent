# Windows Scroll research — 28 September 2026

Research and design recommendation only. This document does not implement the proposed controller or claim that the failing application has been fixed.

Follow-up (September 30): the implementation and receiving-window tests are complete; see [validation](scroll-fix-validation.md) and [current Scroll usage](flow-builder-browser.md#scroll). This document preserves the research-time diagnosis. Unimplemented proposals, including scroll-until-visible, remain future work.

## Conclusion

The current distance implementation makes one optional accessibility capability a prerequisite for scrolling. A broadly compatible desktop node needs to separate **target identification**, **input delivery**, and **movement verification**. A control can expose an accessibility tree and still fail to support the particular scroll operation we call.

Keep Start/End as the user's selection method. Bind those points to the intended window and panel, retain native wheel input independently of UIA, and use measured feedback to decide whether to continue or try another supported method. Exact native pixel travel cannot be inferred universally from an accessibility percentage.

## What the supplied logs establish

The running worker is `native-distance-v3`. Every recorded scroll uses `InputService` and reports screen pixels / Windows accessibility; these are native UIA requests even while the extension is connected. The browser connection does not itself select the Browser DOM backend.

| Time | Recorded outcome | What it establishes |
| --- | --- | --- |
| 22:22:19 | No readable scroll container; no input sent | The distance path exits before attempting any wheel fallback. |
| 22:22:25–22:23:24 | Several 575px completion estimates | The selected provider changed its reported position. These are estimates, not independent pixel observations. |
| 22:22:33 and 22:23:39 | Scroll geometry changed | A fixed conversion from percentage to screen distance was invalidated during execution. |
| 22:23:53 | 575px requested; zero movement | The chosen UIA method did not change the reported position. |
| 22:24:31, :34, :44, :53 | 557px requested; zero movement | Repeating the same method on the newly selected points did not resolve it. |

The logs do not identify the selected control, its runtime ID, its framework, or its supported patterns. They therefore cannot establish whether the exact cause is a provider that ignores the setter, incorrect target resolution, focus/overlay timing, or another condition. They do establish a missing alternative execution path. The NavigationRail overflow is a separate layout failure; it is not evidence of a scroll-distance limit.

## How existing tools and Windows APIs handle it

| Source | Relevant behavior |
| --- | --- |
| [UiPath Mouse Scroll](https://docs.uipath.com/activities/other/latest/ui-automation/n-mouse-scroll) | Targets an application/container and sends scroll events. Supports scroll counts and searching until a target element is found. Its hardware-event mode differs from its Chromium-specific input mode. |
| [pywinauto UIA wrapper](https://github.com/pywinauto/pywinauto/blob/master/pywinauto/controls/uiawrapper.py) | Uses `ScrollPattern.Scroll` with line/page increments and a repetition count. It does not convert every UIA scroll to absolute pixels. |
| [pywinauto native mouse](https://raw.githubusercontent.com/pywinauto/pywinauto/master/pywinauto/windows/mouse.py) and [FlaUI Mouse](https://raw.githubusercontent.com/FlaUI/FlaUI/master/src/FlaUI.Core/Input/Mouse.cs) | Provide independent native-wheel paths; native wheel input does not require a readable ScrollPattern. |
| [Microsoft ScrollBar requirements](https://learn.microsoft.com/en-us/windows/win32/winauto/uiauto-supportscrollbarcontroltype) | ScrollPattern belongs to the content container. A scrollbar may instead expose RangeValue. Searching only for one pattern misses other useful capabilities. |

These sources establish available techniques. The automatic fallback and calibration policy below is an Autonion recommendation, not a claim that all these products implement the same policy.

Windows wheel deltas represent rotation, with 120 units per notch; the receiver determines the resulting content movement. Successful input injection does not establish that the selected panel scrolled. Input routing and focus matter, and injection is subject to Windows integrity-level restrictions. [WM_MOUSEWHEEL](https://learn.microsoft.com/en-us/windows/win32/inputdev/wm-mousewheel) · [SendInput](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-sendinput)

UIA supports both relative increments and absolute percentages. WPF can scroll in logical item units or physical units; its UIA provider computes percentages from the underlying extent and viewport. Consequently, a screen bounding rectangle multiplied by a percentage is not a universal pixel measurement. [Scroll API](https://learn.microsoft.com/en-us/windows/win32/api/uiautomationclient/nf-uiautomationclient-iuiautomationscrollpattern-scroll) · [WPF scrolling](https://learn.microsoft.com/en-us/dotnet/desktop/wpf/controls/scrollviewer) · [WPF provider source](https://raw.githubusercontent.com/dotnet/wpf/main/src/Microsoft.DotNet.Wpf/src/PresentationFramework/System/Windows/Automation/Peers/ScrollViewerAutomationPeer.cs)

## Gaps in the current code

1. **No fallback in distance mode.** `python/desktop_agent.py:1529` returns directly through `_scroll_distance`. That function attempts `SetScrollPercent` twice and then stops. The existing native-wheel and relative UIA operations are in the separate legacy branch.
2. **No persistent panel identity for arrows.** `ScrollPath` stores four screen coordinates. `flow_execution_service.dart:1095` reduces these to a midpoint; Python resolves whichever window/control currently occupies that point. No saved window/panel selector is checked against the runtime hit test.
3. **Overlay preparation is not awaited by execution.** `flow_run_overlay.dart:79` schedules its window transition asynchronously. Flow execution begins graph traversal without an explicit overlay-ready barrier. This is a timing risk; the logs do not prove that it caused a particular failure. Later `activate_window` lines cannot alone establish causality because overlay focus restoration is also asynchronous.
4. **Pixel verification uses the same conversion as the request.** The provider's changed percentage is real evidence, but converting it back using the same assumed extent is not independent proof of physical travel.
5. **Diagnostics omit the decisive information.** The Python result includes some container/percentage data, but the distance summary does not expose enough target identity and per-method detail to explain the failing cases.

The previous WPF integration test intentionally uses `CanContentScroll=false`, passes a known test control directly to `_scroll_distance`, and verifies its own offsets. It successfully validates that helper on physical-scroll controls. It does not exercise Start/End resolution, overlay timing, a broken setter, a missing pattern, or virtualized item scrolling. Passing it was insufficient evidence of general application compatibility.

## Recommended implementation

### 1. Retain and prepare the target

When picking Start/End, capture the window identity, a re-resolvable panel selector where available, relative pointer position, and panel bounds. Show an automatic outline for the detected panel; do not require another drawn rectangle. On execution, re-resolve and validate that target. Do not silently substitute an unrelated window occupying the saved coordinates.

Give Test, Run, and Android-triggered execution the same awaited preparation: move Autonion's overlay clear, establish target visibility, and validate focus/hit testing before native input. Serialize restoration so an older run cannot steal focus during the next run.

### 2. Choose input independently of measurement

For general native scrolling, retain a native-wheel driver that can operate without ScrollPattern. Use small, correctly scaled events at the verified point. A working accessibility driver may use relative `Scroll` or absolute percentage when suitable; a recognized scrollbar may use its own supported operations. An absent/ineffective setter must not be the end of the entire strategy.

Before switching methods, wait for the preceding attempt to settle and account for any movement already observed. Never blindly retry the full original distance with another method. Keep the same panel throughout; reaching the end of an inner panel must not cause the outer page to scroll. Keyboard/scrollbar manipulation should be explicit alternatives with verified focus/ownership, not indiscriminate key presses or dragging.

### 3. Observe and adapt

Use exact browser offsets for an explicitly selected Browser DOM target. For native apps, treat UIA percentages as percentages and use them for progress/boundary evidence. For a screen-distance goal, use independently tracked content anchors or a bounded visual-motion estimate when exact offsets are unavailable.

Image translation can be estimated with algorithms such as OpenCV phase correlation, but it is not automatically proof of scrolling. A proposed observer needs multiple consistent content regions, correct direction, confidence checks, and masking of fixed headers, cursors and overlays. Reject ambiguous repeated patterns, animation, window movement and low-information content. [OpenCV translation estimation](https://docs.opencv.org/4.13.0/d7/df3/group__imgproc__motion.html)

Begin with a small probe, measure content travel per input step, and adapt subsequent batches. Preserve image overlap and reduce batches near the goal. Reobserve virtualized content between batches. Missing metrics should not prohibit the wheel action itself; they should prohibit claiming measured completion. An explicit input-only mode may report successful dispatch while keeping movement unverified.

### 4. Define useful goals and stopping rules

Keep the arrow as **approximate visible travel** for native apps. Retain raw wheel count as an advanced goal. Add **until element visible** for workflows where finding a control matters more than moving a precise distance. For virtualized items, realize/search as supported and separately verify visibility inside the selected viewport. [Microsoft virtualized-item guidance](https://learn.microsoft.com/en-us/windows/win32/winauto/uiauto-workingwithvirtualizeditems)

Use bounded attempts, an elapsed-time limit and cancellation between batches. Distinguish reached goal, partial travel, confirmed boundary, no movement, lost target, blocked input, low-confidence measurement and cancellation. Quantized wheel movement may overshoot a pixel request; do not label that exact or retry indefinitely.

Log target identity, selected driver, supported patterns, requested goal/unit, input deltas, before/after observations, confidence and stop reason. This should explain failures without requiring an app-specific code branch.

## Acceptance tests before calling this a general fix

| Case | Required evidence |
| --- | --- |
| Physical UIA container | Retain the existing independently measured 450/900px checks. |
| Readable UIA tree, setter ignores requests | Same-target native-wheel fallback actually moves the receiving control. |
| No ScrollPattern, wheel works | Input is attempted; outcome reflects independent measurement or is explicitly unverified. |
| Logical/virtualized variable-height list | Pixel accuracy is not inferred from percentages alone; item visibility works. |
| Nested panels and boundaries | Parent position remains unchanged when inner panel is blocked. |
| Test vs Run vs Android trigger | Identical target after overlay preparation, including rapid consecutive runs. |
| Window moved, resized, covered or replaced | Re-resolve the intended panel or fail before affecting another app. |
| DPI, horizontal scrolling, negative coordinates | Real receiving-window measurements, not only injected-event payload assertions. |
| Animated/static/repeated content | Visual observer rejects false motion and uncertain translations. |
| Stop and failed input | Bounded cancellation and explicit failure reasons; no success based only on dispatch. |

Implement target preparation and native-wheel fallback first, then independent measurement and adaptation. Add end-to-end receiving-control tests for those missing cases before making another broad compatibility claim.
