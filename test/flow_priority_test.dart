import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:autonion_cross_device/core/di/service_locator.dart';
import 'package:autonion_cross_device/core/services/logging_service.dart';
import 'package:autonion_cross_device/features/connection/providers/connection_provider.dart';
import 'package:autonion_cross_device/features/connection/services/device_info_service.dart';
import 'package:autonion_cross_device/features/connection/services/paired_device_service.dart';
import 'package:autonion_cross_device/features/connection/services/websocket_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/models/desktop_flow_models.dart';
import 'package:autonion_cross_device/features/desktop_automation/providers/flow_builder_provider.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/accessibility_tree_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/flow_execution_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/flow_storage_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/secure_credential_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/unlock_admin_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/unlock_service_pipe.dart';
import 'package:autonion_cross_device/features/triggers/services/trigger_rule_service.dart';
import 'package:autonion_cross_device/ui/screens/flow_builder_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'flow_builder_execution_test.dart' show RecordingInput, node, edge;
import 'flow_regression_test.dart' show graph, EmptyScreen, keyNode;
import 'connection_recovery_test.dart'
    show until, QuietBrowser, QuietClipboard, DelayedDiscovery;

class StubChannel implements WebSocketChannel {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected network access');
}

class MockSocket extends WebSocketService {
  final queue = StreamController<WebSocketClientCommand>();
  final events = <Map<String, dynamic>>[];
  @override
  Stream<WebSocketClientCommand> get commandStream => queue.stream;
  @override
  Future<int> startServer() async => 1;
  @override
  Future<void> stopServer() async {}
  @override
  void broadcastEvent(Map<String, dynamic> event) {
    events.add(event);
  }

  void emit(String type, String flow, String txn, {String? runId}) {
    final ch = StubChannel();
    final client = ConnectedClient(
      socket: ch,
      isLoopback: true,
      remoteIp: '127.0.0.1',
    )..markAuthenticated(deviceId: 'fixture', deviceName: 'test');
    queue.add(
      WebSocketClientCommand(ch, {
        'type': type,
        'transactionId': txn,
        'flowId': flow,
        if (runId != null) 'runId': runId,
      }, client),
    );
  }

  List<Map<String, dynamic>> forTxn(String txn) =>
      events.where((e) => e['transactionId'] == txn).toList();
}

class FixtureScreen extends EmptyScreen {
  FixtureScreen(super.log);
  bool enabled = true;
  bool empty = false, edit = false, readOnly = false;
  int focused = 1;
  @override
  Future<dynamic> sendCommand(
    String action, [
    Map<String, dynamic>? payload,
  ]) async {
    if (action != 'get_screen_state') throw StateError(action);
    return <String, dynamic>{
      'elements': [
        if (!empty)
          for (var i = 1; i <= 2; i++)
            <String, dynamic>{
              'id': 'node_$i',
              'stableId': 'id$i',
              'name': 'Item$i',
              'type': edit && i == 1 ? 'EditControl' : 'ButtonControl',
              if (edit && i == 1) 'isEditable': !readOnly,
              'role': 'button',
              'isFocused': i == focused,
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final log = LoggingService();
  late FlowExecutionService engine;
  late RecordingInput input;
  late FlowBuilderProvider provider;
  late Directory temp;
  late SecureCredentialService vault;
  late FlowStorageService storage;
  late UnlockServicePipe pipe;
  late FixtureScreen screen;
  List<String> keys() => input.actions.map((a) => a.keys!.single).toList();
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('flow_regression_');
    storage = FlowStorageService(root: temp, log: log);
    FlutterSecureStorage.setMockInitialValues({});
    vault = SecureCredentialService(log: log, flows: storage);
    final bridge = screen = FixtureScreen(log);
    final a11y = AccessibilityTreeService(log: log, bridge: bridge);
    pipe = UnlockServicePipe(log: log);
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
  test('Auto type requires an editable input, including post action', () async {
    for (final mode in ['empty', 'button', 'readonly']) {
      screen.empty = mode == 'empty';
      screen.edit = mode == 'readonly';
      screen.readOnly = true;
      final n = node(DesktopFlowNodeType.typeText, 't', text: 'sample')
        ..postAction = 'enter';
      final result = await engine.executeFlow(graph([n], []));
      expect(result.errorMessage, contains('editable'));
      expect(input.actions, isEmpty);
    }
  });
  test('Focus must remain with the same input after clicking', () async {
    screen.edit = true;
    screen.focused = 0;
    final n = node(DesktopFlowNodeType.typeText, 't', text: 'sample')
      ..postAction = 'enter';
    input.onExecute = () async {
      screen.focused = 2;
    };
    final r = await engine.executeFlow(graph([n], []));
    expect(r.errorMessage, contains('confirm focus'));
    expect(input.actions.map((a) => a.type), ['click']);
    input.actions.clear();
    input.onExecute = () async {
      screen.focused = 1;
    };
    expect((await engine.executeFlow(graph([n], []))).success, true);
    expect(input.actions.map((a) => a.type), ['click', 'type', 'hotkey']);
    expect(input.actions.last.requiredFocusId, 'id1');
    input.actions.clear();
    expect((await engine.executeFlow(graph([n], []))).success, true);
    expect(input.actions.map((a) => a.type), ['type', 'hotkey']);
  });
  test('Empty and whitespace selectors never match or send input', () async {
    for (final type in [
      DesktopFlowNodeType.click,
      DesktopFlowNodeType.doubleClick,
      DesktopFlowNodeType.rightClick,
      DesktopFlowNodeType.typeText,
      DesktopFlowNodeType.uiDetect,
      DesktopFlowNodeType.scroll,
    ]) {
      final n = node(type, 'n')
        ..target = const UITargetSelector(
          mode: UITargetMode.uiaAttribute,
          name: '  ',
        );
      final r = await engine.executeFlow(graph([n], []));
      expect(r.errorMessage, contains('attributes'), reason: type.name);
      expect(input.actions, isEmpty);
    }
    final good = node(DesktopFlowNodeType.click, 'c')
      ..target = UITargetSelector.fromAttributes(name: 'Item2');
    expect((await engine.executeFlow(graph([good], []))).success, true);
    expect(input.actions.single.x, 25);
  });
  test(
    'Recorded type preserves insert and replace through save and reload',
    () async {
      for (final replace in [false, true, null]) {
        final f = (await storage.createFlowFromActionHistory('typing', [
          {
            'action': {
              'type': 'type',
              'text': 'abc',
              if (replace != null) 'replace': replace,
            },
          },
        ]))!;
        final saved = (await storage.loadFlow(f.id))!;
        expect((await engine.executeFlow(saved)).success, true);
        expect(input.actions.last.replace, replace == true);
      }
      final legacy = node(DesktopFlowNodeType.typeText, 'legacy');
      expect(DesktopFlowNode.fromJson(legacy.toJson()).replaceText, true);
    },
  );
  test('Only completed actions survive recovery and retries', () async {
    String? warning;
    final history = <Map<String, dynamic>>[
      for (final status in [
        'failed',
        'cancelled',
        'rejected',
        'unverified',
        'pending',
        null,
        'executed',
        'verified',
      ])
        {
          'action': {
            'type': 'hotkey',
            'keys': [status ?? 'missing'],
          },
          if (status != null) 'result': {'status': status},
        },
    ];
    final f = (await storage.createFlowFromActionHistory(
      'retry',
      history,
      onWarning: (s) => warning = s,
    ))!;
    expect(warning, contains('Skipped 6'));
    for (final n in f.nodes) {
      n.settleDelayMs = 0;
    }
    expect((await engine.executeFlow(f)).success, true);
    expect(keys(), ['executed', 'verified']);
    expect(
      await storage.createFlowFromActionHistory('empty', [history.first]),
      isNull,
    );
    expect((await storage.listFlows()).length, 1);
  });
  test('Unsupported node types cannot be silently converted to Done', () async {
    final f = graph([keyNode('a'), keyNode('b')], [edge('a', 'b')]);
    final file = File('${temp.path}/newer.json');
    await file.writeAsString(
      jsonEncode(
        f.toJson(),
      ).replaceFirst('"nodeType":"keyboard"', '"nodeType":"futureAction"'),
    );
    String? message;
    expect(
      await storage.importFlowFromFile(file.path, onError: (s) => message = s),
      isNull,
    );
    expect(message, contains('futureAction'));
    expect(message, contains('"a"'));
    expect(await storage.listFlows(), isEmpty);
  });
  test('Cycles including failure wires fail before any input', () async {
    for (final label in ['success', 'failure']) {
      final r = await engine.executeFlow(
        graph(
          [keyNode('a'), keyNode('b')],
          [edge('a', 'b'), edge('b', 'a', label)],
        ),
      );
      expect(r.errorMessage, contains('Repeat until stopped'));
      expect(input.actions, isEmpty);
    }
  });
  test('Nested Repeat respects outer Done on every iteration', () async {
    final r = await engine.executeFlow(
      graph(
        [repeat('outer', 2), repeat('inner', 2), keyNode('a'), keyNode('c')],
        [
          edge('outer', 'inner', 'body'),
          edge('inner', 'a', 'body'),
          edge('a', 'c'),
          edge('outer', 'c', 'done'),
        ],
      ),
    );
    expect(r.success, true, reason: r.errorMessage);
    expect(keys(), ['a', 'a', 'a', 'a', 'c']);
  });
  test(
    'Repeat until stopped yields, persists and never follows Done or Failure on Stop',
    () async {
      final loop = repeat('outer', 2)..repeatUntilStopped = true;
      final f = graph(
        [loop, keyNode('a'), keyNode('d'), keyNode('x')],
        [
          edge('outer', 'a', 'body'),
          edge('a', 'outer'),
          edge('outer', 'd', 'done'),
          edge('outer', 'x', 'failure'),
        ],
      );
      await storage.saveFlow(f);
      final saved = (await storage.loadFlow(f.id))!;
      expect(saved.findNode('outer')!.repeatUntilStopped, true);
      input.onExecute = () async {
        if (input.actions.length == 5) Timer.run(engine.stopFlow);
      };
      final r = await engine
          .executeFlow(saved)
          .timeout(const Duration(seconds: 3));
      expect(r.errorMessage, contains('Stopped'));
      expect(keys(), List.filled(5, 'a'));
      expect(engine.isRunning, false);
      loop.repeatUntilStopped = false;
      input.actions.clear();
      expect((await engine.executeFlow(f)).success, true);
      expect(keys(), ['a', 'a', 'd']);
      loop.repeatCount = 0;
      expect((await engine.executeFlow(f)).success, true);
      expect(keys().last, 'x');
    },
  );
  test('Stop interrupts long wait in a nested continuous loop', () async {
    final f = graph(
      [
        repeat('outer', 3),
        repeat('inner', 1)..repeatUntilStopped = true,
        node(DesktopFlowNodeType.delay, 'delay')..delayMs = 30000,
        keyNode('d'),
      ],
      [
        edge('outer', 'inner', 'body'),
        edge('inner', 'delay', 'body'),
        edge('outer', 'd', 'done'),
      ],
    );
    final r = await engine
        .executeFlow(
          f,
          onProgress: (p) {
            if (p.nodeId == 'delay') {
              Timer(const Duration(milliseconds: 10), engine.stopFlow);
            }
          },
        )
        .timeout(const Duration(seconds: 2));
    expect(r.errorMessage, contains('Stopped'));
    expect(keys(), isEmpty);
  });
  test(
    'Continuous execution bounds progress history and releases the runner',
    () async {
      final f = graph(
        [
          repeat('outer', 1)..repeatUntilStopped = true,
          repeat('inner', 600),
          keyNode('a'),
        ],
        [edge('outer', 'inner', 'body'), edge('inner', 'a', 'body')],
      );
      await storage.saveFlow(f);
      await provider.openFlow(f.id);
      input.onExecute = () async {
        if (input.actions.length == 610) provider.stopFlow();
      };
      await provider.runFlow().timeout(const Duration(seconds: 4));
      expect(keys(), hasLength(610));
      expect(provider.progressLog.length, lessThanOrEqualTo(1000));
      expect(provider.lastResult!.errorMessage, contains('Stopped'));
      expect(engine.isRunning, false);
    },
  );
  test('Snapshot isolates nested window coordinates', () {
    final point = {'xRatio': 0.5, 'yRatio': 0.1};
    final n = node(DesktopFlowNodeType.scroll, 'scroll')
      ..scrollPath = ScrollPath(
        startX: 0,
        startY: 0,
        endX: 0,
        endY: 10,
        targetBinding: {'point': point},
      );
    final snapshot = graph([n], []).snapshot();
    point['xRatio'] = 0.9;
    expect(
      snapshot
          .findNode('scroll')!
          .scrollPath!
          .targetBinding!['point']['xRatio'],
      0.5,
    );
  });
  test('Draft node edits and removals never change the active run', () async {
    final f = graph(
      [keyNode('a'), keyNode('b'), keyNode('c')],
      [edge('a', 'b'), edge('b', 'c')],
    );
    await storage.saveFlow(f);
    await provider.openFlow(f.id);
    final entered = Completer<void>(), release = Completer<void>();
    input.onExecute = () async {
      if (!entered.isCompleted) entered.complete();
      await release.future;
    };
    final run = provider.runFlow();
    await entered.future;
    provider.currentFlow!.findNode('b')!.keyboardConfig!.keys[0] = 'x';
    provider.removeNode('c');
    release.complete();
    await run;
    expect(keys(), ['a', 'b', 'c']);
    expect(provider.lastResult!.success, true);
    input.actions.clear();
    await provider.runFlow();
    expect(keys(), ['a', 'x']);
  });
  testWidgets('Repeat switch preserves the count when toggled off', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1320, 1100));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    provider.newFlow('Repeat settings');
    provider.addNode(DesktopFlowNodeType.repeat, 9900, 10200);
    final loop = provider.currentFlow!.nodes.last;
    provider.selectNode(loop.id);
    await tester.pumpWidget(
      ChangeNotifierProvider<FlowBuilderProvider>.value(
        value: provider,
        child: const MaterialApp(home: Scaffold(body: FlowBuilderScreen())),
      ),
    );
    await tester.pumpAndSettle();
    expect(loop.repeatCount, 3);
    for (final enabled in [true, false]) {
      await tester.tap(find.text('Repeat until stopped'));
      await tester.pumpAndSettle();
      expect(loop.repeatUntilStopped, enabled);
      expect(loop.repeatCount, 3);
      expect(
        find.text('Repeat count'),
        enabled ? findsNothing : findsOneWidget,
      );
    }
  });
  test('Remote flow responses and mismatched Stop', () async {
    SharedPreferences.setMockInitialValues({});
    final info = DeviceInfoService(),
        ws = MockSocket(),
        rules = TriggerRuleService();
    final discovery = DelayedDiscovery(info)..gate.complete();
    final paired = PairedDeviceService(log: log, syncTrust: (_) async => true);
    final conn = ConnectionProvider(
      loggingService: log,
      webSocketService: ws,
      discoveryService: discovery,
      deviceInfoService: info,
      browserLauncherService: QuietBrowser(),
      clipboardSyncService: QuietClipboard(),
      triggerRuleService: rules,
      pairedDeviceService: paired,
    );
    getIt.registerSingleton<FlowStorageService>(storage);
    getIt.registerSingleton<FlowExecutionService>(engine);
    await conn.startServices();

    try {
      final f = graph([keyNode('a')], []);
      await storage.saveFlow(f);
      ws.emit('trigger_flow', f.id, 'first');
      await until(() => ws.forTxn('first').any((e) => e['isFinal'] == true));
      final oldRun = ws.forTxn('first').first['runId'] as String;
      final entered = Completer<void>(), release = Completer<void>();
      input.onExecute = () async {
        entered.complete();
        await release.future;
      };
      ws.emit('trigger_flow', f.id, 'second');
      await entered.future;
      final current = ws.forTxn('second').first['runId'] as String;
      expect(current, isNot(oldRun));
      for (final target in ['wrong', '', f.id]) {
        final txn = 'stop-$target';
        ws.emit(
          'stop_flow',
          target,
          txn,
          runId: target == f.id ? oldRun : null,
        );
        await until(() => ws.forTxn(txn).isNotEmpty);
        expect(ws.forTxn(txn).single['status'], 'failed');
        expect(engine.stopRequested, false);
      }
      ws.emit('stop_flow', f.id, 'correct', runId: current);
      await until(() => ws.forTxn('correct').isNotEmpty);
      expect(engine.stopRequested, true);
      release.complete();
      await until(() => ws.forTxn('second').any((e) => e['isFinal'] == true));
      expect(ws.forTxn('second').last['status'], 'failed');
      expect(engine.isRunning, false);
    } finally {
      await conn.stopServices();
      await ws.queue.close();
      await getIt.reset();
      paired.dispose();
      rules.dispose();
      ws.dispose();
    }
  });
}
