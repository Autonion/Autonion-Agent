# Flow Builder: scroll points and browser data iteration

The browser route reads the selected source DOM directly and fills explicitly selected destination fields. Clipboard copy buttons are unnecessary when their values are already present in the page. The browser connection, tab, frame, and element selector are saved independently for each node, so a source and destination can be in different windows or different Chrome/Edge profiles.

## Start the updated components

> **Compatibility** — Use the Windows Agent 2.1.0 and Chromium extension 1.0.2 development builds together. The [v1.0.1 tag](https://github.com/Autonion/Autonion-Extension/releases/tag/v1.0.1) contains a 1.0.0 manifest and lacks the Flow Builder command. The DOM picker requires a compatible extension even when the popup shows a connection.

1. Run the rebuilt Autonion Agent and start its connection services.
2. Extract `Autonion-Extension-1.0.2.zip`. In each Chromium browser you want to automate, open the extensions page and use **Load unpacked** to select the folder containing `manifest.json`. If you updated an existing folder, click **Reload**.
3. Confirm that the browser lists version **1.0.2** and the extension popup shows a connection to the Agent. Both browsers must connect to the same Agent. In Flow Builder, check that the browser picker lists a tab from each browser. If you loaded a new extension folder, pick the source and destination again.
4. If the source is a local `.html` file, enable **Allow access to file URLs** in the extension's details. For embedded pages, select the correct frame in the picker.

## Your first-name / last-name / email workflow

Create these connections:

```mermaid
flowchart LR
    Start --> Iterator[Data Iterator]
    Iterator -- Body --> First[Type Text: first name]
    First --> Last[Type Text: last name]
    Last --> Email[Type Text: email]
    Email --> Next[Your next action or reset]
    Next --> Iterator
    Iterator -- Done --> Done
```

1. On **Data Iterator**, choose **Browser DOM**, then **Pick browser DOM element**. Select the source browser/tab and, if applicable, frame. Hover over the list, use the up arrow to select its containing element, and click. Escape cancels without clicking the page control.
2. Enter `first_name, last_name, email` in **Field names**. Leave row and column selectors blank initially.
3. Use **Items per record = 1** when each person has a containing card or table row. If names and email are three consecutive items in a flat list, use **3**. Advanced row/column selectors can narrow a complex layout; the column selector is evaluated within each row.
4. Select **Preview rows and variables**. Confirm every record contains the expected three values. Copy icons are omitted from extracted text. Use explicit selectors if automatic detection chooses the wrong repeated group.
5. Pick the destination first-name input in the first Type Text node, with **Target method = Browser DOM**. Set its text to `{{current_item.first_name}}`. Repeat for `{{current_item.last_name}}` and `{{current_item.email}}`.
6. Add the action that should happen after one completed record, then connect back to the iterator. For example, a local data-entry app might have a **Save** button and clear the form. Without a save/advance step, later records replace earlier values in the same form.
7. Connect the iterator's **Done** output to the step after the entire list. Save and run the flow.

Browser Type Text replaces the field value, sends input/change events, and checks that the value remains. Use an explicit Click node for the following action; desktop post-action keys are disabled for DOM Type Text.

### Variables and errors

- `{{current_item}}`: the complete record text.
- `{{current_item.column_1}}`, `column_2`, etc.: positional DOM columns.
- Named fields come from your comma-separated names, or table headers when available. Names are normalized to lowercase with underscores.
- `{{current_index}}`: zero-based record number; `{{total_items}}`: number of records.
- Nested iterators restore their parent's variables after finishing.
- Unknown variables, empty data, mismatched field counts, and missing Body connections fail with an explanation instead of silently doing nothing.
- **Continue through failed records** attempts the remaining records but still reports an overall failure if any record failed. An explicit Failure edge can handle errors in the flow.
- A changed or ambiguous browser tab must be picked again. The runner does not switch to whichever tab has focus.

## Scroll

On Scroll, choose **Start & End on screen**, then **Choose scroll point and direction**. Place both markers inside the panel to set direction and the point receiving input. **Adjust scroll point and direction** reopens the saved markers. The reverse and clear icons sit beside the one-line target summary.

An End point below Start scrolls down toward the bottom of the page; above scrolls up, and left/right scrolls horizontally. Diagonal arrows use their dominant axis (an exact tie uses vertical). Keep the yellow midpoint over the intended scrollable panel.

**Advanced → Run scroll in** controls whether the recording belongs to an app:

- **App under the marked point** (new-node default): records only the points. At execution, wheel input goes to whichever app occupies the marker midpoint.
- **Recorded window**: records the window and an accessible panel where available, then activates that window on execution. Moving the window is supported; replacing or resizing it requires picking the points again. Select this option before picking. Existing saved bound arrows retain this setting.

Choose the amount explicitly:

- **Wheel notches** is the default for new Scroll nodes. Picking or adjusting points changes the target and direction but preserves the selected amount mode.
- **Approximate distance:** new nodes use an explicit amount independent of marker length. Enter 1–100000 screen pixels. Existing arrow-based flows keep their saved behavior; use **Advanced → Distance source** to switch between the marker length and a typed amount.
- **Wheel notches:** choose 1–20 notches. Arrow length does not affect this mode. Each notch is 120 Windows wheel units; the receiving application and Windows settings determine actual movement. This input-only mode is the default for new nodes and remains available when distance cannot be measured.

Repicking points never changes the amount mode. It also does not turn an existing wheel node into a distance request.

Desktop scrolling needs no browser extension. The worker focuses and validates the selected window. In Approximate distance mode, it sends native wheel input in bounded increments, measures visible content displacement across several matching regions, and adjusts later input to approach the distance goal. A readable Windows accessibility scroll position supplies progress and boundary information; it is not treated as an exact physical pixel measurement. If wheel input produces confirmed no movement, a supported relative accessibility scroll operation can be tried on the same panel. An unavailable absolute accessibility setter no longer prevents wheel input.

Wheel notches sends exactly the requested native wheel count without additional accessibility scrolling. An unchanged accessibility value may belong to an outer pane even when inner content moved, so it does not fail or repeat this input. The result says **Wheel input complete (movement unverified)** when movement cannot be confirmed; injection and target errors still fail. Unknown distance is reported as unavailable, not zero.

Use **Test Scroll once** to execute only this node and see the result. Test and Run use the same window preparation and restoration. Stop interrupts a pending native scroll. Partial travel, a boundary, no movement, opposite movement, and unverified distance follow Failure or stop the flow. Blank, repetitive, animated, or obscured content may prevent confident distance measurement even though input was sent; choose Wheel notches when a fixed input count is the intended goal. When UI Automation reports a percentage change but pixels cannot be measured, the failure explains that the reported percentage does not confirm screen-pixel travel.

Native distance is approximate. The ordinary completion tolerance is 2 pixels or 3%, whichever is greater, capped at 10% for very small requests. When an actual wheel increment has been measured, rounding can allow up to half that increment, capped at 10% of the requested distance. The result reports that allowance. It never accepts an arbitrary overshoot or substitutes an accessibility percentage for visible pixel movement. Long requests remain subject to bounded runtime/input limits and can return partial travel.

After updating a development build, fully stop and relaunch the app and its Python worker. Flutter hot reload alone does not reload Python code. The updated worker logs `Scroll engine: native-feedback-v5` at startup.

For browser panels, **Browser DOM** explicitly picks the browser, tab, frame, and scroll container or an element inside it. Enter a distance in CSS pixels; these are different from physical screen pixels under display scaling or browser zoom. The extension measures actual `scrollTop`/`scrollLeft` displacement, including scroll snapping and boundaries. Browser pixel-distance requests require Flow Browser protocol version 1; an older extension now fails early with a reload instruction instead of sending an incompatible request. A connected extension alone does not switch a screen-point node to this backend.

A mouse-wheel speed test's “pixels per second” score is not the distance a panel moved. Direct DOM/accessibility scrolling also need not generate wheel events. Validate the node using its requested/observed result and visible panel movement instead of the speed score.

Existing saved area/element targets still work and are shown as **Previously saved target**. Use the on-screen target picker to replace one. Nodes without a target need screen markers or a browser element selected before they run.

## Local example

Open `examples/browser-flow/source.html` and `destination.html` in two browser windows. Import `examples/browser-flow/people-to-form.json` in Flow Builder. Pick the source container, three destination inputs, and the **Save record** button in their respective nodes. Preview should show three records. Running the example adds three rows to the destination page's local table; it sends no network requests.

## Current boundaries

Extraction takes a snapshot of currently loaded DOM rows, including rows below the viewport. It does not fetch pagination or materialize virtualized records. Load those records first or use separate flows per page. Up to 1,000 source rows are accepted per extraction.

The DOM picker cannot reach browser-internal pages, inaccessible frames, shadow DOM or embedded webviews that cannot load the Autonion extension. For a form embedded in another app, open the page in Chrome or Edge with the extension loaded. For native Windows controls, use desktop coordinates or UI Automation.

The browser workflow was tested with local fixtures and automated flow tests. Before using a new form, preview one sample record and confirm each value lands in the intended field.
