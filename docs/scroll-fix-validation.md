# Scroll implementation and validation — September 30, 2026

Historical validation below. The current build and follow-up fixes are documented in [October 1: portable scroll and false failures](scroll-fix-2026-10-01.md).

The Windows Debug build contains `native-feedback-v4`. Native scrolling now sends wheel input independently of ScrollPattern, observes visible content movement, and adjusts later increments toward the requested amount. Relative UIA scrolling is a fallback after confirmed wheel no-ops; the absolute percentage setter is no longer required. UIA percentage changes alone cannot confirm physical pixel travel.

The Start/End picker records the window, relative point, and accessible panel identity where available. Execution validates the target and awaits Autonion's overlay preparation. Test and Run share that lifecycle. Stop terminates a pending native scroll before restoring the window. Old arrows can be picked again to acquire the binding; replaced or resized targets require a fresh pick.

## Amount settings

| Setting | Amount |
| --- | --- |
| Approximate distance / Use arrow length | Dominant-axis Start–End span in screen pixels |
| Approximate distance / Set custom distance | 1–100000 screen pixels, independent of arrow length |
| Wheel notches | 1–20 native notches; Windows and the application determine travel |
| Browser DOM distance | 1–100000 CSS pixels |
| Browser DOM steps | 1–20 steps, requesting 120 CSS pixels each |

Native distance uses independent visual observations and explicitly bounded rounding. Large overshoots, incomplete travel, lost targets, and uncertain measurements do not become successful distance results. Raw wheel mode can continue after successful dispatch with an explicit movement-unverified result. Long distance requests are bounded by 40 iterations and a 12-second controller deadline; a slow provider is additionally bounded by the bridge timeout.

## Verification

- 52 Flutter tests passed across execution, amount UI/model, Python bridge, and browser service regressions.
- 42 Python unit tests passed; all four opt-in Windows integration tests also passed.
- Targeted Dart analysis: no errors or warnings; six existing deprecation notices in Flow Builder.
- Windows Debug build succeeded. Source and bundled `python/desktop_agent.py` SHA-256 match: `AD2542AE20AFAAFCD3F17D9845A24DBCDEA3401251EC46E90C4FEEEC65D99FB5`.

The real receiving-window test uses a separate WinForms control without ScrollPattern. It exercises the production target capture, focus, hit test, native SendInput, screen capture, visual observer, and adaptive controller. Its own internal offsets independently verify the report:

| Request | Actual content movement |
| --- | --- |
| 450px down / up | +446px / −446px |
| 450px right / left | +450px / −450px |
| 900px down / up / right / left | +900px / −900px / +900px / −900px |
| 900px with an emulated ineffective UIA provider | +900px; native wheel succeeds |
| 600px with only 70px remaining and no boundary metrics | +70px; partial result, not success |

The ineffective-provider scenario overlays a simulated pattern on the real receiver; it is not a claim that a particular third-party provider was tested. Visual tests reject blank/repeated content, unrelated animation, and cross-axis motion, and include a narrow text list in a wide blank panel. Lifecycle tests cover preparation/restoration ordering and cancellation.

Raw evidence: [receiving offsets and results](../../artifacts/scroll-distance/native-feedback-v4.json), [native tests](../../artifacts/scroll-native-feedback-tests.txt), [Python tests](../../artifacts/scroll-python-final-tests.txt).

These tests verify the engine paths, not every application's behavior. Blank, highly repetitive, animated, or obscured content can remain unverified. Native applications without readable boundaries may implement their own wheel chaining. An until-element-visible mode and panel-relative presets remain future features.

Fully exit and relaunch the updated app before testing; hot reload does not replace a running Python worker. Startup should report `Scroll engine: native-feedback-v4`. See [usage](flow-builder-browser.md#scroll).
