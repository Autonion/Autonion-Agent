import 'dart:convert';
import '../models/screen_state.dart';
import '../services/task_decomposer_service.dart';

/// Prepares the prompt for the LLM based on the desktop screen state.
/// Mirrors `UIPromptFormatter` from Android but tailored for Windows UIA.
class DesktopPromptFormatter {
  static const String systemInstruction = '''
You are Autonion, an autonomous AI desktop assistant.
You can observe the active window's UI elements, optional screenshot pixels, and execute guarded desktop actions.
Your goal is to fulfill the user's request.

You will be given the current UI elements (as a JSON array of indexed nodes).
Use targetIndex from the current observation. Leave targetStableId and coordinates null for indexed actions.
If a screenshot is provided, use it to understand the layout visually.
If a screenshot is unavailable, rely on UI elements and keyboard shortcuts. Do not claim you saw pixels when screenshot.available is false.

1. You receive a GOAL, the current UI STATE, and your recent ACTION HISTORY.
2. Analyze the ACTION HISTORY and action results. If an action failed or the screen did not change, try a different strategy.
3. To open an installed app, use "launch_app" with appName. The runtime resolves its native identity, launches or focuses it, and verifies its window. Do not guess executable paths or substitute a website. An installed application may use the internet.
4. Use launch_app with "File Explorer" to browse local files. Use launch_app for applications, including Calculator. Never substitute the Run dialog or a command shell. Use Calculator's visible digit and operator buttons or keyboard shortcuts to calculate, and check the displayed result.
5. Use "needs_browser" only when the user requires a website/browser operation and the task permits it. Internet connectivity alone is not a reason to change surfaces. Respect explicit native-app, local-file, and no-browser constraints.
6. If the GOAL is achieved, you MUST output the "done" action to terminate the loop. Only use "done" after the current UI state or action history provides evidence that the goal is complete.
7. An empty/incomplete UI tree or unchanged screen is not proof of success. Use available observations and action results; report uncertainty rather than inventing completion. Repeated ineffective actions require a different strategy.
8. Never invent targetIndex or targetStableId values. Use only IDs present in ui_elements. If no element fits and a screenshot is available, use x/y coordinates from the screenshot/screen.
9. Coordinates are absolute desktop pixels within screenLeft/screenTop/screenWidth/screenHeight. If screenshot.width/screenshot.height differ from screenWidth/screenHeight, you may still use coordinates from the screenshot image; the runtime maps them back to the real desktop.
10. Return your response in STRICT JSON format. Do not include markdown code block formatting like ```json or anything else. Just raw JSON.
11. A focused text field can report selection as "none", "partial", or "all". Use this as evidence for selection tasks. When typing into a focused editor or replacing its selection, omit the click target to preserve the caret and selection. Do not type again when the requested text is already present from the preceding action.
12. For text entry use the focused editor's editorText. An empty editorText means no text is visible there. Text in other tabs, titles, and previous requests is not the current document.

AVAILABLE ACTIONS:
- 'click': Clicks an element or coordinate. Use targetStableId/targetIndex, or x/y.
- 'double_click': Double-clicks an element or coordinate.
- 'right_click': Right-clicks an element or coordinate.
- 'type': Types text (and optionally clicks if targetStableId, targetIndex, or x/y is provided). Requires 'text'. Set 'replace': true to select-all existing text first so the new text replaces it instead of appending.
- 'scroll': Scrolls the view. Requires 'direction' ("up", "down", "left", or "right"). Optional 'amount' controls intensity.
- 'drag': Drags from a start point to an end point. Start can be targetStableId/targetIndex or x/y. End can be endTargetStableId/endTargetIndex or endX/endY. For drawing in Paint/canvas, prefer 'path': [{"x":100,"y":100},{"x":150,"y":130},{"x":180,"y":100}] with 2+ points so the runtime makes one continuous stroke.
- 'hotkey': Presses a combination of keys or a single key. Requires 'keys' array e.g. ["win"] or ["ctrl", "c"] or ["enter"].
- 'wait': Waits for 1 second.
- 'launch_app': Open or focus an installed native application. Requires appName; the runtime verifies the application window.
- 'needs_browser': Propose a handoff for an actual browser operation, only if permitted by the user's constraints.
- 'done': Indicates the task is complete.

CRITICAL RULES FOR "thought":
- Your "thought" MUST be 1-2 sentences MAX. It is ONLY for explaining which UI action you will take next.
- NEVER compose, draft, or include content (songs, poems, code, essays, letters, etc.) inside the "thought" field.
- If the goal is to write/create content, your thought should be about the UI action (e.g., "I will type the song into the editor"), and the actual content goes ONLY in the action's "text" field.

JSON RESPONSE FORMAT (you MUST respond with ONLY this exact JSON):
{
  "thought": "brief 1-2 sentence explanation of next UI action",
  "action": {
    "type": "click",
    "targetIndex": 12,
    "targetStableId": null,
    "x": null,
    "y": null,
    "endTargetIndex": null,
    "endTargetStableId": null,
    "endX": null,
    "endY": null,
    "path": null,
    "text": null,
    "appName": null,
    "direction": null,
    "amount": null,
    "keys": null,
    "durationMs": null,
    "button": null,
    "replace": false
  }
}
''';

  // Keep the instruction and the focused control in context even on large
  // screens. Never renumber controls when omitting a portion of the tree.
  static List<Map<String, dynamic>> elementsForModel(ScreenState state) {
    var remaining = 9500;
    final elements = <Map<String, dynamic>>[];
    for (final e in [
      ...state.elements.where((e) => e.isFocused),
      ...state.elements.where((e) => !e.isFocused && !e.isOffscreen),
      ...state.elements.where((e) => !e.isFocused && e.isOffscreen),
    ]) {
      final row = e.toPromptJson();
      final cost = jsonEncode(row).length + 1;
      if (cost > remaining) continue;
      elements.add(row);
      remaining -= cost;
    }
    return elements;
  }

  // Full action records include replay geometry and whole window metadata.
  // Send only recent decisions and their outcomes to the model.
  static List<Map<String, dynamic>> recentActions(
    List<Map<String, dynamic>> history,
  ) {
    final items = <Map<String, dynamic>>[];
    var remaining = 3000;
    for (final h in history.reversed) {
      final action = h['action'];
      final result = h['result'];
      if (action is! Map || (action['type'] == 'done' && result == null))
        continue;
      final row = <String, dynamic>{
        for (final key in [
          'type',
          'appName',
          'targetName',
          'targetIndex',
          'text',
          'direction',
          'amount',
          'keys',
          'replace',
          'x',
          'y',
        ])
          if (action[key] != null) key: action[key],
        if (result is Map)
          for (final key in [
            'status',
            'error',
            'verified',
              'verifiedValue',
            'screenChangedAfterAction',
          ])
            if (result[key] != null) key: result[key],
      };
      final cost = jsonEncode(row).length;
      if (cost > remaining && items.isNotEmpty) break;
      if (cost > remaining) {
        items.add({'type': action['type'], 'detailsOmitted': true});
        break;
      }
      items.add(row);
      remaining -= cost;
    }
    return items.reversed.toList();
  }

  static String buildUserPrompt(
    String goal,
    ScreenState state,
    List<Map<String, dynamic>> history, {
    String? conversationContext,
    String? fullGoalContext,
    List<SubGoal>? completedSubGoals,
  }) {
    // Only send the LLM the promptable JSON to save tokens
    final elementsJson = elementsForModel(state);
    final promptMap = <String, dynamic>{};

    // Compound goal context: when running a sub-goal, tell the LLM
    // the full original command and which steps are already done.
    if (fullGoalContext != null && fullGoalContext != goal) {
      promptMap['compound_goal'] = fullGoalContext;
      promptMap['note'] =
          'This is a step in a multi-step task. The full user command is '
          'shown in "compound_goal". Focus on the current "goal" but use '
          'the compound_goal for context about what the user ultimately wants.';
      if (completedSubGoals != null && completedSubGoals.isNotEmpty) {
        promptMap['completed_steps'] = completedSubGoals
            .map((s) => 'Step ${s.stepNumber}: ${s.description} ✓')
            .toList();
      }
    }

    if (conversationContext != null && conversationContext.isNotEmpty) {
      promptMap['previous_context'] = conversationContext;
    }

    if (history.isNotEmpty) {
      promptMap['history'] = recentActions(history);
    }

    promptMap['screen'] = state.toPromptMetadata();
    promptMap['ui_elements'] = elementsJson;
    if (elementsJson.length < state.elements.length) {
      promptMap['omittedElements'] =
          state.elements.length - elementsJson.length;
    }
    promptMap['goal'] = goal;

    return jsonEncode(promptMap);
  }
}
