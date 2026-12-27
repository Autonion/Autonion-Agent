import 'dart:io';
import 'package:autonion_cross_device/features/desktop_automation/services/flow_trigger_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:autonion_cross_device/core/services/logging_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/models/desktop_flow_models.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/accessibility_tree_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/flow_execution_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/secure_credential_service.dart';
import 'flow_builder_execution_test.dart' show RecordingInput, node, edge;

import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'package:autonion_cross_device/features/desktop_automation/services/flow_storage_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/unlock_admin_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/unlock_service_pipe.dart';
import 'package:autonion_cross_device/features/desktop_automation/providers/flow_builder_provider.dart';

import 'flow_regression_test.dart' show graph, condition, EmptyScreen, keyNode;
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:autonion_cross_device/ui/screens/flow_list_panel.dart';

import 'package:autonion_cross_device/ui/screens/flow_builder_screen.dart';

class FixtureScreen extends EmptyScreen {
  FixtureScreen(super.log);
  bool enabled = true;
  bool empty = false;
  int observations = 0;
  @override
  Future<dynamic> sendCommand(
    String action, [
    Map<String, dynamic>? payload,
  ]) async {
    if (action != 'get_screen_state' && action != 'observe_flow_target') {
      throw StateError(action);
    }
    observations++;
    return <String, dynamic>{
      'activeWindowSource': 'foreground',
      'elements': [
        if (!empty)
          for (var i = 1; i <= 2; i++)
            <String, dynamic>{
              'id': 'node_$i',
              'stableId': 'id$i',
              'name': 'Item$i',
              'type': 'ButtonControl',
              'role': 'button',
              'isFocused': i == 1,
              'isEnabled': enabled,
              'isKeyboardFocusable': true,
              'isOffscreen': false,
              'boundingBox': <String, dynamic>{
                'x': i * 10,
                'y': 10,
                'width': 10,
                'height': 10,
              },
            },
      ],
    };
  }
}

class FakePipe implements UnlockServicePipe {
  int deleted = 0;
  int provisioned = 0;
  @override
  Future<bool> provisionUnlockCredential({
    required String flowId,
    required String flowName,
    required String nodeId,
    required String password,
  }) async {
    provisioned++;
    return true;
  }

  @override
  Future<bool> deleteUnlockCredential({required String flowId}) async {
    deleted++;
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected pipe');
}

class AuditStorage extends FlowStorageService {
  AuditStorage({required super.root, required super.log});
  DesktopFlow? slow;
  @override
  Future<DesktopFlow?> loadFlow(String id) async {
    if (slow != null) {
      return Future.delayed(const Duration(milliseconds: 250), () => slow);
    }
    return super.loadFlow(id);
  }

  @override
  Future<List<DesktopFlow>> listFlows() async =>
      slow == null ? super.listFlows() : [slow!];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final log = LoggingService();
  late FlowExecutionService engine;
  late RecordingInput input;
  late FlowBuilderProvider provider;
  late Directory temp;
  late SecureCredentialService vault;
  late AuditStorage storage;
  late FakePipe pipe;
  late FixtureScreen screen;
  List<String> keys() => input.actions.map((a) => a.keys!.single).toList();
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('flow_regression_');
    storage = AuditStorage(root: temp, log: log);
    FlutterSecureStorage.setMockInitialValues({});
    vault = SecureCredentialService(log: log, flows: storage);
    final bridge = screen = FixtureScreen(log);
    final a11y = AccessibilityTreeService(log: log, bridge: bridge);
    pipe = FakePipe();
    input = RecordingInput(bridge);
    engine = FlowExecutionService(
      input: input,
      bridge: bridge,
      log: log,
      a11y: a11y,
      credentials: vault,
    );
    provider = FlowBuilderProvider(
      storage: storage,
      execution: engine,
      a11y: a11y,
      bridge: bridge,
      log: log,
      credentials: vault,
      pipe: pipe,
      adminService: UnlockAdminService(pipe: pipe, log: log),
    );
  });
  tearDown(() async {
    provider.dispose();
    engine.dispose();
    await temp.delete(recursive: true);
  });
  DesktopFlowNode repeat(String id, int n) =>
      node(DesktopFlowNodeType.repeat, id)..repeatCount = n;
  FlowTriggerService service() => FlowTriggerService(
    storage: storage,
    execution: engine,
    bridge: screen,
    log: log,
  );
  test(
    'Only local opt-in arms automatic execution, including after import or duplicate',
    () async {
      final original = graph([keyNode('v')], [])
        ..trigger = FlowTrigger.fromJson({
          'enabled': true,
          'type': 'scheduled',
          'scheduleIntervalMs': 1000,
        });
      expect(original.trigger.automatic, false);
      original.trigger = original.trigger.copyWith(armed: true);
      await storage.saveFlow(original);
      expect((await storage.loadFlow(original.id))!.trigger.automatic, true);
      expect(
        (await storage.duplicateFlow(original.id))!.trigger.automatic,
        false,
      );
      final file = File('${temp.path}/foreign.json');
      await file.writeAsString(jsonEncode(original.toJson()));
      expect(
        (await storage.importFlowFromFile(file.path))!.trigger.automatic,
        false,
      );
      await storage.exportFlowToFile(original.id, file.path);
      expect(jsonDecode(await file.readAsString())['trigger']['armed'], isNull);
    },
  );
  test(
    'Stopping a scheduled flow pauses the timer, with no automatic restart',
    () async {
      final f = graph([keyNode('y')], [])
        ..trigger = const FlowTrigger(
          type: FlowTriggerType.scheduled,
          scheduleIntervalMs: 1000,
          armed: true,
        );
      await storage.saveFlow(f);
      input.onExecute = () async {
        engine.stopFlow();
      };
      final triggers = service();
      addTearDown(triggers.dispose);
      await triggers.start();
      await triggers.start();
      await Future<void>.delayed(const Duration(milliseconds: 2200));
      expect(keys(), ['y']);
      expect(triggers.issue(f.id), contains('Paused'));
    },
  );
  test(
    'Visible trigger is latched across unrelated saves and removed on delete',
    () async {
      final f = graph([keyNode('e')], [])
        ..trigger = FlowTrigger(
          type: FlowTriggerType.elementAppear,
          elementMatch: UITargetSelector.fromStableId('id1'),
          armed: true,
        );
      await storage.saveFlow(f);
      final triggers = service();
      addTearDown(triggers.dispose);
      await triggers.start();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(keys(), ['e']);
      await storage.saveFlow(graph([keyNode('f')], []));
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(keys(), ['e']);
      await storage.deleteFlow(f.id);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(keys(), ['e']);
    },
  );
  test(
    'Only registered shortcuts, valid selectors, and positive intervals can be armed',
    () {
      for (final key in [
        'a',
        'ctrl+ctrl+a',
        'ctrl+',
        'shift+alt',
        'ctrl+f12',
        'alt+f2+a',
      ]) {
        expect(FlowTriggerService.shortcut(key), isNull);
      }
      expect(FlowTriggerService.shortcut('Ctrl + Shift + F8'), (
        modifiers: 6,
        vk: 119,
      ));
      expect(
        FlowTriggerService.validate(
          const FlowTrigger(type: FlowTriggerType.elementAppear, armed: true),
        ),
        isNotNull,
      );
      expect(
        FlowTriggerService.validate(
          const FlowTrigger(
            type: FlowTriggerType.scheduled,
            scheduleIntervalMs: 0,
            armed: true,
          ),
        ),
        isNotNull,
      );
    },
  );
  Future<DesktopFlow?> importFixture(
    Map<String, dynamic> json, {
    void Function(String)? onError,
  }) async {
    final file = File('${temp.path}/fixture.json');
    await file.writeAsString(jsonEncode(json));
    return storage.importFlowFromFile(file.path, onError: onError);
  }

  test(
    'Rapid saves and deletes remain valid while trigger refreshes read files',
    () async {
      final triggerService = service();
      addTearDown(triggerService.dispose);
      await triggerService.start();
      final flows = List.generate(8, (_) => graph([keyNode('a')], []));
      for (final f in flows) {
        await storage.saveFlow(f);
      }
      for (final f in flows) {
        await Future.wait([storage.listFlows(), storage.saveFlow(f)]);
        expect(await storage.deleteFlow(f.id), true);
      }
      expect(await storage.listFlows(), isEmpty);
      expect(input.actions, isEmpty);
    },
  );

  test(
    'History replays the original mouse button after export and import',
    () async {
      for (final button in ['left', 'right', 'middle']) {
        for (final type in ['click', 'double_click']) {
          final f = await storage.createFlowFromActionHistory('Button', [
            {
              'action': {'type': type, 'button': button, 'x': 20, 'y': 30},
            },
          ]);
          final restored = (await importFixture(f!.toJson()))!;
          for (final n in restored.nodes) {
            n.settleDelayMs = 0;
          }
          final r = await engine.executeFlow(restored);
          expect(r.success, true, reason: r.errorMessage);
          expect(input.actions.length, type == 'double_click' ? 2 : 1);
          expect(input.actions.map((a) => a.button), everyElement(button));
          expect(input.actions.map((a) => a.x), everyElement(20));
          input.actions.clear();
        }
      }
      expect(
        await storage.createFlowFromActionHistory('unknown', [
          {
            'action': {'type': 'click', 'button': 'unknown', 'x': 1, 'y': 2},
          },
        ]),
        isNull,
      );
    },
  );

  test(
    'Wait history matches the driver and never adds settling time',
    () async {
      for (final entry in <int?, int>{
        null: 1000,
        0: 0,
        100: 100,
        250: 250,
        500: 500,
        25000: 10000,
      }.entries) {
        final f = await storage.createFlowFromActionHistory('Delay', [
          {
            'action': {
              'type': 'wait',
              if (entry.key != null) 'durationMs': entry.key,
            },
          },
        ]);
        final read = await storage.loadFlow(f!.id);
        expect(read!.nodes[1].delayMs, entry.value);
        expect(read.nodes[1].settleDelayMs, 0);
      }
    },
  );

  test('Visual thresholds and incomplete regions fail before input', () async {
    final n = node(DesktopFlowNodeType.visualTrigger, 'image');
    final f = graph([keyNode('a'), n], [edge('a', 'image')]);
    for (final threshold in [-1.0, 0.49, 1.01]) {
      n.matchThreshold = threshold;
      expect(await importFixture(f.toJson()), isNull);
      expect((await engine.executeFlow(f)).errorMessage, contains('threshold'));
    }
    for (final threshold in [0.5, 0.8, 1.0]) {
      n.matchThreshold = threshold;
      expect(await importFixture(f.toJson()), isNotNull);
    }
    n.searchRegionWidth = 10;
    expect(
      (await engine.executeFlow(f)).errorMessage,
      contains('search region'),
    );
    expect(input.actions, isEmpty);
  });

  test(
    'A missing branch fails even when the other output would be taken',
    () async {
      for (final result in [true, false]) {
        for (final label in ['true', 'false']) {
          final f = graph(
            [keyNode('a'), condition(result), keyNode('b')],
            [edge('a', 'if'), edge('if', 'b', label)],
          );
          expect(
            (await engine.executeFlow(f)).errorMessage,
            contains('branch'),
          );
        }
      }
      expect(input.actions, isEmpty);
      expect(screen.observations, 0);
    },
  );

  test(
    'Empty Type Text never focuses, selects, presses Enter or sends earlier keys',
    () async {
      for (final text in [null, '']) {
        final t = node(DesktopFlowNodeType.typeText, 'write')
          ..text = text
          ..postAction = 'enter'
          ..autoDetectInput = false;
        final f = graph([keyNode('a'), t], [edge('a', 'write')]);
        expect(await importFixture(f.toJson()), isNull);
        expect((await engine.executeFlow(f)).success, false);
      }
      expect(input.actions, isEmpty);
      expect(screen.observations, 0);
    },
  );

  test('Invalid regions cannot shift a point or send earlier input', () async {
    for (final size in [(100.0, 0.0), (0.0, 20.0), (-40.0, 20.0)]) {
      final target = UITargetSelector.region(100, 200, size.$1, size.$2);
      final flow = graph(
        [keyNode('a'), node(DesktopFlowNodeType.click, 'b')..target = target],
        [edge('a', 'b')],
      );
      expect(target.isDesktopSelector, false);
      expect(target.summary, contains('Invalid'));
      expect((await engine.executeFlow(flow)).errorMessage, contains('width'));
      expect(await importFixture(flow.toJson()), isNull);
    }
    expect(input.actions, isEmpty);
    for (final width in [0.0, 100.0]) {
      final target = UITargetSelector.region(-100, 200, width, width);
      final flow = graph([
        node(DesktopFlowNodeType.click, 'b')..target = target,
      ], []);
      expect((await engine.executeFlow(flow)).success, true);
      expect(input.actions.last.x, -100 + width / 2);
      expect(input.actions.last.y, 200 + width / 2);
    }
  });

  test('Explicit invalid modes are not legacy defaults', () async {
    final data = graph([node(DesktopFlowNodeType.click, 'b')], []).toJson();
    final select = <String, dynamic>{'x': 12, 'y': 14};
    data['nodes'][1]['target'] = select;
    for (final invalid in ['unknown', null, '', false]) {
      select['mode'] = invalid;
      expect(await importFixture(data), isNull);
      for (final field in ['direction', 'itemMode']) {
        expect(
          () => DataIteratorConfig.fromJson({field: invalid}),
          throwsFormatException,
        );
      }
    }
    select.remove('mode');
    expect(
      (await importFixture(data))!.nodes.last.target!.mode,
      UITargetMode.coordinate,
    );
    select['stableId'] = 'x';
    expect(await importFixture(data), isNull);
    final defaults = DataIteratorConfig.fromJson({});
    expect(defaults.direction, IterationDirection.vertical);
    expect(defaults.itemMode, DataIteratorItemMode.auto);
    for (final mode in DataIteratorItemMode.values) {
      expect(
        DataIteratorConfig.fromJson({'itemMode': mode.name}).itemMode,
        mode,
      );
    }
  });

  test(
    'Post action rejects unsupported keys and normalizes blanks on import',
    () async {
      final t = node(DesktopFlowNodeType.typeText, 't', text: 'hello')
        ..autoDetectInput = false
        ..postAction = 'delete';
      final f = graph([t], []);
      expect(await importFixture(f.toJson()), isNull);
      expect(
        (await engine.executeFlow(f)).errorMessage,
        contains('post action'),
      );
      expect(input.actions, isEmpty);
      for (final action in ['', '  ', 'none', 'enter', 'tab', 'escape']) {
        final data = f.toJson();
        data['nodes'][1]['postAction'] = action;
        final imported = (await importFixture(data))!;
        expect(imported.nodes.last.configSummary, contains('hello'));
        expect((await engine.executeFlow(imported)).success, true);
        if (action.trim().isEmpty || action == 'none') {
          expect(input.actions.single.type, 'type');
        } else {
          expect(input.actions.last.keys, [action]);
        }
        input.actions.clear();
      }
    },
  );

  test(
    'Ambiguous or unknown wires fail even with shared destinations',
    () async {
      for (final label in ['true', 'success', 'typo', 'false']) {
        final f = graph(
          [condition(true), keyNode('a'), keyNode('b')],
          [
            edge('if', 'a', 'true'),
            edge('if', 'b', 'false'),
            edge('if', 'b', label),
          ],
        );
        expect((await engine.executeFlow(f)).success, false);
        await storage.saveFlow(f);
        await provider.openFlow(f.id);
        await provider.runFlow();
        expect(provider.lastResult!.success, false);
      }
      final shared = graph(
        [keyNode('a'), keyNode('b'), keyNode('c')],
        [
          edge('a', 'c', 'success'),
          edge('a', 'b', 'true'),
          edge('a', 'b', 'failure'),
        ],
      );
      expect((await engine.executeFlow(shared)).success, false);
      expect(input.actions, isEmpty);
      final legacy = graph(
        [repeat('r', 2), keyNode('a'), keyNode('b')],
        [edge('r', 'a'), edge('r', 'b')],
      );
      expect((await engine.executeFlow(legacy)).success, true);
      expect(keys(), ['a', 'a', 'b']);
    },
  );

  test('Nested loop recursion is rejected before input', () async {
    for (final inner in [
      repeat('inner', 1),
      node(DesktopFlowNodeType.dataIterator, 'inner'),
    ]) {
      final f = graph(
        [keyNode('a'), repeat('outer', 2), inner, keyNode('b')],
        [
          edge('a', 'outer'),
          edge('outer', 'inner', 'body'),
          edge('inner', 'b', 'body'),
          edge('b', 'outer'),
        ],
      );
      expect((await engine.executeFlow(f)).errorMessage, contains('Recursive'));
    }
    expect(input.actions, isEmpty);
  });

  test(
    'Targeted search history preserves the field, bare search still launches',
    () async {
      for (final targeted in [true, false]) {
        final f = (await storage.createFlowFromActionHistory('Search', [
          {
            'action': {
              'type': 'hotkey',
              'keys': ['win'],
            },
          },
          {
            'action': {
              'type': 'type',
              'text': 'Example',
              if (targeted) 'targetName': 'Search messages',
            },
          },
          {
            'action': {
              'type': 'hotkey',
              'keys': ['enter'],
            },
          },
        ]))!;
        if (targeted) {
          expect(f.nodes[1].keyboardConfig!.keys, ['win']);
          expect(f.nodes[2].target!.name, 'Search messages');
          expect(f.nodes[2].postAction, 'enter');
        } else {
          expect(f.nodes[1].appName, 'Example');
        }
      }
    },
  );

  test(
    'UI Detect only accepts complete desktop selectors before any input',
    () async {
      for (final target in [
        const UITargetSelector(
          mode: UITargetMode.browserDom,
          browser: {'selector': '#name'},
        ),
        const UITargetSelector(mode: UITargetMode.coordinate, x: 10),
        UITargetSelector.fromStableId(' '),
        UITargetSelector.fromAttributes(name: ' '),
      ]) {
        final d = node(DesktopFlowNodeType.uiDetect, 'd')
          ..target = target
          ..detectAction = 'count';
        final f = graph([keyNode('a'), d], [edge('a', 'd')]);
        expect(
          (await engine.executeFlow(f)).errorMessage,
          contains('desktop target'),
        );
        expect(await importFixture(f.toJson()), isNull);
      }
      expect(input.actions, isEmpty);
    },
  );

  test('Disabled visible controls can be counted, read and awaited', () async {
    screen.enabled = false;
    for (final action in ['count', 'extract_text', 'wait_until_visible']) {
      final d = node(DesktopFlowNodeType.uiDetect, 'd')
        ..target = UITargetSelector.fromAttributes(role: 'button')
        ..detectAction = action
        ..detectOutputKey = 'hit';
      final t = node(
        DesktopFlowNodeType.typeText,
        't',
        text: action == 'wait_until_visible' ? 'visible' : '{{hit}}',
      )..autoDetectInput = false;
      final r = await engine.executeFlow(graph([d, t], [edge('d', 't')]));
      expect(r.success, true, reason: r.errorMessage);
      expect(
        input.actions.last.text,
        action == 'count'
            ? '2'
            : action == 'extract_text'
            ? 'Item1'
            : 'visible',
      );
    }
  });

  test(
    'Two visible targets each trigger once on separate idle observations',
    () async {
      for (final i in [1, 2]) {
        await storage.saveFlow(
          graph([keyNode(i == 1 ? 'a' : 'b')], [])
            ..trigger = FlowTrigger(
              type: FlowTriggerType.elementAppear,
              armed: true,
              elementMatch: UITargetSelector.fromStableId('id$i'),
            ),
        );
      }
      final triggers = service();
      addTearDown(triggers.dispose);
      await triggers.start();
      await Future<void>.delayed(const Duration(milliseconds: 3200));
      expect(keys(), unorderedEquals(['a', 'b']));
      expect(screen.observations, greaterThan(1));
    },
  );

  test(
    'Unsupported keyboard actions are rejected, missing legacy actions still press',
    () async {
      final json = graph([keyNode('a')], []).toJson();
      final config = json['nodes'][1]['keyboardConfig'] as Map;
      for (final action in ['unknown', '', null, 0, 'Press']) {
        config['action'] = action;
        String? message;
        expect(await importFixture(json, onError: (s) => message = s), isNull);
        expect(message, contains('Unsupported keyboard action'));
      }
      expect(await storage.listFlows(), isEmpty);
      config.remove('action');
      final legacy = await importFixture(json);
      expect((await engine.executeFlow(legacy!)).success, true);
      expect(input.actions.single.type, 'hotkey');
      expect(keys(), ['a']);
      for (final action in KeyboardActionType.values) {
        config['action'] = action.name;
        expect(
          (await importFixture(json))!.nodes.last.keyboardConfig!.action,
          action,
        );
      }
    },
  );

  test(
    'Unsupported rules and invalid delays fail before earlier input and do not save or import',
    () async {
      final target = UITargetSelector.fromStableId('id1');
      final cases = <DesktopFlowNode, String>{
        node(DesktopFlowNodeType.conditional, 'bad')
              ..target = target
              ..conditionOperator = 'new_operator':
            'Unsupported condition operator',
        node(DesktopFlowNodeType.conditional, 'bad')
              ..target = target
              ..conditionAttribute = 'future_rule':
            'Unsupported condition operator',
        node(DesktopFlowNodeType.uiDetect, 'bad')
              ..target = target
              ..detectAction = 'future_detect':
            'Unsupported UI Detect action',
        node(DesktopFlowNodeType.delay, 'bad')..delayMs = -5: 'Delay must',
      };
      for (final entry in cases.entries) {
        final flow = graph(
          [keyNode('a'), entry.key, keyNode('b'), keyNode('c')],
          [
            edge('a', 'bad'),
            edge('bad', 'b', 'success'),
            edge('bad', 'c', 'failure'),
          ],
        );
        final r = await engine.executeFlow(flow);
        expect(r.success, false);
        expect(r.errorMessage, contains(entry.value));
        expect(r.stepsExecuted, 0);
        expect(engine.isRunning, false);
        await expectLater(storage.saveFlow(flow), throwsFormatException);
        String? message;
        expect(
          await importFixture(flow.toJson(), onError: (e) => message = e),
          isNull,
        );
        expect(message, contains(entry.value));
      }
      expect(input.actions, isEmpty);
      expect(screen.observations, 0);
      expect(await storage.listFlows(), isEmpty);
    },
  );

  for (final op in ['name_contains', 'value_contains', 'class_contains']) {
    test(
      '$op rejects missing and whitespace-only operands on either branch',
      () async {
        final n = condition(true)
          ..conditionOperator = op
          ..target = UITargetSelector.fromStableId('id1');
        final flow = graph(
          [n, keyNode('a'), keyNode('b')],
          [edge('if', 'a', 'true'), edge('if', 'b', 'false')],
        );
        for (final value in [null, '', '  ', '\t\n', '\u00a0']) {
          n.conditionValue = value;
          final r = await engine.executeFlow(flow);
          expect(r.errorMessage, contains('nonempty comparison'));
          expect(await importFixture(flow.toJson()), isNull);
        }
        expect(screen.observations, 0);
        expect(input.actions, isEmpty);
        n.conditionValue = ' ItEM ';
        expect((await engine.executeFlow(flow)).success, true);
        expect(keys(), [op == 'name_contains' ? 'a' : 'b']);
      },
    );
  }

  test(
    'Legacy conditions, zero delays, and empty equality operands are valid',
    () async {
      final condition = node(DesktopFlowNodeType.conditional, 'rule')
        ..target = UITargetSelector.fromStableId('id1')
        ..conditionAttribute = 'value_equals'
        ..conditionValue = '';
      final f = graph(
        [
          node(DesktopFlowNodeType.delay, 'delay')..delayMs = 0,
          condition,
          keyNode('a'),
          keyNode('b'),
        ],
        [
          edge('delay', 'rule'),
          edge('rule', 'a', 'true'),
          edge('rule', 'b', 'false'),
        ],
      );
      final imported = await importFixture(f.toJson());
      expect((await engine.executeFlow(imported!)).success, true);
      expect(keys(), ['a']);
      String? warning;
      expect(
        await storage.createFlowFromActionHistory('bad wait', [
          {
            'action': {'type': 'wait', 'durationMs': -2},
          },
        ], onWarning: (m) => warning = m),
        isNull,
      );
      expect(warning, contains('delay'));
    },
  );

  testWidgets(
    'Draft validation displays current errors and clears them after correction',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1440, 1100));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      provider.newFlow('Draft errors');
      provider.addNode(DesktopFlowNodeType.delay, 10150, 10000);
      final delay = provider.currentFlow!.nodes.last;
      provider.selectNode(delay.id);
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: provider,
          child: const MaterialApp(home: Scaffold(body: FlowBuilderScreen())),
        ),
      );
      await tester.pumpAndSettle();
      Finder field(String label) => find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.labelText == label,
      );
      for (final text in ['-1', 'invalid', '']) {
        await tester.enterText(field('Delay (milliseconds)'), text);
        await tester.pump();
        expect(find.textContaining('Delay must'), findsOneWidget);
      }
      await tester.enterText(field('Delay (milliseconds)'), '0');
      await tester.pumpAndSettle();
      expect(find.textContaining('Delay must'), findsNothing);
      expect(delay.delayMs, 0);
      provider.addNode(DesktopFlowNodeType.conditional, 10150, 10200);
      final rule = provider.currentFlow!.nodes.last
        ..conditionOperator = 'name_contains';
      provider.selectNode(rule.id);
      await tester.pumpAndSettle();
      await tester.enterText(field('Compare value'), '   ');
      await tester.pumpAndSettle();
      expect(find.textContaining('nonempty comparison'), findsOneWidget);
      await tester.enterText(field('Compare value'), 'Name');
      await tester.pumpAndSettle();
      expect(find.textContaining('nonempty comparison'), findsNothing);
      rule.conditionOperator = 'invalid';
      provider.updateNode(rule);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Unsupported condition operator'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );
  test('Disabled target is present but not enabled', () async {
    screen.enabled = false;
    final n = condition(true)..target = UITargetSelector.fromStableId('id1');
    final f = graph(
      [n, keyNode('a'), keyNode('b')],
      [edge('if', 'a', 'true'), edge('if', 'b', 'false')],
    );
    final r = await engine.executeFlow(f);
    expect(r.success, true);
    expect(keys(), ['b']);
    n.conditionOperator = 'enabled';
    await engine.executeFlow(f);
    expect(keys(), ['b', 'b']);
    screen.enabled = true;
    await engine.executeFlow(f);
    expect(keys(), ['b', 'b', 'a']);
  });
  for (final action in ['count', 'extract_text']) {
    test('Detect supplies a run-local output for $action', () async {
      final n = node(DesktopFlowNodeType.uiDetect, 'd')
        ..target = UITargetSelector.fromStableId('id1')
        ..detectAction = action
        ..detectOutputKey = 'hits';
      final t = node(DesktopFlowNodeType.typeText, 't', text: '{{hits}}')
        ..autoDetectInput = false;
      final r = await engine.executeFlow(graph([n, t], [edge('d', 't')]));
      expect(r.success, true, reason: r.errorMessage);
      expect(input.actions.last.text, action == 'count' ? '1' : 'Item1');
      final next = await engine.executeFlow(graph([t], []));
      expect(next.errorMessage, contains('hits'));
    });
  }
  test('Loop action count equals actual executions', () async {
    final r = await engine.executeFlow(
      graph(
        [repeat('outer', 3), keyNode('a'), keyNode('b')],
        [edge('outer', 'a', 'body'), edge('a', 'b')],
      ),
    );
    expect(r.success, true);
    expect(keys().length, 6);
    expect(r.stepsExecuted, 6);
  });
  test('Start Failure alone is rejected', () async {
    final f = graph([keyNode('a')], [])
      ..edges.clear()
      ..edges.add(edge('s', 'a', 'failure'));
    final r = await engine.executeFlow(f);
    expect(r.success, false);
    expect(r.stepsExecuted, 0);
  });
  test(
    'Path-only legacy visual import requires an explicit replacement',
    () async {
      final image = File('${temp.path}/sample.png');
      await image.writeAsBytes(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAMAAAADCAIAAADZSiLoAAAAG0lEQVQIHWNkYmRgBgNGbi5OZjBgFBEWYgYDAAdxAJTQaRgKAAAAAElFTkSuQmCC',
        ),
      );
      final f = graph([
        node(DesktopFlowNodeType.visualTrigger, 't')
          ..templateImagePath = image.path,
      ], []);
      final file = File('${temp.path}/legacy.json');
      await file.writeAsString(jsonEncode(f.toJson()));
      expect(await storage.importFlowFromFile(file.path), isNull);
      final imported = (await storage.importFlowFromFile(
        file.path,
        replaceTemplate: (_) => image.readAsBytes(),
      ))!;
      expect(imported.nodes.last.templateImagePath, isNot(image.path));
      expect(
        await File(imported.nodes.last.templateImagePath!).readAsBytes(),
        await image.readAsBytes(),
      );
      expect(await image.exists(), true);
    },
  );

  test('Mixed history replays the entire recorded drag path', () async {
    final f = (await storage.createFlowFromActionHistory('drag', [
      {
        'action': {
          'type': 'drag',
          'button': 'right',
          'path': [
            {'x': 5, 'y': 5},
            [10, 20],
            {'x': 25, 'y': 25},
          ],
        },
      },
      {
        'action': {
          'type': 'hotkey',
          'keys': ['b'],
        },
      },
    ]))!;
    expect(f.nodes.map((n) => n.nodeType.name), [
      'start',
      'swipe',
      'keyboard',
      'done',
    ]);
    final saved = (await storage.loadFlow(f.id))!;
    for (final n in saved.nodes) {
      n.settleDelayMs = 0;
    }
    expect((await engine.executeFlow(saved)).success, true);
    expect(input.actions.first.button, 'right');
    expect(input.actions.first.path![1], {'x': 10, 'y': 20});
  });
  test('Timed Hold and standalone Release never send a press', () async {
    final clock = Stopwatch()..start();
    for (final a in [KeyboardActionType.hold, KeyboardActionType.release]) {
      final n = keyNode('f5')
        ..keyboardConfig = KeyboardNodeConfig(
          keys: ['f5'],
          action: a,
          holdDurationMs: 900,
        );
      expect((await engine.executeFlow(graph([n], []))).success, true);
    }
    expect(input.actions.map((a) => a.type), ['key_down', 'key_up', 'key_up']);
    expect(clock.elapsedMilliseconds, greaterThanOrEqualTo(890));
  });
  test('Stop releases held keys immediately', () async {
    final n = keyNode('shift')
      ..keyboardConfig = const KeyboardNodeConfig(
        action: KeyboardActionType.hold,
        keys: ['shift'],
        holdDurationMs: 10000,
      );
    input.onExecute = () async {
      if (input.actions.length == 1) engine.stopFlow();
    };
    expect((await engine.executeFlow(graph([n], []))).success, false);
    expect(input.actions.map((a) => a.type), ['key_down', 'key_up']);
  });
  test('Keyboard rejects zero repeats before input', () async {
    final n = keyNode('a')
      ..keyboardConfig = const KeyboardNodeConfig(keys: ['a'], repeatCount: 0);
    expect((await engine.executeFlow(graph([n], []))).success, false);
    expect(input.actions, isEmpty);
  });
  test('Only a saved draft changes vault and pre-login credentials', () async {
    final f = graph([node(DesktopFlowNodeType.unlock, 'u')], []);
    await storage.saveFlow(f);
    await vault.saveUnlockPassword('u', 'mock-value', flowId: f.id);
    await provider.openFlow(f.id);
    expect(await provider.hasUnlockPassword('u'), true);
    await provider.deleteUnlockPassword('u');
    expect(provider.isDirty, true);
    provider.closeBuilder();
    await provider.openFlow(f.id);
    expect(await provider.hasUnlockPassword('u'), true);
    expect(pipe.deleted, 0);
    await provider.saveUnlockPassword('u', 'new-value');
    expect(await vault.getUnlockPassword('u', flowId: f.id), 'mock-value');
    expect(
      jsonEncode(provider.currentFlow!.toJson()),
      isNot(contains('new-value')),
    );
    await provider.saveFlow();
    expect(await vault.getUnlockPassword('u', flowId: f.id), 'new-value');
    expect(pipe.provisioned, 1);
    await provider.deleteUnlockPassword('u');
    await provider.saveFlow();
    expect(await provider.hasUnlockPassword('u'), false);
    expect(pipe.deleted, 1);
  });
  test(
    'Conditional requires a target even when unrelated buttons exist',
    () async {
      final n = node(DesktopFlowNodeType.conditional, 'if')
        ..conditionOperator = 'element_exists';
      final f = graph(
        [n, keyNode('a'), keyNode('b')],
        [edge('if', 'a', 'true'), edge('if', 'b', 'false')],
      );
      expect((await engine.executeFlow(f)).success, false);
      expect(keys(), isEmpty);
    },
  );
  test(
    'Rewiring legacy unlabeled success removes the original destination',
    () async {
      final f = (await storage.createFlowFromActionHistory('generated', [
        {
          'action': {
            'type': 'hotkey',
            'keys': ['a'],
          },
        },
        {
          'action': {
            'type': 'hotkey',
            'keys': ['b'],
          },
        },
      ]))!;
      expect(f.edges.every((e) => e.label == 'success'), true);
      for (final e in f.edges) {
        e.label = null;
      }
      await storage.saveFlow(f);
      await provider.openFlow(f.id);
      final draft = provider.currentFlow!,
          first = draft.nodes[1],
          end = draft.nodes.last;
      provider.startConnecting(first.id, label: 'success');
      provider.completeConnection(end.id);
      expect(draft.outgoingEdges(first.id).single.toNodeId, end.id);
      for (final n in draft.nodes) {
        n.settleDelayMs = 0;
      }
      await provider.runFlow();
      expect(keys(), isEmpty);
      provider.removeEdge(
        draft
            .outgoingEdges(first.id)
            .singleWhere((e) => e.label == 'success')
            .id,
      );
      expect(draft.outgoingEdges(first.id), isEmpty);
      await provider.runFlow();
      expect(keys(), isEmpty);
    },
  );
  test(
    'Ambiguous graphs do not run unreachable actions or foreign failure routes',
    () async {
      for (final edges in [
        [edge('a', 'b'), edge('a', 'c', 'success')],
        [edge('a', 'b', 'success'), edge('a', 'c', 'success')],
        [edge('a', 'b'), edge('s', 'c', 'failure')],
      ]) {
        final flow = graph([keyNode('a'), keyNode('b'), keyNode('c')], edges);
        await storage.saveFlow(flow);
        expect((await engine.executeFlow(flow)).success, false);
        await provider.openFlow(flow.id);
        await provider.runFlow();
        expect(provider.lastResult!.success, false);
      }
      final wrong = graph(
        [keyNode('a'), keyNode('b'), keyNode('c')],
        [edge('a', 'b'), edge('b', 'c')],
      );
      wrong.nodes[1].onFailureEdgeId = wrong.edges.last.id;
      expect(
        (await engine.executeFlow(wrong)).errorMessage,
        contains('failure connection'),
      );
      expect(input.actions, isEmpty);
    },
  );
  test(
    'A measured recorded scroll retains its distance and captured target',
    () async {
      final flow = (await storage.createFlowFromActionHistory('Measured', [
        {
          'action': {
            'type': 'scroll',
            'scrollDistancePx': 75,
            'direction': 'down',
          },
          'result': {'status': 'verified', 'targetX': 12, 'targetY': 23},
        },
      ]))!;
      input.result = {
        'status': 'verified',
        'verified': true,
        'measurement': 'visual_translation',
        'movedPx': 75,
      };
      final result = await engine.executeFlow(
        (await storage.loadFlow(flow.id))!,
      );
      expect(result.success, true, reason: result.errorMessage);
      expect(input.actions.single.scrollDistancePx, 75);
      expect(input.actions.single.amount, isNull);
    },
  );
  test('Missing wheel position requests a new selection', () async {
    String? message;
    final f = await storage.createFlowFromActionHistory('wheel', [
      {
        'action': {'type': 'scroll', 'amount': 120, 'direction': 'down'},
        'result': {'status': 'executed'},
      },
    ], onWarning: (s) => message = s);
    expect(f, isNull);
    expect(message, contains('scroll target'));
    final captured = (await storage.createFlowFromActionHistory('captured', [
      {
        'action': {'type': 'scroll', 'amount': 120},
        'result': {'status': 'verified', 'targetX': 88, 'targetY': 66},
      },
    ]))!;
    expect((await engine.executeFlow(captured)).success, true);
    expect(input.actions.single.x, 88);
    expect(input.actions.single.y, 66);
  });
  test('Deleting an imported flow removes its owned image', () async {
    final f = graph([node(DesktopFlowNodeType.visualTrigger, 'v')], []);
    final json = f.toJson()
      ..['templatePngs'] = {
        'v':
            'iVBORw0KGgoAAAANSUhEUgAAAAMAAAADCAIAAADZSiLoAAAAG0lEQVQIHWNkYmRgBgNGbi5OZjBgFBEWYgYDAAdxAJTQaRgKAAAAAElFTkSuQmCC',
      };
    final file = File('${temp.path}/new.json');
    await file.writeAsString(jsonEncode(json));
    final imported = (await storage.importFlowFromFile(file.path))!;
    final img = File(imported.nodes.last.templateImagePath!);
    expect(await img.exists(), true);
    final replacement = await img.copy('${img.parent.path}/replacement.png');
    final extra = await img.copy('${img.parent.path}/unrelated.png');
    final shared = await img.copy(
      '${img.parent.path}/kept_ebad4190-a661-4b0b-8bdd-dc09945a3272.png',
    );
    await storage.saveFlow(
      graph([
        node(DesktopFlowNodeType.visualTrigger, 'shared')
          ..templateImagePath = shared.path,
      ], []),
    );
    imported.nodes.last.templateImagePath = replacement.path;
    await storage.saveFlow(imported);
    await provider.deleteFlow(imported.id);
    expect(await extra.exists(), true);
    expect(await shared.exists(), true);
    expect(await replacement.exists(), false);
    expect(await storage.flowExists(imported.id), false);
    expect(await img.exists(), false);
  });
  test('PNG signature and 25 zeros rejected at import', () async {
    final f = graph([node(DesktopFlowNodeType.visualTrigger, 'v')], []);
    final invalid = base64Encode([
      137,
      80,
      78,
      71,
      13,
      10,
      26,
      10,
      ...List.filled(25, 0),
    ]);
    final json = f.toJson()..['templatePngs'] = {'v': invalid};
    final file = File('${temp.path}/bad.json');
    await file.writeAsString(jsonEncode(json));
    expect(await storage.importFlowFromFile(file.path), isNull);
  });
  testWidgets(
    'Applying Element Appears preserves selector and disabled state',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 1100));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      provider.newFlow('Trigger fixture');
      provider.updateFlowTrigger(
        FlowTrigger(
          type: FlowTriggerType.elementAppear,
          elementMatch: UITargetSelector.fromStableId('id1'),
          enabled: false,
        ),
      );
      await tester.pumpWidget(
        ChangeNotifierProvider<FlowBuilderProvider>.value(
          value: provider,
          child: const MaterialApp(home: Scaffold(body: FlowBuilderScreen())),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(provider.currentFlow!.trigger.summary));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Apply'));
      await tester.pumpAndSettle();
      expect(provider.currentFlow!.trigger.elementMatch?.stableId, 'id1');
      expect(provider.currentFlow!.trigger.enabled, false);
    },
  );
  testWidgets(
    'An explicit scheduled trigger validates, saves and can be disabled',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 1100));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      provider.newFlow('Schedule');
      await tester.pumpWidget(
        ChangeNotifierProvider.value(
          value: provider,
          child: const MaterialApp(home: Scaffold(body: FlowBuilderScreen())),
        ),
      );
      await tester.pumpAndSettle();
      Future<void> tap(String text) async {
        await tester.tap(find.text(text).last);
        await tester.pumpAndSettle();
      }

      await tap('Manual');
      await tap(FlowTriggerType.scheduled.displayName);
      await tap('Enable automatic runs');
      await tester.enterText(find.byKey(const ValueKey('interval')), '0');
      await tap('Apply');
      expect(find.textContaining('at least 1000'), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('interval')), '5000');
      await tap('Apply');
      expect(provider.currentFlow!.trigger.automatic, true);
      expect(provider.currentFlow!.trigger.scheduleIntervalMs, 5000);
      await tap(provider.currentFlow!.trigger.summary);
      await tap('Enable automatic runs');
      await tap('Apply');
      expect(provider.currentFlow!.trigger.automatic, false);
    },
  );
  testWidgets('List Run waits for a slow load', (tester) async {
    tester.view.physicalSize = const Size(1100, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    provider.dispose();
    final a11y = AccessibilityTreeService(log: log, bridge: screen);
    provider = FlowBuilderProvider(
      storage: storage,
      execution: engine,
      a11y: a11y,
      bridge: screen,
      log: log,
      credentials: vault,
      pipe: pipe,
      adminService: UnlockAdminService(pipe: pipe, log: log),
    );
    storage.slow = graph([keyNode('a')], []);
    await provider.loadFlows();
    await tester.pumpWidget(
      ChangeNotifierProvider<FlowBuilderProvider>.value(
        value: provider,
        child: const MaterialApp(home: Scaffold(body: FlowListPanel())),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Run'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 101));
    expect(provider.currentFlow, isNull);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(provider.currentFlow?.id, storage.slow!.id);
    expect(provider.lastResult?.success, true);
    expect(keys(), ['a']);
  });
}
