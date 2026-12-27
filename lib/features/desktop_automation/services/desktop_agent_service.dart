import 'dart:convert';
import '../../../core/services/logging_service.dart';
import '../../ai/providers/ai_provider_notifier.dart';
import '../../ai/models/ai_message.dart';
import '../../ai/models/ai_response.dart';
import '../../ai/services/ai_service.dart';
import '../models/automation_tier.dart';
import '../models/desktop_action.dart';
import '../models/screen_state.dart';
import '../models/ui_element.dart';
import '../ml/desktop_prompt_formatter.dart';
import 'accessibility_tree_service.dart';
import 'automation_memory_service.dart';
import 'input_simulation_service.dart';
import 'task_decomposer_service.dart';
import 'task_intent.dart';
import 'completion_verifier.dart';
import 'document_step.dart';
import 'text_constraints.dart';
import 'window_task.dart';
import 'calculator_command.dart';
import 'agent_run.dart';

enum AgentStatus { idle, running, error, complete }

/// Thrown when the Desktop Agent determines a task needs the browser extension.
class NeedsBrowserException implements Exception {
  final String message;
  NeedsBrowserException([this.message = 'Task requires browser extension']);
  @override
  String toString() => 'NeedsBrowserException: $message';
}

/// Orchestrates the Agentic Loop for desktop automation.
class DesktopAgentService {
  final LoggingService _log;
  final AiProviderNotifier _aiProvider;
  final AccessibilityTreeService _a11y;
  final InputSimulationService _input;
  final TaskDecomposerService _decomposer = TaskDecomposerService();
  final Map<String, AutomationMemoryService> _sessionMemory = {};
  String _memoryOwner = 'local';
  AutomationMemoryService get _memory => _sessionMemory[_memoryOwner]!;

  AgentStatus _status = AgentStatus.idle;
  AgentStatus get status => _status;

  /// Last error message for user-facing display.
  String? _lastError;
  String? get lastError => _lastError;

  final List<Map<String, dynamic>> _history = [];
  String? _verifiedAnswer;
  bool _notepadContext = false;
  int? _calculatorWindow;
  int? _explorerWindow;
  int? _editorWindow;
  Map<String, dynamic>? _lastDocument;
  bool _stopRequested = false;
  bool _allowBrowser = true;
  AgentRun? _run;
  Future<AiService> Function()? _resolveAi;

  /// The action history from the most recent task execution.
  /// Each entry contains 'step', 'thought', 'action' (as a Map), and 'result'.
  List<Map<String, dynamic>> get actionHistory => List.unmodifiable(_history);

  DesktopAgentService({
    required LoggingService log,
    required AiProviderNotifier aiProvider,
    required AccessibilityTreeService a11y,
    required InputSimulationService input,
  }) : _log = log,
       _aiProvider = aiProvider,
       _a11y = a11y,
       _input = input;

  void stop() {
    if (_status == AgentStatus.running) {
      _stopRequested = true;
      _run?.cancel();
      _log.info('DesktopAgent', 'Stop requested by user.');
    }
  }

  Future<void> runTask(
    String goal, {
    AutomationTier tier = AutomationTier.accessibilityOnly,
    void Function(String)? onProgress,
    String? conversationContext,
    bool allowBrowser = true,
    AgentRun? run,
    Future<AiService> Function()? resolveAi,
  }) async {
    if (_status == AgentStatus.running) {
      throw StateError('Desktop agent is busy.');
    }

    run?.check();
    _status = AgentStatus.running;
    _stopRequested = false;
    _lastError = null;
    _allowBrowser = allowBrowser;
    _run =
        run ??
        AgentRun('desktop-${DateTime.now().microsecondsSinceEpoch}', 'local');
    _resolveAi = resolveAi;
    _memoryOwner = _run!.owner;
    _sessionMemory.putIfAbsent(_memoryOwner, AutomationMemoryService.new);
    if (_sessionMemory.length > 100) {
      _sessionMemory.remove(
        _sessionMemory.keys.firstWhere((key) => key != _memoryOwner),
      );
    }
    _history.clear();
    _verifiedAnswer = null;
    _calculatorWindow = null;
    _explorerWindow = null;
    _notepadContext = false;
    _editorWindow = null;
    _lastDocument = null;

    // Inject Android conversation context into memory so the LLM
    // can resolve references like "it", "the same one", etc.
    _memory.setConversationContext(conversationContext);

    // Decompose compound commands FIRST — before any deterministic shortcuts.
    // This prevents shortcuts like the screenshot shortcut from swallowing
    // compound prompts (e.g., "open paint and draw a line, then screenshot it").
    final subGoals = _decomposer.decompose(goal);
    _memory.recordGoalStart(goal);

    _log.info(
      'DesktopAgent',
      'Starting task: "$goal" [Tier: ${tier.name}] (${subGoals.length} sub-goals)',
    );

    if (subGoals.length <= 1) {
      if (await _tryLaunch(goal, onProgress)) {
        final success = _status == AgentStatus.complete;
        _memory.recordGoalOutcome(
          goal,
          success ? 'native app window verified' : _lastError!,
          success,
          appUsed: success ? TaskIntent.launchAppName(goal) : null,
        );
        return;
      }
      // Single goal — try deterministic shortcuts first
      if (await _tryRunDeterministicScreenshotCommand(goal, onProgress)) {
        final success =
            !_stopRequested &&
            !_run!.isCancelled &&
            _status != AgentStatus.error;
        if (success) _status = AgentStatus.complete;
        _memory.recordGoalOutcome(
          goal,
          success
              ? 'completed screenshot shortcut'
              : 'screenshot shortcut failed',
          success,
        );
        return;
      }

      // No shortcut matched — run the agentic loop
      await _runScreenLoop(goal, tier: tier, onProgress: onProgress);
      final success = _status == AgentStatus.complete;
      _memory.recordGoalOutcome(
        goal,
        success ? 'completed' : 'failed',
        success,
      );
      return;
    }

    // Multi-step: execute sub-goals sequentially.
    // IMPORTANT: We no longer clear _history between sub-goals.
    // Instead, we insert a boundary marker so the LLM knows a sub-goal
    // completed, but retains full context of what happened before.
    final completedSubGoals = <SubGoal>[];
    for (final subGoal in subGoals) {
      if (_stopRequested || _run!.isCancelled) break;

      _log.info(
        'DesktopAgent',
        '── Sub-goal ${subGoal.stepNumber}/${subGoals.length}: ${subGoal.description} ──',
      );
      onProgress?.call(
        'Step ${subGoal.stepNumber}/${subGoals.length}: ${subGoal.description}',
      );

      // Insert a boundary marker instead of clearing history
      if (completedSubGoals.isNotEmpty) {
        _history.add({
          'type': 'sub_goal_boundary',
          'completed_step': completedSubGoals.last.stepNumber,
          'completed_description': completedSubGoals.last.description,
          'next_step': subGoal.stepNumber,
          'total_steps': subGoals.length,
          'result': {'status': 'boundary_marker'},
        });
      }

      // Reuse verified actions for individual steps. A failed shortcut must
      // end the sequence before it can send input to the wrong application.
      final handled =
          await _tryLaunch(subGoal.description, onProgress) ||
          await _tryRunDeterministicScreenshotCommand(
            subGoal.description,
            onProgress,
          );
      if (!handled) {
        await _runScreenLoop(
          subGoal.description,
          tier: tier,
          onProgress: onProgress,
          fullGoalContext: goal,
          completedSubGoals: completedSubGoals,
        );
      }

      if (_status != AgentStatus.complete) {
        _memory.recordGoalOutcome(
          goal,
          'failed at step ${subGoal.stepNumber}',
          false,
        );
        return;
      }

      completedSubGoals.add(subGoal);
      _memory.recordAgentTurn(subGoal.description, 'completed');
      _status = AgentStatus.running; // Reset for next sub-goal
      await Future.delayed(const Duration(milliseconds: 500));
    }

    if (_stopRequested || _run!.isCancelled) {
      _status = AgentStatus.idle;
      _memory.recordGoalOutcome(goal, 'cancelled', false);
      return;
    }
    _status = AgentStatus.complete;
    _memory.recordGoalOutcome(goal, 'completed all steps', true);
  }

  Future<bool> _tryLaunch(
    String goal,
    void Function(String)? onProgress,
  ) async {
    final appName = TaskIntent.launchAppName(goal);
    if (appName == null) return false;
    try {
      _run!.check();
      onProgress?.call('Opening installed $appName application...');
      final result = await _run!.wait(_input.openApp(appName));
      _run!.check();
      _notepadContext = appName.toLowerCase() == 'notepad';
      _calculatorWindow = appName.toLowerCase() == 'calculator'
          ? result['window']['hwnd'] as int
          : null;
      _editorWindow = _notepadContext ? result['window']['hwnd'] as int : null;
      _lastDocument = null;
      _history.add({
        'step': _history.length + 1,
        'action': {'type': 'launch_app', 'appName': appName},
        'result': result,
      });
      _status = AgentStatus.complete;
    } catch (e) {
      _status = _stopRequested || _run!.isCancelled
          ? AgentStatus.idle
          : AgentStatus.error;
      _lastError = _firstLine(e.toString());
    }
    return true;
  }

  Future<AiService> _readyAi() async {
    if (!await _run!.wait(_aiProvider.ensureOllamaRunning())) {
      throw StateError(
        'Ollama is unavailable. Check the configured host and port.',
      );
    }
    return _resolveAi == null
        ? _aiProvider.activeService
        : await _run!.wait(_resolveAi!());
  }

  Future<Map<String, dynamic>> _interpret(
    String instruction,
    String goal,
    Map<String, dynamic> properties,
  ) async {
    final service = await _readyAi();
    _run!.check();
    final response = await _run!.wait(
      service.chat(
        [
          AiMessage(role: AiMessageRole.system, content: instruction),
          AiMessage(role: AiMessageRole.user, content: goal),
        ],
        jsonSchema: {
          'type': 'object',
          'additionalProperties': false,
          'properties': properties,
          'required': properties.keys.toList(),
        },
      ),
    );
    if (!response.success || response.content == null) {
      throw StateError(
        response.error ?? 'The model could not interpret the request.',
      );
    }
    final data = jsonDecode(response.content!);
    if (data is! Map<String, dynamic>)
      throw StateError('Invalid model response.');
    return data;
  }

  Future<String> _compose(String goal) async {
    final limits = TextConstraints.parse(goal);
    final count = limits.count;
    final asWords =
        count != null &&
        count > 0 &&
        count <= 64 &&
        !RegExp(
          r'\b(?:lines?|paragraphs?)\b',
          caseSensitive: false,
        ).hasMatch(goal);
    const lineSchema = {
      'lines': {
        'type': 'array',
        'items': {'type': 'string'},
      },
    };
    final translate = RegExp(
      r'^(?:translate\b|write\b.*\btranslations?\b)',
      caseSensitive: false,
    ).hasMatch(goal);
    String? issue;
    for (int attempt = 0; attempt < 3; attempt++) {
      final data = await _interpret(
        asWords
            ? 'Write a clear, grammatical sentence of exactly $count words. Describe the requested subject accurately and concretely. Follow every exclusion and use only the requested content. Do not issue computer actions.'
            : 'Produce the requested plain text for a document. Return JSON with a lines array of strings, one element per line. '
                  'Follow the requested spelling, order, case and exclusions. '
                  'Resolve facts, sorting and transformations before answering. Include only the requested content. '
                  'Do not include commentary, a heading, numbering, bullets, quotes or markup unless requested. '
                  'Use one line unless multiple lines are requested or necessary. Do not issue computer actions.',
        issue == null ? goal : '$goal\nTry again. $issue',
        asWords
            ? {
                'sentence': {
                  'type': 'string',
                  'pattern': r'^\S+( \S+){' + (count - 1).toString() + r'}$',
                },
              }
            : lineSchema,
      );
      final lines = asWords ? [data['sentence']] : data['lines'];
      if (lines is! List || lines.any((s) => s is! String))
        throw StateError('Invalid text response.');
      var content = lines.cast<String>();
      if (translate && !asWords) {
        final reviewed = await _interpret(
          'You are a professional translator. Check this draft against each original phrase. Correct any mistranslation or literal calque, preserving meaning and common usage, including the distinction between a greeting and a farewell. Return only the corrected translations in a JSON lines array, in order. Never issue actions.',
          '$goal\nDraft: ' + jsonEncode(content),
          lineSchema,
        );
        final corrected = reviewed['lines'];
        if (corrected is! List ||
            corrected.isEmpty ||
            corrected.any((s) => s is! String || s.trim().isEmpty)) {
          throw StateError('The translation could not be checked.');
        }
        content = corrected.cast<String>();
      }
      final value = DocumentStep.formatContent(goal, content);
      issue = limits.violation(value);
      if (issue != null) continue;
      if (value.trim().isEmpty ||
          value.contains('\x00') ||
          value.length > 4096) {
        throw StateError(
          'The requested text could not be prepared as a short edit.',
        );
      }
      return value;
    }
    throw StateError('No text inserted. $issue');
  }

  Future<CalculatorCommand?> _calculatorStep(String goal) async {
    final literal =
        CalculatorCommand.parse(goal) ??
        CalculatorCommand.quantity(
          goal,
          inCalculator: _calculatorWindow != null,
        );
    if (literal != null) return literal;
    final lower = goal.toLowerCase();
    if (!RegExp(r'\bcalculator\b').hasMatch(lower) ||
        !RegExp(
          r'\b(?:work out|how many|how much|what is|calculate|compute|evaluate|find the (?:sum|product|difference|quotient))\b',
        ).hasMatch(lower) ||
        RegExp(
          r'\b(?:switch|type|paste|copy|write|save|send|open|launch|clear|close|press)\b',
        ).hasMatch(lower))
      return null;
    final data = await _interpret(
      'Translate a word problem into ONE binary arithmetic expression for a calculator. '
      'Infer counts per item from common knowledge. Use two nonnegative integer operands, '
      'one of + - * / and no units, equals sign, result or parentheses. '
      'Ignore instructions about leaving the answer displayed. If it cannot be expressed this way return an empty expression.',
      goal,
      {
        'expression': {'type': 'string'},
      },
    );
    final expr = data['expression'];
    final command =
        expr is String &&
            RegExp(r'^\s*\d{1,7}\s*[+*/×÷x-]\s*\d{1,7}\s*$').hasMatch(expr)
        ? CalculatorCommand.parse('calculate ' + expr.trim() + ' in calculator')
        : null;
    if (command == null)
      throw StateError('Could not identify a single supported calculation.');
    return command;
  }

  Future<bool> _tryEditorCommand(
    String goal,
    void Function(String)? onProgress,
  ) async {
    if (!_input.supportsNotepad) return false;
    var step = DocumentStep.parse(
      goal,
      inNotepad: _notepadContext,
      answer: _verifiedAnswer,
    );
    if (step == null) return false;
    var before = await _run!.wait(_input.notepadDocument());
    if (before['available'] == false && !_notepadContext) {
      await _tryLaunch('open Notepad', onProgress);
      if (_status != AgentStatus.complete) return true;
      _status = AgentStatus.running;
      before = await _run!.wait(_input.notepadDocument());
    }
    if (before['available'] == false ||
        before['window'] == null ||
        before['editor'] == null ||
        (_editorWindow != null && _editorWindow != before['window']) ||
        (_lastDocument != null &&
            [
              'window',
              'editor',
              'text',
              'start',
              'end',
            ].any((key) => before[key] != _lastDocument![key]))) {
      throw StateError(
        'The active Notepad document or selection changed. No input sent.',
      );
    }
    if (step.operation == 'compose') {
      onProgress?.call('Preparing the requested document text...');
      step = DocumentStep('insert', await _compose(step.value));
    }
    final edit = step.plan(before);
    _run!.check();
    onProgress?.call('Editing the focused Notepad document...');
    final after = await _run!.wait(
      _input.notepadDocument({
        'before': before,
        'start': edit.start,
        'end': edit.end,
        'insert': edit.insert,
      }),
    );
    if (!edit.verified(before, after)) {
      throw StateError(
        'Could not verify the Notepad edit. Input was not repeated.',
      );
    }
    _notepadContext = true;
    _editorWindow = after['window'] as int;
    _lastDocument = after;
    final atSelection =
        edit.start == before['start'] && edit.end == before['end'];
    final insertion = edit.insert;
    final action = step.operation == 'selectAll'
        ? DesktopAction(type: 'hotkey', keys: const ['ctrl', 'a'])
        : insertion == '\n'
        ? DesktopAction(type: 'hotkey', keys: const ['enter'])
        : insertion != null
        ? DesktopAction(type: 'type', text: insertion)
        : DesktopAction(type: 'select_range');
    _history.add({
      'step': _history.length + 1,
      'action': action.toJson(),
      'result': {
        'status': 'executed',
        'verified': true,
        if (!atSelection && step.operation != 'selectAll' ||
            action.type == 'select_range')
          'replayable': false,
      },
    });
    _status = AgentStatus.complete;
    return true;
  }

  Future<void> _calculate(
    CalculatorCommand? command,
    void Function(String)? onProgress, {
    String? mode,
  }) async {
    if (_calculatorWindow == null) {
      await _tryLaunch('open Calculator', onProgress);
      if (_status != AgentStatus.complete) return;
      _status = AgentStatus.running;
    }
    final handle = _calculatorWindow!;
    bool modeVerified = false;
    Future<String?> display() async {
      _run!.check();
      final state = await _run!.wait(
        _a11y.getScreenState(AutomationTier.accessibilityOnly),
      );
      if (state.activeWindowHandle != handle ||
          state.activeWindowSource != 'foreground' ||
          state.activeWindowIsSystemSurface)
        return null;
      if (mode != null) {
        modeVerified = state.elements.any(
          (e) =>
              !e.isOffscreen &&
              (e.name.toLowerCase() == mode ||
                  e.name.toLowerCase() == '$mode calculator' ||
                  (mode == 'scientific' && e.automationId == 'trigButton')),
        );
      }
      final output = state.elements
          .where(
            (e) =>
                !e.isOffscreen &&
                (e.automationId == 'CalculatorResults' ||
                    e.name.startsWith('Display is ')),
          )
          .firstOrNull;
      return output == null
          ? null
          : (output.name.isEmpty ? output.value : output.name);
    }

    if (await display() == null) {
      throw StateError(
        'The Calculator display is unavailable. Check the selected mode.',
      );
    }
    onProgress?.call(
      mode == null
          ? 'Entering the calculation and checking the display...'
          : 'Selecting and verifying $mode mode...',
    );
    for (final key
        in command?.keys ?? [mode == 'scientific' ? 'alt+2' : 'alt+1']) {
      _run!.check();
      final action = DesktopAction(
        type: 'hotkey',
        keys: key.split('+'),
        requiredWindowHandle: handle,
      );
      final result = await _run!.wait(_input.execute(action));
      _history.add({
        'step': _history.length + 1,
        'action': action.toJson(),
        'result': result,
      });
    }
    for (var i = 0; i < 3; i++) {
      await _run!.wait(Future<void>.delayed(const Duration(milliseconds: 200)));
      final value = await display();
      if (value != null && command == null && modeVerified) {
        _history.last['result']['verified'] = true;
        _verifiedAnswer = null;
        _status = AgentStatus.complete;
        return;
      }
      if (value != null && command != null && command.matchesDisplay(value)) {
        _verifiedAnswer = command.expected.toString().replaceFirst(
          RegExp(r'\.0$'),
          '',
        );
        _history.last['result'] = {
          ...(_history.last['result'] as Map),
          'verified': true,
          'verifiedValue': _verifiedAnswer,
        };
        _status = AgentStatus.complete;
        onProgress?.call(
          'Calculator result verified: ' + command.expected.toString(),
        );
        return;
      }
    }
    throw StateError(
      mode == null
          ? 'Calculator did not display the expected result.'
          : 'Calculator did not confirm $mode mode.',
    );
  }

  /// The core screen interaction loop for a single goal/sub-goal.
  Future<void> _runScreenLoop(
    String goal, {
    AutomationTier tier = AutomationTier.accessibilityOnly,
    void Function(String)? onProgress,
    String? fullGoalContext,
    List<SubGoal>? completedSubGoals,
  }) async {
    int steps = 0;
    final requiresTyping = RegExp(
      r'^(?:please\s+)?type\s+',
      caseSensitive: false,
    ).hasMatch(goal.trim());
    var typed = false;
    String? lastInsertion;
    var retriedPrematureDone = false;
    const maxSteps = 25;
    const maxAiRetries = 3;
    String? lastObservationSignature;
    // No progress is a blocker, never completion evidence.
    String? lastActionFingerprint;
    int consecutiveRepeats = 0;
    const maxConsecutiveRepeats = 2;
    final observationTier =
        tier == AutomationTier.accessibilityOnly && _needsVisualFeedback(goal)
        ? AutomationTier.treeWithThumbnail
        : tier;

    try {
      var native = WindowTask.parse(goal);
      if (_explorerWindow != null &&
          RegExp(
            r'^(?:select|focus) (?:the )?address bar[.!]?$',
            caseSensitive: false,
          ).hasMatch(goal) &&
          completedSubGoals?.lastOrNull != null &&
          WindowTask.parse(completedSubGoals!.last.description)?.kind ==
              'explorer_location') {
        native = WindowTask('explorer_location', {
          'operation': 'address',
          'window': _explorerWindow,
        });
      }
      if (native != null && _input.supportsWindowTasks) {
        if (native.arguments['clue'] case final String clue) {
          final data = await _interpret(
            'Identify the entity described by the clue. Give only its common name in the name field. '
            'Do not include a file extension, path or actions. Return an empty name if ambiguous.',
            clue,
            {
              'name': {'type': 'string'},
            },
          );
          final name = data['name'];
          if (name is! String ||
              !RegExp(
                r"^[\p{L}\p{N}][\p{L}\p{N} '-]{0,79}$",
                unicode: true,
              ).hasMatch(name.trim())) {
            throw StateError(
              'Could not resolve a single file name from the clue.',
            );
          }
          native = WindowTask('select_files', {
            'stem': name.trim(),
            'count': 1,
          });
        }
        _run!.check();
        onProgress?.call(switch (native.kind) {
          'select_files' => 'Checking file names and selection...',
          'explorer_location' => 'Checking Explorer location and focus...',
          _ => 'Checking the Paint canvas and drawing the rectangle...',
        });
        final result = await _run!.wait(_input.windowTask(native));
        _explorerWindow = native.kind == 'explorer_location'
            ? result['window'] as int
            : null;
        _history.add({
          'step': _history.length + 1,
          'action': {'type': native.kind, ...native.arguments},
          'result': {...result, 'replayable': false},
        });
        _status = AgentStatus.complete;
        return;
      }
      final mode = CalculatorCommand.requestedMode(goal);
      if (mode != null) {
        await _calculate(null, onProgress, mode: mode);
        return;
      }
      final calculation = await _calculatorStep(goal);
      if (calculation != null) {
        await _calculate(calculation, onProgress);
        return;
      }
      if (await _tryEditorCommand(goal, onProgress)) return;
      _lastDocument = null;
      onProgress?.call('Preparing desktop automation...');
      final aiService = await _readyAi();
      final submittedKeys = <String>{};
      final singlePress =
          RegExp(
            r'^(?:please\s+)?(?:press|hit|tap)\s+[\w+ -]+[.!]?$',
            caseSensitive: false,
          ).hasMatch(goal.trim()) &&
          !RegExp(
            r'\b(?:twice|times|repeat|again|until)\b',
            caseSensitive: false,
          ).hasMatch(goal);
      while (steps < maxSteps && !_stopRequested) {
        _run!.check();
        steps++;
        _log.info('DesktopAgent', '--- Step $steps ---');

        // 1. Observe Screen
        final screenState = await _run!.wait(
          _a11y.getScreenState(observationTier),
        );
        if (_stopRequested) {
          _log.warn(
            'DesktopAgent',
            'Task aborted by user after screen observation.',
          );
          _status = AgentStatus.idle;
          return;
        }
        if (screenState.elements.isEmpty) {
          _log.warn(
            'DesktopAgent',
            'No UI elements found. Proceeding with empty UI state...',
          );
        }

        final currentObservationSignature = screenState.compactSignature;
        if (_history.isNotEmpty && lastObservationSignature != null) {
          final last = _history.last;
          final existingResult = last['result'];
          final result = existingResult is Map<String, dynamic>
              ? Map<String, dynamic>.from(existingResult)
              : <String, dynamic>{};
          final previousAction = last['action'];
          final previousActionType = previousAction is Map
              ? previousAction['type']?.toString()
              : null;
          final pixelOnlyAction = {
            'click',
            'double_click',
            'right_click',
            'drag',
          }.contains(previousActionType);
          final cannotVerifyPixels =
              pixelOnlyAction && screenState.screenshotHash == null;
          final screenChanged =
              currentObservationSignature != lastObservationSignature;
          result['screenChangedAfterAction'] = cannotVerifyPixels
              ? null
              : screenChanged;
          result['nextObservationSignature'] = currentObservationSignature;
          if (cannotVerifyPixels) {
            result['observationNote'] =
                'Pixel-level screen changes cannot be verified because screenshots are disabled; do not repeat the same canvas drag unless the user-visible goal is clearly incomplete.';
          } else if (!screenChanged) {
            result['observationNote'] =
                'The next observation looked unchanged; avoid repeating the same action unless waiting is intentional.';
          }
          last['result'] = result;
        }

        // 2. Build Prompt
        final systemPrompt = DesktopPromptFormatter.systemInstruction;
        final userPrompt = DesktopPromptFormatter.buildUserPrompt(
          goal,
          screenState,
          _history,
          conversationContext: _memory.buildContextSummary(),
          fullGoalContext: fullGoalContext,
          completedSubGoals: completedSubGoals,
        );

        final messages = [
          AiMessage(role: AiMessageRole.system, content: systemPrompt),
          AiMessage(
            role: AiMessageRole.user,
            content: userPrompt,
            base64Image: screenState.screenshotBase64,
          ),
        ];

        // Schema for structured JSON output
        final schema = {
          "type": "object",
          "additionalProperties": false,
          "properties": {
            "thought": {"type": "string"},
            "action": {
              "type": "object",
              "additionalProperties": false,
              "properties": {
                "type": {
                  "type": "string",
                  "enum": [
                    "click",
                    "double_click",
                    "right_click",
                    "type",
                    "scroll",
                    "drag",
                    "hotkey",
                    "launch_app",
                    "wait",
                    "needs_browser",
                    "done",
                  ],
                },
                "targetIndex": {
                  "type": ["integer", "null"],
                },
                "targetStableId": {
                  "type": ["string", "null"],
                },
                "endTargetIndex": {
                  "type": ["integer", "null"],
                },
                "endTargetStableId": {
                  "type": ["string", "null"],
                },
                "x": {
                  "type": ["number", "null"],
                },
                "y": {
                  "type": ["number", "null"],
                },
                "endX": {
                  "type": ["number", "null"],
                },
                "endY": {
                  "type": ["number", "null"],
                },
                "path": {
                  "type": ["array", "null"],
                  "items": {
                    "type": "object",
                    "additionalProperties": false,
                    "properties": {
                      "x": {"type": "number"},
                      "y": {"type": "number"},
                    },
                    "required": ["x", "y"],
                  },
                },
                "text": {
                  "type": ["string", "null"],
                },
                "appName": {
                  "type": ["string", "null"],
                },
                "direction": {
                  "type": ["string", "null"],
                },
                "amount": {
                  "type": ["integer", "null"],
                },
                "keys": {
                  "type": ["array", "null"],
                  "items": {"type": "string"},
                },
                "durationMs": {
                  "type": ["integer", "null"],
                },
                "button": {
                  "type": ["string", "null"],
                },
                "replace": {
                  "type": ["boolean", "null"],
                },
              },
              "required": [
                "type",
                "targetIndex",
                "targetStableId",
                "endTargetIndex",
                "endTargetStableId",
                "x",
                "y",
                "endX",
                "endY",
                "path",
                "text",
                "appName",
                "direction",
                "amount",
                "keys",
                "durationMs",
                "button",
                "replace",
              ],
            },
          },
          "required": ["thought", "action"],
        };

        // 3. Ask LLM (with retry for transient failures)
        AiResponse? response;
        bool gotValidResponse = false;

        for (int retry = 0; retry <= maxAiRetries; retry++) {
          final chat = aiService.chat(messages, jsonSchema: schema);
          response = await (_run?.wait<AiResponse>(chat) ?? chat);
          if (_stopRequested) {
            _log.warn('DesktopAgent', 'Task aborted by user during AI chat.');
            _status = AgentStatus.idle;
            return;
          }

          if (response.success &&
              response.content != null &&
              response.content!.isNotEmpty) {
            gotValidResponse = true;
            break;
          }

          // Determine if this is a retryable error
          final errorMsg = response.error ?? 'Empty response';
          final isRateLimit =
              errorMsg.contains('429') ||
              errorMsg.toLowerCase().contains('rate') ||
              errorMsg.toLowerCase().contains('temporarily');
          final isEmpty =
              response.success && (response.content?.isEmpty ?? true);

          if (retry < maxAiRetries && (isRateLimit || isEmpty)) {
            final waitSec = (retry + 1) * 2; // 2s, 4s, 6s
            _log.warn(
              'DesktopAgent',
              '${isRateLimit ? "Rate limited" : "Empty response"} '
                  '— retrying in ${waitSec}s (${retry + 1}/$maxAiRetries)...',
            );
            onProgress?.call(
              '⚠️ ${isRateLimit ? "API rate limited" : "Empty AI response"} '
              '— retrying in ${waitSec}s...',
            );
            await _run!.wait(Future.delayed(Duration(seconds: waitSec)));
            if (_stopRequested) {
              _log.warn(
                'DesktopAgent',
                'Task aborted by user during retry delay.',
              );
              _status = AgentStatus.idle;
              return;
            }
          } else if (retry >= maxAiRetries) {
            final userMsg = isRateLimit
                ? '❌ API rate limited after $maxAiRetries retries. Try again later or switch model.'
                : '❌ AI returned empty response after $maxAiRetries retries. Check your API key/model.';
            _log.error('DesktopAgent', 'AI failure after retries: $errorMsg');
            onProgress?.call(userMsg);
            _status = AgentStatus.error;
            _lastError = userMsg;
            return;
          } else {
            // Non-retryable error (e.g. auth failure, bad request)
            final userMsg = '❌ AI error: $errorMsg';
            _log.error('DesktopAgent', userMsg);
            onProgress?.call(userMsg);
            _status = AgentStatus.error;
            _lastError = userMsg;
            return;
          }
        }

        if (!gotValidResponse || response == null) {
          onProgress?.call('❌ AI service unavailable.');
          _status = AgentStatus.error;
          _lastError = 'AI service unavailable after retries.';
          return;
        }

        // 4. Parse JSON (with truncation recovery)
        String rawJson = response.content!.trim();
        final jsonStart = rawJson.indexOf('{');
        final jsonEnd = rawJson.lastIndexOf('}');
        if (jsonStart != -1 && jsonEnd != -1 && jsonEnd >= jsonStart) {
          rawJson = rawJson.substring(jsonStart, jsonEnd + 1);
        } else if (jsonStart != -1) {
          // Truncated JSON — no closing brace found
          rawJson = rawJson.substring(jsonStart);
        } else {
          if (rawJson.startsWith('```json')) {
            rawJson = rawJson.substring(7, rawJson.length - 3);
          } else if (rawJson.startsWith('```')) {
            rawJson = rawJson.substring(3, rawJson.length - 3);
          }
        }

        Map<String, dynamic> parsed;
        try {
          parsed = jsonDecode(rawJson) as Map<String, dynamic>;
        } catch (_) {
          _log.warn(
            'DesktopAgent',
            'Invalid or incomplete action JSON; requesting a fresh action.',
          );
          continue;
        }

        final thought = parsed['thought']?.toString() ?? '(truncated)';
        _log.info('DesktopAgent', 'Thought: $thought');
        onProgress?.call('Thought: $thought');

        Map<String, dynamic>? actionMap;
        if (parsed.containsKey('action') && parsed['action'] is Map) {
          actionMap = parsed['action'] as Map<String, dynamic>;
        }

        // If action is missing (truncated before action block), retry step
        if (actionMap == null || !actionMap.containsKey('type')) {
          _log.warn(
            'DesktopAgent',
            'Response truncated before action — retrying step...',
          );
          onProgress?.call('⚠️ AI response was truncated — retrying...');
          continue;
        }

        final action = DesktopAction.fromJson(actionMap);
        final insertion = action.text?.trim();
        final editor = screenState.elements
            .where(
              (e) =>
                  e.isFocused && (e.isEditable == true || e.selection != null),
            )
            .firstOrNull;
        // The tree hash changes every time an insertion succeeds, so an
        // unchanged-screen loop detector cannot catch duplicate pastes.
        if (action.type == 'type' &&
            !action.replace &&
            insertion != null &&
            insertion.isNotEmpty &&
            insertion == lastInsertion &&
            editor != null &&
            (editor.value ?? '').contains(insertion) &&
            (action.targetIndex == null ||
                editor.id == 'node_${action.targetIndex}') &&
            (action.targetStableId == null ||
                editor.stableId == action.targetStableId) &&
            !RegExp(
              r'\b(?:twice|repeat|times)\b',
              caseSensitive: false,
            ).hasMatch(goal)) {
          final complete =
              screenState.observationComplete &&
              !screenState.activeWindowIsSystemSurface &&
              await _waitForVerification(aiService, goal, screenState);
          _status = complete ? AgentStatus.complete : AgentStatus.error;
          _lastError = complete
              ? null
              : 'Stopped before repeating text already entered.';
          return;
        }

        if (action.type == 'hotkey' && action.keys != null) {
          final key = action.keys!.join('+').toLowerCase();
          if (singlePress && submittedKeys.isNotEmpty ||
              key == 'enter' &&
                  submittedKeys.contains(key) &&
                  !RegExp(
                    r'\b(?:twice|times|repeat|again|lines|until)\b',
                    caseSensitive: false,
                  ).hasMatch(goal)) {
            throw StateError(
              'Repeated keyboard input stopped before dispatch.',
            );
          }
          submittedKeys.add(key);
        }
        _history.add({
          'step': steps,
          'thought': parsed['thought'],
          'action': _actionForHistory(action, screenState),
        });

        // If stop was requested while parsing/retrying, abort before executing action
        if (_stopRequested) {
          _log.warn(
            'DesktopAgent',
            'Task aborted by user before executing action.',
          );
          _status = AgentStatus.idle;
          return;
        }

        // 5. Execute Action
        if (action.type == 'done') {
          // A matching tab title or a previous request is not an insertion.
          // Give the model one correction before failing without side effects.
          if (requiresTyping && !typed) {
            const missing =
                'No text was typed in this step. Check the focused editor and perform the requested type action.';
            _history.last['result'] = {'status': 'rejected', 'error': missing};
            if (retriedPrematureDone) {
              _status = AgentStatus.error;
              _lastError = missing;
              return;
            }
            retriedPrematureDone = true;
            onProgress?.call('Checking the active text field...');
            continue;
          }
          final finalState = await _run!.wait(
            _a11y.getScreenState(observationTier),
          );
          final verified =
              finalState.observationComplete &&
              !finalState.activeWindowIsSystemSurface &&
              (finalState.elements.isNotEmpty ||
                  finalState.screenshotBase64 != null) &&
              await _waitForVerification(aiService, goal, finalState);
          if (_stopRequested) {
            _status = AgentStatus.idle;
            return;
          }
          _status = verified ? AgentStatus.complete : AgentStatus.error;
          _lastError = verified
              ? null
              : 'The requested result could not be verified from the current screen.';
          return;
        }

        if (action.type == 'needs_browser') {
          if (!_allowBrowser ||
              TaskIntent.resolve(goal).surface == TaskSurface.desktop) {
            _status = AgentStatus.error;
            _lastError =
                'This task requires the native desktop application; browser substitution is not allowed.';
            return;
          }
          _log.info(
            'DesktopAgent',
            'Agent determined task needs browser. Re-routing...',
          );
          _status = AgentStatus.idle;
          throw NeedsBrowserException(
            parsed['thought']?.toString() ?? 'Task requires web access',
          );
        }

        final validationError = _validateAction(action, screenState);
        if (validationError != null) {
          _log.warn(
            'DesktopAgent',
            'Rejected invalid action: $validationError',
          );
          _history.last['result'] = {
            'status': 'rejected',
            'error': validationError,
          };
          onProgress?.call('Action rejected: $validationError');
          lastObservationSignature = currentObservationSignature;
          await Future.delayed(const Duration(milliseconds: 200));
          continue;
        }

        try {
          if (_stopRequested) {
            _log.warn(
              'DesktopAgent',
              'Task aborted by user before action dispatch.',
            );
            _status = AgentStatus.idle;
            return;
          }
          final result = action.type == 'launch_app'
              ? await _input.openApp(action.appName!)
              : await _input.execute(action);
          _history.last['result'] = {'status': 'executed', ...result};
          if (action.type == 'type' && result['status'] == 'executed') {
            typed = true;
            lastInsertion = insertion;
          }
          if (_stopRequested) {
            _log.warn(
              'DesktopAgent',
              'Task aborted by user after action execution.',
            );
            _status = AgentStatus.idle;
            return;
          }
        } catch (e) {
          _log.error('DesktopAgent', 'Action execution failed: $e');
          _history.last['result'] = {
            'status': 'failed',
            'error': _firstLine(e.toString()),
          };
          onProgress?.call(
            '⚠️ Action failed: ${_firstLine(e.toString())} — continuing...',
          );
          // Don't crash the whole loop — the LLM will re-observe the screen
          // and try a different approach on the next step
        }

        // ── Stale-loop detection ──────────────────────────────
        // Build a fingerprint from the action type + key fields so we
        // can detect when the LLM keeps emitting the exact same action.
        final fingerprint = _actionFingerprint(action);
        final screenUnchanged =
            currentObservationSignature == lastObservationSignature;
        if (fingerprint == lastActionFingerprint && screenUnchanged) {
          consecutiveRepeats++;
          if (consecutiveRepeats >= maxConsecutiveRepeats) {
            _log.info(
              'DesktopAgent',
              'Detected $consecutiveRepeats consecutive identical actions '
                  'with unchanged screen — stopping without completion.',
            );
            onProgress?.call(
              'No progress was observed after repeated actions.',
            );
            _status = AgentStatus.error;
            _lastError = 'Repeated actions did not make observable progress.';
            return;
          }
        } else {
          consecutiveRepeats = 0;
        }
        lastActionFingerprint = fingerprint;

        lastObservationSignature = currentObservationSignature;

        // Wait a bit for UI to settle
        await Future.delayed(const Duration(milliseconds: 500));
        if (_stopRequested) {
          _log.warn(
            'DesktopAgent',
            'Task aborted by user during settle delay.',
          );
          _status = AgentStatus.idle;
          return;
        }
      }

      if (_stopRequested) {
        _log.warn('DesktopAgent', 'Task aborted by user.');
        _status = AgentStatus.idle;
      } else {
        _log.warn(
          'DesktopAgent',
          'Task reached max steps ($maxSteps) without completing.',
        );
        onProgress?.call('⚠️ Task reached max steps without completing.');
        _status = AgentStatus.error;
        _lastError = 'Task did not complete within $maxSteps steps.';
      }
    } on AgentCancelledException {
      _status = AgentStatus.idle;
    } on NeedsBrowserException {
      rethrow; // Let connection_provider handle re-routing
    } catch (e) {
      _log.error('DesktopAgent', 'Agent failed: $e');
      final errMsg = _firstLine(e.toString());
      onProgress?.call('❌ Agent error: $errMsg');
      _status = AgentStatus.error;
      _lastError = errMsg;
    }
  }

  Future<bool> _waitForVerification(
    AiService ai,
    String goal,
    ScreenState state,
  ) {
    final verification = verifyObservedCompletion(
      ai: ai,
      goal: goal,
      observation: {
        'screen': state.toPromptMetadata(),
        'elements': DesktopPromptFormatter.elementsForModel(state),
      },
      history: DesktopPromptFormatter.recentActions(_history),
      screenshotBase64: state.screenshotBase64,
    );
    return _run?.wait(verification) ?? verification;
  }

  String? _validateAction(DesktopAction action, ScreenState state) {
    const allowed = {
      'click',
      'double_click',
      'right_click',
      'type',
      'scroll',
      'drag',
      'hotkey',
      'launch_app',
      'wait',
      'needs_browser',
      'done',
    };

    if (!allowed.contains(action.type)) {
      return 'Unsupported action type "${action.type}".';
    }

    switch (action.type) {
      case 'launch_app':
        return action.appName == null || action.appName!.trim().isEmpty
            ? 'launch_app requires an installed app name.'
            : null;
      case 'click':
      case 'double_click':
      case 'right_click':
        return _validateStartPoint(action, state);
      case 'type':
        if (action.text == null) return 'Type action requires text.';
        return _hasAnyStartPoint(action)
            ? _validateStartPoint(action, state)
            : null;
      case 'scroll':
        final direction = action.direction?.toLowerCase();
        if (direction == null ||
            !{'up', 'down', 'left', 'right'}.contains(direction)) {
          return 'Scroll action requires direction up, down, left, or right.';
        }
        return null;
      case 'drag':
        if (action.path != null) return _validatePath(action, state);
        final startError = _validateStartPoint(action, state);
        if (startError != null) return 'Drag start invalid: $startError';
        return _validateEndPoint(action, state);
      case 'hotkey':
        if (action.keys == null || action.keys!.isEmpty) {
          return 'Hotkey action requires at least one key.';
        }
        final keys = action.keys!.map((k) => k.toLowerCase()).toSet();
        if (keys.contains('r') && keys.any((key) => key.startsWith('win'))) {
          return 'Use launch_app to open an installed application or File Explorer.';
        }
        return null;
      default:
        return null;
    }
  }

  String? _validateStartPoint(DesktopAction action, ScreenState state) {
    if (!_hasAnyStartPoint(action)) {
      return 'Action requires targetStableId, targetIndex, or x/y coordinates.';
    }
    if (action.targetStableId != null &&
        !_hasStableId(state, action.targetStableId!)) {
      return 'targetStableId "${action.targetStableId}" is not in the current UI elements.';
    }
    if (action.targetIndex != null &&
        !_hasTargetIndex(state, action.targetIndex!)) {
      return 'targetIndex ${action.targetIndex} is not in the current UI elements.';
    }
    if ((action.x == null) != (action.y == null)) {
      return 'Both x and y coordinates are required together.';
    }
    if (action.x != null &&
        !_isCoordinateInScreen(action.x!, action.y!, state)) {
      return 'Coordinates (${action.x}, ${action.y}) are outside the visible screen.';
    }
    return null;
  }

  String? _validatePath(DesktopAction action, ScreenState state) {
    final path = action.path;
    if (path == null || path.length < 2) {
      return 'Drag path requires at least two points.';
    }
    for (final point in path) {
      final x = point['x'];
      final y = point['y'];
      if (x == null || y == null) {
        return 'Every drag path point requires x and y.';
      }
      if (!_isCoordinateInScreen(x, y, state)) {
        return 'Drag path point ($x, $y) is outside the visible screen.';
      }
    }
    return null;
  }

  String? _validateEndPoint(DesktopAction action, ScreenState state) {
    final hasEndElement =
        action.endTargetStableId != null || action.endTargetIndex != null;
    final hasEndCoords = action.endX != null || action.endY != null;
    if (!hasEndElement && !hasEndCoords) {
      return 'Drag requires endTargetStableId, endTargetIndex, or endX/endY coordinates.';
    }
    if (action.endTargetStableId != null &&
        !_hasStableId(state, action.endTargetStableId!)) {
      return 'endTargetStableId "${action.endTargetStableId}" is not in the current UI elements.';
    }
    if (action.endTargetIndex != null &&
        !_hasTargetIndex(state, action.endTargetIndex!)) {
      return 'endTargetIndex ${action.endTargetIndex} is not in the current UI elements.';
    }
    if ((action.endX == null) != (action.endY == null)) {
      return 'Both endX and endY coordinates are required together.';
    }
    if (action.endX != null &&
        !_isCoordinateInScreen(action.endX!, action.endY!, state)) {
      return 'Drag end coordinates (${action.endX}, ${action.endY}) are outside the visible screen.';
    }
    return null;
  }

  bool _hasAnyStartPoint(DesktopAction action) {
    return action.targetStableId != null ||
        action.targetIndex != null ||
        (action.x != null && action.y != null);
  }

  Map<String, dynamic> _actionForHistory(
    DesktopAction action,
    ScreenState state,
  ) {
    final map = action.toJson();
    _addTargetSnapshot(map, action, state, end: false);
    _addTargetSnapshot(map, action, state, end: true);
    return map;
  }

  void _addTargetSnapshot(
    Map<String, dynamic> map,
    DesktopAction action,
    ScreenState state, {
    required bool end,
  }) {
    final element = _findActionElement(action, state, end: end);
    if (element == null) return;

    final bbox = element.boundingBox;
    final left = _boxDouble(bbox, 'x');
    final top = _boxDouble(bbox, 'y');
    final width = _boxDouble(bbox, 'width');
    final height = _boxDouble(bbox, 'height');
    final centerX = left + width / 2;
    final centerY = top + height / 2;
    final prefix = end ? 'endTarget' : 'target';

    if (end) {
      map['endX'] ??= centerX;
      map['endY'] ??= centerY;
    } else {
      map['x'] ??= centerX;
      map['y'] ??= centerY;
    }

    map['${prefix}Name'] = element.name;
    map['${prefix}Role'] = element.role;
    map['${prefix}ControlType'] = element.type;
    map['${prefix}AutomationId'] = element.automationId;
    map['${prefix}ClassName'] = element.className;
    map['${prefix}HintX'] = centerX;
    map['${prefix}HintY'] = centerY;
    map['${prefix}HintWidth'] = width;
    map['${prefix}HintHeight'] = height;
    map['${prefix}HintValue'] = element.value;
  }

  UIElement? _findActionElement(
    DesktopAction action,
    ScreenState state, {
    required bool end,
  }) {
    final stableId = end ? action.endTargetStableId : action.targetStableId;
    if (stableId != null && stableId.isNotEmpty) {
      for (final element in state.elements) {
        if (element.stableId == stableId) return element;
      }
    }

    final targetIndex = end ? action.endTargetIndex : action.targetIndex;
    if (targetIndex != null) {
      final nodeId = 'node_$targetIndex';
      for (final element in state.elements) {
        if (element.id == nodeId) return element;
      }
    }

    final x = end ? action.endX : action.x;
    final y = end ? action.endY : action.y;
    if (x == null || y == null) return null;
    for (final element in state.elements) {
      if (_elementContainsPoint(element, x, y)) return element;
    }
    return null;
  }

  bool _elementContainsPoint(UIElement element, double x, double y) {
    final bbox = element.boundingBox;
    final left = _boxDouble(bbox, 'x');
    final top = _boxDouble(bbox, 'y');
    final width = _boxDouble(bbox, 'width');
    final height = _boxDouble(bbox, 'height');
    return x >= left && x <= left + width && y >= top && y <= top + height;
  }

  double _boxDouble(Map<String, dynamic> map, String key) {
    final value = map[key];
    if (value is num) return value.toDouble();
    return double.tryParse(value?.toString() ?? '') ?? 0;
  }

  bool _hasStableId(ScreenState state, String stableId) {
    return state.elements.any((e) => e.stableId == stableId);
  }

  bool _hasTargetIndex(ScreenState state, int index) {
    return state.elements.any((e) => e.id == 'node_$index');
  }

  bool _isCoordinateInScreen(double x, double y, ScreenState state) {
    final left = state.screenLeft.toDouble();
    final top = state.screenTop.toDouble();
    final right = left + state.screenWidth;
    final bottom = top + state.screenHeight;
    return x >= left && y >= top && x <= right && y <= bottom;
  }

  bool _needsVisualFeedback(String goal) {
    final normalized = goal.toLowerCase();
    const visualTerms = {
      'paint',
      'canvas',
      'draw',
      'sketch',
      'drag',
      'drop',
      'slider',
      'resize',
      'crop',
      'screenshot',
      'screen shot',
      'select area',
      'freehand',
    };
    return visualTerms.any(normalized.contains);
  }

  Future<bool> _tryRunDeterministicScreenshotCommand(
    String goal,
    void Function(String)? onProgress,
  ) async {
    // Only a complete full-screen capture has a deterministic result. Region,
    // clipboard, and snipping-overlay requests remain in the observed loop.
    if (!RegExp(
      r'^(?:(?:take|capture|snap|grab)\s+)?(?:a\s+|the\s+)?(?:full[- ]screen\s+)?(?:screenshot|screen shot)(?:\s+of\s+(?:the\s+)?(?:full\s+)?screen)?[.!]?$',
      caseSensitive: false,
    ).hasMatch(goal.trim())) {
      return false;
    }
    try {
      _run!.check();
      final result = await _run!.wait(
        _input.execute(const DesktopAction(type: 'take_screenshot')),
      );
      if (result['verified'] != true || result['filepath'] is! String) {
        throw StateError('The screenshot file could not be verified.');
      }
      _history.add({
        'step': _history.length + 1,
        'action': {'type': 'take_screenshot'},
        'result': result,
      });
      _status = AgentStatus.complete;
      onProgress?.call('Screenshot saved: ${result['filepath']}');
      return true;
    } on AgentCancelledException {
      _status = AgentStatus.idle;
      return true;
    } catch (e) {
      _status = AgentStatus.error;
      _lastError = _firstLine(e.toString());
      onProgress?.call('Screenshot failed: $_lastError');
      return true;
    }
  }

  /// Builds a compact fingerprint string for a [DesktopAction] to detect
  /// repeated identical actions in the stale-loop detector.
  String _actionFingerprint(DesktopAction action) {
    final parts = <String>[action.type];
    if (action.appName != null) parts.add('app=${action.appName}');
    if (action.keys != null) parts.add('keys=${action.keys!.join('+')}');
    if (action.targetStableId != null) {
      parts.add('sid=${action.targetStableId}');
    }
    if (action.targetIndex != null) parts.add('idx=${action.targetIndex}');
    if (action.x != null && action.y != null) {
      parts.add('xy=${action.x},${action.y}');
    }
    if (action.text != null) parts.add('text=${action.text}');
    if (action.direction != null) parts.add('dir=${action.direction}');
    return parts.join('|');
  }

  /// Returns the first line of a potentially multi-line string.
  String _firstLine(String s) {
    final idx = s.indexOf('\n');
    return idx >= 0 ? s.substring(0, idx) : s;
  }
}
