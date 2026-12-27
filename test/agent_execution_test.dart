import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:autonion_cross_device/core/services/logging_service.dart';
import 'package:autonion_cross_device/features/ai/models/ai_message.dart';
import 'package:autonion_cross_device/features/ai/models/ai_response.dart';
import 'package:autonion_cross_device/features/ai/providers/ai_provider_notifier.dart';
import 'package:autonion_cross_device/features/ai/services/ai_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/models/automation_tier.dart';
import 'package:autonion_cross_device/features/desktop_automation/models/desktop_action.dart';
import 'package:autonion_cross_device/features/desktop_automation/models/screen_state.dart';
import 'package:autonion_cross_device/features/desktop_automation/ml/desktop_prompt_formatter.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/task_intent.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/editor_command.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/calculator_command.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/task_decomposer_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/agent_run.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/desktop_agent_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/accessibility_tree_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/input_simulation_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/python_bridge_service.dart';
import 'package:autonion_cross_device/features/browser_automation/services/browser_step.dart';

class ScriptedAi extends AiService {
  final List<String> replies;
  int calls = 0;
  final requests = <List<AiMessage>>[];
  ScriptedAi(this.replies);
  @override
  String get providerName => 'test';
  @override
  Future<bool> isAvailable() async => true;
  @override
  Future<AiResponse> chat(
    List<AiMessage> messages, {
    Map<String, dynamic>? jsonSchema,
  }) async {
    requests.add(messages);
    return AiResponse.success(replies[calls++]);
  }
}

class TestAiProvider extends AiProviderNotifier {
  final AiService service;
  int starts = 0;
  TestAiProvider(this.service) : super(log: LoggingService());
  @override
  AiService get activeService => service;
  @override
  Future<bool> ensureOllamaRunning() async {
    starts++;
    return true;
  }
}

class TestInput extends InputSimulationService {
  @override
  bool get supportsNotepad => false;
  final List<String> opened = [];
  int dispatched = 0;
  bool failLaunch = false;
  bool verifiedScreenshot = false;
  TestInput(PythonBridgeService bridge)
    : super(log: LoggingService(), bridge: bridge);
  @override
  Future<Map<String, dynamic>> openApp(String name) async {
    opened.add(name);
    if (failLaunch) throw PythonBridgeException('Native app not found');
    return {
      'status': 'verified',
      'window': {'hwnd': 10},
      'identity': 'test',
    };
  }

  @override
  Future<Map<String, dynamic>> execute(DesktopAction action) async {
    dispatched++;
    if (action.type == 'take_screenshot' && verifiedScreenshot) {
      return {
        'status': 'executed',
        'verified': true,
        'filepath': 'test-screenshot.png',
      };
    }
    return {'status': 'executed'};
  }
}

class TestObservation extends AccessibilityTreeService {
  int observations = 0;
  TestObservation(PythonBridgeService bridge)
    : super(log: LoggingService(), bridge: bridge);
  @override
  Future<ScreenState> getScreenState(
    AutomationTier tier, {
    bool preferLastLaunchedApp = false,
    String? preferredAppName,
    String? preferredAppPath,
  }) async {
    observations++;
    return ScreenState.fromJson({
      'screenWidth': 1920,
      'screenHeight': 1080,
      'activeWindowTitle': 'Editor',
      'elementTreeHash': 'unchanged',
      'elements': [
        {
          'id': 'node_0',
          'name': 'Editor',
          'role': 'textbox',
          'type': 'edit',
          'boundingBox': <String, dynamic>{},
        },
      ],
    });
  }
}

/// Simulates an older worker returning pixels regardless of the request.
class ImageObservation extends TestObservation {
  ImageObservation(super.bridge, {this.imageOnly = false});
  final bool imageOnly;
  final tiers = <AutomationTier>[];

  @override
  Future<ScreenState> getScreenState(
    AutomationTier tier, {
    bool preferLastLaunchedApp = false,
    String? preferredAppName,
    String? preferredAppPath,
  }) async {
    tiers.add(tier);
    final state = await super.getScreenState(tier);
    return ScreenState(
      elements: imageOnly ? [] : state.elements,
      screenWidth: state.screenWidth,
      screenHeight: state.screenHeight,
      activeWindowTitle: 'Example canvas',
      screenshotBase64: 'pixel-payload',
      screenshotHash: 'pixel-hash',
      screenshotSource: 'pixel-source',
    );
  }
}

class RecordingDocument extends TestInput {
  RecordingDocument(super.bridge);
  @override
  bool get supportsNotepad => true;
  bool ignoreEdit = false;
  final insertions = <String>[];
  final state = <String, dynamic>{
    'window': 10,
    'editor': 20,
    'text': '',
    'start': 0,
    'end': 0,
  };
  @override
  Future<Map<String, dynamic>> notepadDocument([
    Map<String, dynamic>? edit,
  ]) async {
    if (edit != null) {
      final text = edit['insert'] as String;
      insertions.add(text);
      if (!ignoreEdit) {
        state.addAll({'text': text, 'start': text.length, 'end': text.length});
      }
    }
    return Map.of(state);
  }
}

class CalculatorObservation extends TestObservation {
  CalculatorObservation(super.bridge);
  @override
  Future<ScreenState> getScreenState(
    AutomationTier tier, {
    bool preferLastLaunchedApp = false,
    String? preferredAppName,
    String? preferredAppPath,
  }) async => ScreenState.fromJson({
    'activeWindowSource': 'foreground',
    'activeWindowHandle': 10,
    'elements': [
      {
        'id': 'result',
        'name': observations++ == 0 ? 'Display is 0' : 'Display is 28',
        'automationId': 'CalculatorResults',
        'type': 'text',
        'boundingBox': <String, dynamic>{},
      },
    ],
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'invalid model drafts are rejected before dispatch, including retries',
    () async {
      final bridge = PythonBridgeService(log: LoggingService());
      final input = RecordingDocument(bridge);
      final ai = ScriptedAi([
        '{"sentence":"Two words"}',
        '{"sentence":"One TWO three"}',
        '{"sentence":"one three four"}',
      ]);
      final agent = DesktopAgentService(
        log: LoggingService(),
        aiProvider: TestAiProvider(ai),
        a11y: TestObservation(bridge),
        input: input,
      );
      await agent.runTask(
        'in notepad write exactly three words but exclude the term two',
      );
      expect(agent.status, AgentStatus.complete, reason: agent.lastError);
      expect(ai.calls, 3);
      expect(input.insertions, ['one three four']);
    },
  );
  setUp(() => SharedPreferences.setMockInitialValues({}));
  for (final tier in AutomationTier.values) {
    test('visual planning and verification respect ${tier.name}', () async {
      final bridge = PythonBridgeService(log: LoggingService());
      final observation = ImageObservation(bridge);
      final ai = ScriptedAi([
        '{"action":{"type":"done"}}',
        '{"achieved":false,"evidence":"The canvas size is unknown"}',
      ]);
      final agent = DesktopAgentService(
        log: LoggingService(),
        aiProvider: TestAiProvider(ai),
        a11y: observation,
        input: TestInput(bridge),
      );
      await agent.runTask('open Paint then resize the canvas', tier: tier);
      expect(observation.tiers, [tier, tier]);
      expect(ai.requests, hasLength(2));
      for (final messages in ai.requests) {
        final prompt = messages.last;
        expect(prompt.content, contains('Example canvas'));
        if (tier == AutomationTier.accessibilityOnly) {
          for (final message in messages) {
            expect(message.base64Image, isNull);
            expect(message.toOpenAiJson()['content'], isA<String>());
            expect(message.toOllamaJson().containsKey('images'), isFalse);
            expect(message.content, isNot(contains('pixel-')));
          }
        } else {
          expect(prompt.base64Image, 'pixel-payload');
        }
      }
    });
  }
  test(
    'an unsolicited image cannot verify an empty text observation',
    () async {
      final bridge = PythonBridgeService(log: LoggingService());
      final ai = ScriptedAi(['{"action":{"type":"done"}}']);
      final agent = DesktopAgentService(
        log: LoggingService(),
        aiProvider: TestAiProvider(ai),
        a11y: ImageObservation(bridge, imageOnly: true),
        input: TestInput(bridge),
      );
      await agent.runTask('check the slider position');
      expect(agent.status, AgentStatus.error);
      expect(agent.lastError, contains('could not be verified'));
      expect(ai.calls, 1);
      expect(ai.requests.single.last.base64Image, isNull);
    },
  );
  test('only a verified value carries over, and only in its own task', () async {
    final bridge = PythonBridgeService(log: LoggingService());
    final input = RecordingDocument(bridge);
    final ai = ScriptedAi([
      '{"action":{"type":"done"}}',
      '{"achieved":false,"evidence":"no new calculation"}',
    ]);
    final agent = DesktopAgentService(
      log: LoggingService(),
      aiProvider: TestAiProvider(ai),
      a11y: CalculatorObservation(bridge),
      input: input,
    );
    await agent.runTask(
      'calculate 7 times 4 in calculator then switch to Notepad then write the result',
    );
    expect(agent.status, AgentStatus.complete, reason: agent.lastError);
    expect(input.insertions, ['28']);
    expect(ai.calls, 0);
    expect(
      DesktopPromptFormatter.recentActions(
        agent.actionHistory,
      ).any((e) => e['verifiedValue'] == '28'),
      isTrue,
    );
    await agent.runTask('write the result in Notepad');
    expect(input.insertions, ['28']);
    expect(agent.status, AgentStatus.error);
  });
  test('unobserved text cannot be marked done or typed again', () async {
    final bridge = PythonBridgeService(log: LoggingService());
    final input = RecordingDocument(bridge)..ignoreEdit = true;
    final agent = DesktopAgentService(
      log: LoggingService(),
      aiProvider: TestAiProvider(ScriptedAi([])),
      a11y: TestObservation(bridge),
      input: input,
    );
    await agent.runTask('type sapphire in notepad then select all');
    expect(agent.status, AgentStatus.error);
    expect(input.insertions, ['sapphire']);
    expect(agent.lastError, contains('verify the Notepad edit'));
  });
  test(
    'a model cannot inject actions through a calculator expression',
    () async {
      final bridge = PythonBridgeService(log: LoggingService());
      final input = TestInput(bridge);
      final agent = DesktopAgentService(
        log: LoggingService(),
        aiProvider: TestAiProvider(
          ScriptedAi(['{"expression":"2+3; press enter"}']),
        ),
        a11y: TestObservation(bridge),
        input: input,
      );
      await agent.runTask(
        'in calculator work out the cost of three boxes at two each',
      );
      expect(input.opened, isEmpty);
      expect(input.dispatched, 0);
      expect(agent.status, AgentStatus.error);
    },
  );
  test('calculator keys retain operand order and require display evidence', () {
    final product = CalculatorCommand.parse(
      'calculate 9 times 6 in calculator',
    )!;
    expect(product.keys, ['esc', '9', 'multiply', '6', 'enter']);
    expect(product.matchesDisplay('Display is 96'), isFalse);
    expect(product.matchesDisplay('Display is 54'), isTrue);
    expect(product.matchesDisplay('Display is 54,2'), isFalse);
    final sum = CalculatorCommand.parse('calculate 17 plus 25 in calculator')!;
    expect(sum.keys, ['esc', '1', '7', 'add', '2', '5', 'enter']);
    expect(sum.matchesDisplay('42'), isTrue);
    expect(
      CalculatorCommand.parse(
        'compute 5-20 with the calculator',
      )!.matchesDisplay('−15'),
      isTrue,
    );
    expect(
      CalculatorCommand.parse(
        'what is 3 / 2 in calculator?',
      )!.matchesDisplay('1.5'),
      isTrue,
    );
    expect(CalculatorCommand.parse('calculate 5/0 in calculator'), isNull);
    expect(
      CalculatorCommand.parse('calculate 2+2 and type it in Notepad'),
      isNull,
    );
    expect(CalculatorCommand.parse('calculate 1+2+3 in calculator'), isNull);
  });
  test(
    'literal edits verify one insertion, a real line break and selection',
    () {
      final append = EditorCommand.parse(
        'append the words silver moon on a new line in notepad',
      )!;
      expect(append.insertion('blue ocean'), '\r\nsilver moon');
      expect(append.insertion('blue ocean\n'), 'silver moon');
      expect(
        append.verified('blue ocean', 'blue ocean\nsilver moon', 'none'),
        isTrue,
      );
      expect(
        append.verified('blue ocean', 'blue oceansilver moon', 'none'),
        isFalse,
      );
      expect(
        append.verified(
          'blue ocean',
          'blue ocean\nsilver moonsilver moon',
          'none',
        ),
        isFalse,
      );
      final replace = EditorCommand.parse(
        'replace the selected text with blue ocean in Notepad',
      )!;
      expect(replace.verified('old text', 'blue ocean', 'all'), isTrue);
      expect(
        replace.verified('old text', 'old textblue ocean', 'all'),
        isFalse,
      );
      final select = EditorCommand.parse('select all text in Notepad')!;
      expect(select.verified('abc', 'abc', 'partial'), isFalse);
      expect(select.verified('abc', 'abc', 'all'), isTrue);
      expect(
        EditorCommand.parse('type a story about a moon in Notepad'),
        isNull,
      );
      expect(EditorCommand.parse('type hello in Word'), isNull);
      expect(
        EditorCommand.parse('type "A and B"', afterNotepadLaunch: true)!.text,
        'A and B',
      );
    },
  );
  test('polite launches, File Explorer and quoted text stay intact', () {
    final parser = TaskDecomposerService();
    for (final text in [
      'please open Google Chrome',
      'open Google Chrome please',
    ]) {
      expect(parser.decompose(text).single.description, text);
      expect(TaskIntent.launchAppName(text), 'Google Chrome');
    }
    expect(TaskIntent.launchAppName('open file explorer'), 'file explorer');
    expect(
      TaskIntent.launchAppName('open file explorer and find my file'),
      isNull,
    );
    expect(TaskIntent.launchAppName('open file report'), isNull);
    const text = 'open notepad and type "click then press enter"';
    expect(parser.decompose(text).map((s) => s.description), [
      'open notepad',
      'type "click then press enter"',
    ]);
    for (final goal in [
      text,
      'select all text in Notepad',
      'calculate 17 plus 25 in Calculator',
      'type blue ocean in notepad',
    ]) {
      expect(TaskIntent.resolve(goal).surface, TaskSurface.desktop);
    }
    expect(
      TaskIntent.resolve('open the website in my browser').surface,
      TaskSurface.browser,
    );
  });
  test('selection evidence reaches the model without a second text copy', () {
    final state = ScreenState.fromJson({
      'elements': [
        {'id': 'node_0', 'selection': 'all', 'isFocused': true},
      ],
    });
    expect(state.elements.single.toPromptJson()['selection'], 'all');
  });
  test(
    'a tab label cannot finish a typing step without entering text',
    () async {
      final bridge = PythonBridgeService(log: LoggingService());
      final ai = ScriptedAi([
        '{"action":{"type":"done"}}',
        '{"action":{"type":"type","text":"blue ocean"}}',
        '{"action":{"type":"done"}}',
        '{"achieved":true,"evidence":"Editor contains blue ocean"}',
      ]);
      final input = TestInput(bridge);
      final agent = DesktopAgentService(
        log: LoggingService(),
        aiProvider: TestAiProvider(ai),
        a11y: TestObservation(bridge),
        input: input,
      );
      await agent.runTask('type blue ocean in Notepad');
      expect(agent.status, AgentStatus.complete);
      expect(input.dispatched, 1);
      expect(ai.requests[1].last.content, contains('No text was typed'));
    },
  );
  test('large observations keep the goal, focused index and recent result', () {
    final state = ScreenState.fromJson({
      'elements': List.generate(
        350,
        (i) => {
          'id': 'node_$i',
          'name': 'Control $i',
          'isFocused': i == 349,
          'windowTitle': 'repeated window metadata' * 20,
          'hierarchyPath': '0/1/2/3/4/5/6/7/8',
        },
      ),
    });
    final history = List.generate(
      25,
      (i) => <String, dynamic>{
        'action': {
          'type': 'click',
          'targetIndex': i,
          'targetHintValue': 'X' * 500,
        },
        'result': {'status': 'executed', 'nextObservationSignature': 'H' * 500},
      },
    );
    const goal = 'calculate 17 plus 25 in calculator';
    final prompt = DesktopPromptFormatter.buildUserPrompt(goal, state, history);
    final body = jsonDecode(prompt);
    expect(body['goal'], goal);
    expect(body['omittedElements'], greaterThan(0));
    expect(body['ui_elements'].first['index'], 349);
    expect(body['history'].last['targetIndex'], 24);
    expect(prompt.length, lessThan(14000));
    expect(history.first['action']['targetHintValue'], isNotEmpty);
  });
  test(
    'launch followed by typing verifies each stage and respects launch failure',
    () async {
      final bridge = PythonBridgeService(log: LoggingService());
      final ai = ScriptedAi([
        '{"action":{"type":"type","text":"blue ocean"}}',
        '{"action":{"type":"done"}}',
        '{"achieved":true,"evidence":"The editor contains blue ocean"}',
      ]);
      final input = TestInput(bridge);
      final agent = DesktopAgentService(
        log: LoggingService(),
        aiProvider: TestAiProvider(ai),
        a11y: TestObservation(bridge),
        input: input,
      );
      await agent.runTask('open Notepad and type blue ocean');
      expect(agent.status, AgentStatus.complete);
      expect(input.opened, ['Notepad']);
      expect(input.dispatched, 1);
      expect(ai.requests.first.last.content, contains('type blue ocean'));
      input.failLaunch = true;
      await agent.runTask('open Notepad and type blue ocean');
      expect(agent.status, AgentStatus.error);
      expect(input.dispatched, 1);
      expect(ai.calls, 3);
    },
  );
  test(
    'native launch and negated website remain desktop through corrections',
    () {
      final first = TaskIntent.resolve('open chatgpt app');
      expect(first.appName, 'chatgpt');
      expect(first.allowsBrowser, isFalse);
      final correction = TaskIntent.resolve(
        'I asked to open the app not the website',
        previous: first,
      );
      expect(correction.goal, 'Open the installed chatgpt application.');
      expect(correction.allowsBrowser, isFalse);
      expect(
        TaskIntent.resolve('the chatgpt app', previous: correction).appName,
        'chatgpt',
      );
      expect(
        TaskIntent.resolve('open Spotify desktop app').surface,
        TaskSurface.desktop,
      );
      expect(
        TaskIntent.resolve('open Google Chrome').surface,
        TaskSurface.desktop,
      );
    },
  );
  test(
    'file, mixed, and explicit browser requests do not use native shortcut',
    () {
      for (final goal in [
        'open my document',
        'open C:\\work\\report.pdf',
        'open Paint and draw a line',
        'open https://chatgpt.com',
      ]) {
        expect(TaskIntent.launchAppName(goal), isNull, reason: goal);
      }
      expect(
        TaskIntent.resolve(
          'search for a local file',
          target: 'desktop',
        ).allowsBrowser,
        isFalse,
      );
      expect(
        TaskIntent.resolve('open the ChatGPT website').surface,
        TaskSurface.browser,
      );
      expect(
        TaskIntent.resolve('open chatgpt', target: 'browser').surface,
        TaskSurface.browser,
      );
    },
  );
  test('unrelated request does not inherit a previous native target', () {
    final first = TaskIntent.resolve('open ChatGPT app');
    expect(
      TaskIntent.resolve('take a screenshot', previous: first).appName,
      isNull,
    );
    final compound = 'actually open Paint and draw a line';
    expect(TaskIntent.resolve(compound, previous: first).goal, compound);
    final website = TaskIntent.resolve('open the ChatGPT website');
    expect(
      TaskIntent.resolve(
        'I asked to open the app not the website',
        previous: website,
      ).appName,
      'ChatGPT',
    );
  });
  test(
    'cancellation is permanent for the old run; late results are discarded',
    () async {
      final old = AgentRun('old', 'phone');
      final pending = Completer<int>();
      final outcome = expectLater(
        old.wait(pending.future),
        throwsA(isA<AgentCancelledException>()),
      );
      old.cancel();
      final next = AgentRun('next', 'phone');
      await outcome;
      pending.complete(1);
      expect(old.isCancelled, isTrue);
      expect(await next.wait(Future.value(2)), 2);
    },
  );
  test('native launch bypasses UI observation and the model', () async {
    final bridge = PythonBridgeService(log: LoggingService());
    final ai = TestAiProvider(ScriptedAi([]));
    final input = TestInput(bridge);
    final observation = TestObservation(bridge);
    final agent = DesktopAgentService(
      log: LoggingService(),
      aiProvider: ai,
      a11y: observation,
      input: input,
    );
    await agent.runTask('open ChatGPT app', allowBrowser: false);
    expect(input.opened, ['ChatGPT']);
    expect(ai.starts, 0);
    expect(observation.observations, 0);
    expect(agent.status, AgentStatus.complete);
    input.failLaunch = true;
    await agent.runTask('open Missing app');
    expect(agent.status, AgentStatus.error);
    expect(input.dispatched, 0);
  });
  test('a screenshot is complete only when its file was verified', () async {
    final bridge = PythonBridgeService(log: LoggingService());
    final ai = TestAiProvider(ScriptedAi([]));
    final input = TestInput(bridge);
    final agent = DesktopAgentService(
      log: LoggingService(),
      aiProvider: ai,
      a11y: TestObservation(bridge),
      input: input,
    );
    await agent.runTask('take a screenshot');
    expect(agent.status, AgentStatus.error);
    input.verifiedScreenshot = true;
    await agent.runTask('take a screenshot');
    expect(agent.status, AgentStatus.complete);
    expect(
      agent.actionHistory.single['result']['filepath'],
      'test-screenshot.png',
    );
    expect(ai.starts, 0);
  });
  test(
    'a done proposal is rejected when independent observation verification fails',
    () async {
      final bridge = PythonBridgeService(log: LoggingService());
      final ai = ScriptedAi([
        '{"action":{"type":"done"}}',
        '{"achieved":false,"evidence":"Document is unsaved"}',
      ]);
      final agent = DesktopAgentService(
        log: LoggingService(),
        aiProvider: TestAiProvider(ai),
        a11y: TestObservation(bridge),
        input: TestInput(bridge),
      );
      await agent.runTask('save this document');
      expect(agent.status, AgentStatus.error);
      expect(ai.calls, 2);
    },
  );
  test('an unrequested second Enter is stopped before dispatch', () async {
    final bridge = PythonBridgeService(log: LoggingService());
    final action = jsonEncode({
      'action': {
        'type': 'hotkey',
        'keys': ['enter'],
      },
    });
    final ai = ScriptedAi([action, action, action]);
    final input = TestInput(bridge);
    final agent = DesktopAgentService(
      log: LoggingService(),
      aiProvider: TestAiProvider(ai),
      a11y: TestObservation(bridge),
      input: input,
    );
    await agent.runTask('confirm this dialog');
    expect(agent.status, AgentStatus.error);
    expect(input.dispatched, 1);
    expect(agent.lastError, contains('Repeated keyboard input'));
  });
  test(
    'browser actions are validated and only ineffective repetition is stopped',
    () {
      expect(
        validateBrowserAction({'action': 'invented', 'params': {}}),
        isNotNull,
      );
      expect(
        validateBrowserAction({
          'action': 'open_url',
          'params': {'url': 'javascript:alert(1)'},
        }),
        isNotNull,
      );
      final click = {
        'action': 'click_element',
        'params': {'target_id': 'el_1'},
      };
      expect(validateBrowserAction(click), isNull);
      final guard = BrowserProgressGuard();
      expect(guard.stalled(click, 'before', 'after'), isFalse);
      expect(guard.stalled(click, 'after', 'after'), isFalse);
      expect(guard.stalled(click, 'after', 'after'), isTrue);
    },
  );
  test(
    'desktop uses its run-specific model and keeps device context separate',
    () async {
      final bridge = PythonBridgeService(log: LoggingService());
      final configured = ScriptedAi([]);
      final reasoning = ScriptedAi([
        '{"action":{"type":"done"}}',
        '{"achieved":true,"evidence":"The document title has no unsaved marker"}',
        '{"action":{"type":"done"}}',
        '{"achieved":true,"evidence":"The document title has no unsaved marker"}',
      ]);
      final observations = TestObservation(bridge);
      final agent = DesktopAgentService(
        log: LoggingService(),
        aiProvider: TestAiProvider(configured),
        a11y: observations,
        input: TestInput(bridge),
      );
      await agent.runTask(
        'save this document',
        run: AgentRun('a', 'phone-a'),
        conversationContext: 'Private conversation for phone A',
        resolveAi: () async => reasoning,
      );
      await agent.runTask(
        'save this document',
        run: AgentRun('b', 'phone-b'),
        resolveAi: () async => reasoning,
      );
      expect(agent.status, AgentStatus.complete);
      expect(configured.calls, 0);
      expect(
        observations.observations,
        4,
      ); // New observation after each done proposal.
      expect(
        reasoning.requests[0].last.content,
        contains('Private conversation'),
      );
      expect(
        reasoning.requests[2].last.content,
        isNot(contains('Private conversation')),
      );
    },
  );
}
