import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:autonion_cross_device/core/services/logging_service.dart';
import 'package:autonion_cross_device/features/browser_automation/services/flow_browser_service.dart';
import 'package:autonion_cross_device/features/connection/services/websocket_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/models/desktop_action.dart';
import 'package:autonion_cross_device/features/desktop_automation/models/desktop_flow_models.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/accessibility_tree_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/flow_execution_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/input_simulation_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/python_bridge_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/secure_credential_service.dart';

class RecordingBridge extends PythonBridgeService {
  int stopCalls = 0;
  Future<void> Function()? onStop;
  RecordingBridge(LoggingService log) : super(log: log);
  @override
  Future<void> stop() async {
    stopCalls++;
    await onStop?.call();
  }
}

class RecordingInput extends InputSimulationService {
  final actions = <DesktopAction>[];
  Map<String, dynamic> result = {'status': 'executed'};
  Future<void> Function()? onExecute;
  RecordingInput(PythonBridgeService bridge)
    : super(log: LoggingService(), bridge: bridge);
  @override
  Future<Map<String, dynamic>> execute(DesktopAction action) async {
    actions.add(action);
    await onExecute?.call();
    return result;
  }
}

class RecordingBrowser extends FlowBrowserService {
  final calls = <Map<String, dynamic>>[];
  final rows = <Map<String, dynamic>>[
    {
      'value': 'Arthur Coleman',
      'fields': {
        'first_name': 'Arthur',
        'last_name': 'Coleman',
        'column_1': 'Arthur',
      },
    },
    {
      'value': 'Oliver Bennett',
      'fields': {
        'first_name': 'Oliver',
        'last_name': 'Bennett',
        'column_1': 'Oliver',
      },
    },
  ];
  void Function(Map<String, dynamic>)? onFill;
  bool failFirst = false;
  Map<String, dynamic>? scrollResult;
  RecordingBrowser() : super(WebSocketService());
  @override
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> target, [
    Map<String, dynamic> parameters = const {},
  ]) async {
    calls.add({'operation': operation, 'target': target, ...parameters});
    if (operation == 'extract') return {'children': rows};
    if (operation == 'fill') {
      onFill?.call(parameters);
      if (failFirst && parameters['text'] == 'Arthur') {
        throw StateError('Field rejected input');
      }
    }
    if (operation == 'scroll') {
      final sign = {'up', 'left'}.contains(parameters['direction']) ? -1 : 1;
      final distance =
          (parameters['distancePx'] as num?) ??
          (parameters['amount'] as num) * 120;
      return scrollResult ??
          {
            'status': 'verified',
            'verified': true,
            'moved': distance * sign,
            'before': 1000,
            'after': 1000 + distance * sign,
          };
    }
    return {'status': 'verified'};
  }
}

UITargetSelector dom(String browser, String selector) => UITargetSelector(
  mode: UITargetMode.browserDom,
  browser: {
    'browserId': browser,
    'tabId': browser == 'source' ? 1 : 2,
    'frameId': 0,
    'url': 'https://$browser.test',
    'selector': selector,
  },
);
DesktopFlowNode node(DesktopFlowNodeType type, String id, {String? text}) =>
    DesktopFlowNode(
      id: id,
      nodeType: type,
      label: id,
      text: text,
      settleDelayMs: 0,
    );
DesktopFlowEdge edge(String from, String to, [String? label]) =>
    DesktopFlowEdge.create(fromNodeId: from, toNodeId: to, label: label);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late RecordingBrowser browser;
  late RecordingInput input;
  late RecordingBridge bridge;
  late FlowExecutionService execution;
  late DesktopFlow flow;
  late DesktopFlowNode iterator;
  setUp(() {
    final log = LoggingService();
    bridge = RecordingBridge(log);
    browser = RecordingBrowser();
    input = RecordingInput(bridge);
    execution = FlowExecutionService(
      input: input,
      a11y: AccessibilityTreeService(log: log, bridge: bridge),
      bridge: bridge,
      log: log,
      credentials: SecureCredentialService(log: log),
      browser: browser,
    );
    iterator = node(DesktopFlowNodeType.dataIterator, 'iterator')
      ..containerTarget = dom('source', '#people')
      ..dataIteratorConfig = const DataIteratorConfig(
        clickEachItem: false,
        continueOnError: false,
        delayBetweenMs: 0,
      );
    flow = DesktopFlow(
      name: 'Two browsers',
      nodes: [
        node(DesktopFlowNodeType.start, 'start'),
        iterator,
        node(
          DesktopFlowNodeType.typeText,
          'first',
          text: '{{current_item.first_name}}',
        )..target = dom('destination', '#first'),
        node(
          DesktopFlowNodeType.typeText,
          'last',
          text: '{{current_item.last_name}}',
        )..target = dom('destination', '#last'),
        node(DesktopFlowNodeType.typeText, 'after', text: 'finished')
          ..target = dom('destination', '#status'),
        node(DesktopFlowNodeType.done, 'done'),
      ],
      edges: [
        edge('start', 'iterator'),
        edge('iterator', 'first', 'body'),
        edge('first', 'last'),
        edge('last', 'iterator'),
        edge('iterator', 'after', 'done'),
        edge('after', 'done'),
      ],
    );
  });
  tearDown(() {
    execution.dispose();
    browser.ws.dispose();
  });

  test(
    'Browser iterator forwards the record identity and never falls back to unguarded clicks',
    () async {
      iterator.dataIteratorConfig = iterator.dataIteratorConfig!.copyWith({
        'clickEachItem': true,
      });
      final unsupported = await execution.executeFlow(flow);
      expect(unsupported.errorMessage, contains('identity'));
      expect(browser.calls.map((c) => c['operation']), ['extract']);
      browser.calls.clear();
      for (var i = 0; i < browser.rows.length; i++) {
        browser.rows[i]['selector'] = '#row$i';
        browser.rows[i]['members'] = [
          {'selector': '#row$i', 'id': 'row-$i'},
        ];
      }
      final r = await execution.executeFlow(flow);
      expect(r.success, true, reason: r.errorMessage);
      final clicks = browser.calls
          .where((c) => c['operation'] == 'clickRecord')
          .toList();
      expect(clicks.length, 2);
      expect(clicks.last['members'], browser.rows.last['members']);
      expect(clicks.last['container'], '#people');
      expect(clicks.last['target']['selector'], '#row1');
      expect(browser.calls.any((c) => c['operation'] == 'click'), false);
    },
  );

  test(
    'Empty iterator output does not erase a destination or advance the body',
    () async {
      (browser.rows.first['fields'] as Map)['first_name'] = '';
      final result = await execution.executeFlow(flow);
      expect(result.success, false);
      expect(browser.calls.map((c) => c['operation']), ['extract']);
    },
  );

  test(
    'DOM iterator fills each destination field in order and follows Done exactly once',
    () async {
      final result = await execution.executeFlow(flow);
      expect(result.success, isTrue, reason: result.errorMessage);
      final fills = browser.calls
          .where((c) => c['operation'] == 'fill')
          .toList();
      expect(fills.map((c) => c['text']), [
        'Arthur',
        'Coleman',
        'Oliver',
        'Bennett',
        'finished',
      ]);
      expect(
        fills.every((c) => c['target']['browserId'] == 'destination'),
        isTrue,
      );
      expect(browser.calls.first['target']['browserId'], 'source');
      expect(input.actions, isEmpty);
    },
  );

  test(
    'preview uses the same settings and saved DOM targets survive JSON round trip',
    () async {
      iterator.dataIteratorConfig = iterator.dataIteratorConfig!.copyWith({
        'rowSelector': '.record',
        'fieldNames': 'first_name,last_name',
        'groupSize': 2,
      });
      final restored = DesktopFlow.fromJson(
        jsonDecode(jsonEncode(flow.toJson())),
      );
      final saved = restored.findNode('iterator')!;
      expect(saved.containerTarget!.browser, iterator.containerTarget!.browser);
      await execution.previewIterator(saved);
      expect(browser.calls.single['rowSelector'], '.record');
      expect(browser.calls.single['groupSize'], 2);
      expect(
        saved.dataIteratorConfig!.copyWith({'delayBetweenMs': 42}).fieldNames,
        'first_name,last_name',
      );
    },
  );

  test(
    'empty data and missing body fail rather than silently succeeding',
    () async {
      browser.rows.clear();
      expect(
        (await execution.executeFlow(flow)).errorMessage,
        contains('no items'),
      );
      flow.edges.removeWhere((e) => e.fromNodeId == 'iterator');
      expect(
        (await execution.executeFlow(flow)).errorMessage,
        contains('Body'),
      );
    },
  );

  test('unknown field stops before any destination input is sent', () async {
    flow.findNode('first')!.text = '{{current_item.misspelled}}';
    expect(
      (await execution.executeFlow(flow)).errorMessage,
      contains('Unknown flow variable'),
    );
    expect(browser.calls.where((c) => c['operation'] == 'fill'), isEmpty);
  });

  test(
    'stop between body nodes prevents the next field and next record',
    () async {
      browser.onFill = (_) => execution.stopFlow();
      final result = await execution.executeFlow(flow);
      expect(result.success, isFalse);
      expect(result.errorMessage, 'Stopped by user');
      expect(browser.calls.where((c) => c['operation'] == 'fill').length, 1);
    },
  );

  test(
    'continue-on-error runs remaining records but reports failures in final result',
    () async {
      browser.failFirst = true;
      iterator.dataIteratorConfig = iterator.dataIteratorConfig!.copyWith({
        'continueOnError': true,
      });
      final progress = <FlowStepProgress>[];
      final result = await execution.executeFlow(
        flow,
        onProgress: progress.add,
      );
      expect(result.success, isFalse);
      expect(result.errorMessage, contains('1 failures'));
      expect(
        browser.calls
            .where((c) => c['operation'] == 'fill')
            .map((c) => c['text']),
        ['Arthur', 'Oliver', 'Bennett'],
      );
      expect(progress.any((p) => p.status == 'iterator_item_failed'), isTrue);
    },
  );

  test(
    'body failure edge recovers and iterator Done never runs per record',
    () async {
      browser.failFirst = true;
      flow.edges.add(edge('first', 'last', 'failure'));
      final result = await execution.executeFlow(flow);
      expect(result.success, isTrue, reason: result.errorMessage);
      expect(browser.calls.where((c) => c['text'] == 'finished').length, 1);
    },
  );

  test(
    'nested iterator restores outer values and detects recursive iterator cycles',
    () async {
      final inner = node(DesktopFlowNodeType.dataIterator, 'inner')
        ..containerTarget = dom('source', '#inner')
        ..dataIteratorConfig = iterator.dataIteratorConfig;
      flow.nodes.addAll([
        inner,
        node(
          DesktopFlowNodeType.typeText,
          'innerField',
          text: '{{current_item.first_name}}',
        )..target = dom('destination', '#inner'),
      ]);
      flow.edges.removeWhere((e) => e.fromNodeId == 'first');
      flow.edges.addAll([
        edge('first', 'inner'),
        edge('inner', 'innerField', 'body'),
        edge('innerField', 'inner'),
        edge('inner', 'last', 'done'),
      ]);
      final result = await execution.executeFlow(flow);
      expect(result.success, isTrue, reason: result.errorMessage);
      expect(
        browser.calls
            .where(
              (c) =>
                  c['operation'] == 'fill' &&
                  c['target']['selector'] == '#last',
            )
            .map((c) => c['text']),
        ['Coleman', 'Bennett'],
      );
      flow.edges.removeWhere((e) => e.fromNodeId == 'innerField');
      flow.edges.add(edge('innerField', 'iterator'));
      expect(
        (await execution.executeFlow(flow)).errorMessage,
        contains('Recursive iterator'),
      );
    },
  );

  test('body cycles and out-of-scope variables fail clearly', () async {
    flow.edges.removeWhere((e) => e.fromNodeId == 'last');
    flow.edges.add(edge('last', 'first'));
    expect(
      (await execution.executeFlow(flow)).errorMessage,
      contains('Cycle inside iterator'),
    );
    flow.edges.removeWhere((e) => e.fromNodeId == 'last');
    flow.edges.add(edge('last', 'iterator'));
    flow.findNode('after')!.text = '{{current_item.first_name}}';
    expect(
      (await execution.executeFlow(flow)).errorMessage,
      contains('Unknown flow variable'),
    );
  });

  test(
    'native scroll position reaches flow progress and the single-node test',
    () async {
      final scroll = node(DesktopFlowNodeType.scroll, 'scroll')
        ..scrollPath = const ScrollPath(
          startX: 100,
          startY: 200,
          endX: 100,
          endY: 600,
        );
      input.result = {
        'status': 'verified',
        'verified': true,
        'before': 10,
        'after': 24,
        'positionUnit': 'percent',
        'container': 'Native list',
        'backend': 'windows_wheel',
        'wheelUnits': -360,
      };
      expect(await execution.testScroll(scroll), contains('10.00% → 24.00%'));
      expect(execution.isRunning, isFalse);
      expect(input.actions.single.type, 'scroll');
      final progress = <FlowStepProgress>[];
      final result = await execution.executeFlow(
        DesktopFlow(
          name: 'native',
          nodes: [node(DesktopFlowNodeType.start, 'start'), scroll],
          edges: [edge('start', 'scroll')],
        ),
        onProgress: progress.add,
      );
      expect(result.success, isTrue);
      expect(
        progress.any(
          (p) => p.message.contains('Scroll verified: 10.00% → 24.00%'),
        ),
        isTrue,
      );
    },
  );

  test('native no-movement and boundary outcomes stop the flow', () async {
    final scroll = node(DesktopFlowNodeType.scroll, 'scroll')
      ..target = UITargetSelector.coordinate(500, 500);
    final scrollFlow = DesktopFlow(
      name: 'native',
      nodes: [
        node(DesktopFlowNodeType.start, 'start'),
        scroll,
        node(DesktopFlowNodeType.typeText, 'after', text: 'must not run'),
      ],
      edges: [edge('start', 'scroll'), edge('scroll', 'after')],
    );
    for (final status in ['no_movement', 'boundary', 'wrong_direction']) {
      input.result = {
        'status': status,
        'reason': 'Native scroll: $status',
        'wheelUnits': -360,
      };
      final result = await execution.executeFlow(scrollFlow);
      expect(result.success, isFalse);
      expect(result.errorMessage, contains(status));
    }
    expect(input.actions.every((action) => action.type == 'scroll'), isTrue);
  });

  test(
    'unavailable native measurement is explicitly unverified without browser advice',
    () async {
      final scroll = node(DesktopFlowNodeType.scroll, 'scroll')
        ..target = UITargetSelector.coordinate(500, 500);
      input.result = {
        'status': 'unverified',
        'wheelUnits': -360,
        'reason': 'App has no readable accessibility scroll position.',
      };
      final message = await execution.testScroll(scroll);
      expect(message, contains('Wheel input complete (movement unverified)'));
      expect(message, contains('native delta -360'));
      expect(message.toLowerCase(), isNot(contains('browser')));
    },
  );

  test(
    'single-node scroll test locks execution and handles Stop and errors',
    () async {
      final scroll = node(DesktopFlowNodeType.scroll, 'scroll')
        ..target = UITargetSelector.coordinate(500, 500);
      final pendingInput = Completer<void>();
      input.onExecute = () => pendingInput.future;
      final pendingTest = execution.testScroll(scroll);
      expect(execution.isRunning, isTrue);
      await expectLater(execution.testScroll(scroll), throwsStateError);
      execution.stopFlow();
      pendingInput.complete();
      await expectLater(pendingTest, throwsStateError);
      expect(execution.isRunning, isFalse);
      input.onExecute = null;
      scroll.target = null;
      await expectLater(
        execution.testScroll(scroll),
        throwsA(isA<FlowExecutionException>()),
      );
      expect(execution.isRunning, isFalse);
    },
  );

  test(
    'screen scroll aims at region center and converts clicks to wheel units',
    () async {
      final scroll = node(DesktopFlowNodeType.scroll, 'scroll')
        ..scrollAmount = 3
        ..target = UITargetSelector.region(-500, 100, 200, 300);
      final scrollFlow = DesktopFlow(
        name: 'scroll',
        nodes: [node(DesktopFlowNodeType.start, 'start'), scroll],
        edges: [edge('start', 'scroll')],
      );
      expect((await execution.executeFlow(scrollFlow)).success, isTrue);
      expect(input.actions.single.x, -400);
      expect(input.actions.single.y, 250);
      expect(input.actions.single.amount, 360);
      expect(input.actions.single.coordinateSpace, 'screen');
      scroll.target = null;
      expect(
        (await execution.executeFlow(scrollFlow)).errorMessage,
        contains('Select Scroll Start and End'),
      );
    },
  );

  test(
    'browser scrolling reports measured movement in flow progress',
    () async {
      final scroll = node(DesktopFlowNodeType.scroll, 'scroll')
        ..scrollAmount = 3
        ..scrollDirection = 'up'
        // A DOM target must not accidentally use stale desktop points.
        ..scrollPath = const ScrollPath(startX: 0, startY: 0, endX: 50, endY: 0)
        ..target = dom('source', '#panel');
      final progress = <FlowStepProgress>[];
      final scrollFlow = DesktopFlow(
        name: 'scroll',
        nodes: [node(DesktopFlowNodeType.start, 'start'), scroll],
        edges: [edge('start', 'scroll')],
      );
      expect(
        (await execution.executeFlow(
          scrollFlow,
          onProgress: progress.add,
        )).success,
        isTrue,
      );
      expect(
        progress.any((p) => p.message.contains('observed 360.0 CSS px')),
        isTrue,
      );
      expect(input.actions, isEmpty);
      expect(browser.calls.single['direction'], 'up');
    },
  );

  test(
    'saved and duplicated Scroll points drive wheel direction and position',
    () async {
      final original = node(DesktopFlowNodeType.scroll, 'scroll')
        ..scrollPath = const ScrollPath(
          startX: -500,
          startY: 100,
          endX: -300,
          endY: 400,
        )
        ..scrollAmount = 4
        ..scrollDirection = 'left'
        ..target = UITargetSelector.coordinate(99, 99);
      final scroll = DesktopFlowNode.fromJson(
        jsonDecode(jsonEncode(original.toJson())),
      ).copyWith(id: 'copy');
      expect(scroll.scrollPath!.toJson(), original.scrollPath!.toJson());
      expect(scroll.configSummary, contains('down'));
      final scrollFlow = DesktopFlow(
        name: 'points',
        nodes: [node(DesktopFlowNodeType.start, 'start'), scroll],
        edges: [edge('start', 'copy')],
      );
      expect((await execution.executeFlow(scrollFlow)).success, isTrue);
      final action = input.actions.single;
      expect(action.type, 'scroll');
      expect(action.direction, 'down');
      expect(action.x, -400);
      expect(action.y, 250);
      expect(action.amount, 480);
      expect(action.coordinateSpace, 'screen');
      expect(browser.calls, isEmpty);
      scroll.scrollPath = scroll.scrollPath!.reversed;
      expect((await execution.executeFlow(scrollFlow)).success, isTrue);
      expect(input.actions.last.direction, 'up');
      expect(input.actions.last.x, action.x);
      expect(input.actions.last.y, action.y);
      expect(input.actions.last.amount, action.amount);
    },
  );

  test(
    'horizontal points determine direction even with no legacy target',
    () async {
      final scroll = node(DesktopFlowNodeType.scroll, 'scroll')
        ..scrollPath = const ScrollPath(
          startX: 800,
          startY: 400,
          endX: 200,
          endY: 450,
        );
      final scrollFlow = DesktopFlow(
        name: 'horizontal',
        nodes: [node(DesktopFlowNodeType.start, 'start'), scroll],
        edges: [edge('start', 'scroll')],
      );
      expect((await execution.executeFlow(scrollFlow)).success, isTrue);
      expect(input.actions.single.direction, 'left');
      expect(input.actions.single.x, 500);
      expect(input.actions.single.y, 425);
      scroll.scrollPath = scroll.scrollPath!.reversed;
      expect((await execution.executeFlow(scrollFlow)).success, isTrue);
      expect(input.actions.last.direction, 'right');
    },
  );

  test('invalid point selections stop before sending input', () async {
    final scroll = node(DesktopFlowNodeType.scroll, 'scroll');
    final scrollFlow = DesktopFlow(
      name: 'invalid',
      nodes: [node(DesktopFlowNodeType.start, 'start'), scroll],
      edges: [edge('start', 'scroll')],
    );
    for (final path in [
      const ScrollPath(startX: 100, startY: 200, endX: 100, endY: 200),
      const ScrollPath(startX: double.nan, startY: 200, endX: 100, endY: 400),
      const ScrollPath(
        startX: 100,
        startY: 200,
        endX: double.infinity,
        endY: 400,
      ),
    ]) {
      scroll.scrollPath = path;
      expect(
        (await execution.executeFlow(scrollFlow)).errorMessage,
        contains('different, finite points'),
      );
    }
    expect(input.actions, isEmpty);
    expect(browser.calls, isEmpty);
  });

  test('diagonal points use the dominant axis with vertical ties', () {
    expect(
      const ScrollPath(startX: 0, startY: 0, endX: 20, endY: 10).direction,
      'right',
    );
    expect(
      const ScrollPath(startX: 0, startY: 0, endX: -20, endY: 10).direction,
      'left',
    );
    expect(
      const ScrollPath(startX: 0, startY: 0, endX: 10, endY: -20).direction,
      'up',
    );
    expect(
      const ScrollPath(startX: 0, startY: 0, endX: 20, endY: 20).direction,
      'down',
    );
    expect(
      const ScrollPath(startX: 0, startY: 0, endX: -20, endY: -20).direction,
      'up',
    );
  });

  test(
    'legacy scroll units migrate once while new invalid counts stay invalid',
    () {
      final legacy = node(DesktopFlowNodeType.scroll, 'legacy').toJson()
        ..['scrollAmount'] = 600;
      final restored = DesktopFlowNode.fromJson(legacy);
      expect(restored.scrollAmount, 5);
      expect(DesktopFlowNode.fromJson(restored.toJson()).scrollAmount, 5);
      restored.scrollAmount = 50;
      expect(DesktopFlowNode.fromJson(restored.toJson()).scrollAmount, 50);
    },
  );

  test(
    'distance arrows survive save and copy and determine travel on each axis',
    () async {
      final original = node(DesktopFlowNodeType.scroll, 'distance')
        ..scrollMode = 'distance'
        ..scrollDistance =
            17 // Arrow, not this fallback or wheel amount, wins.
        ..scrollAmount = 3
        ..scrollPath = const ScrollPath(
          startX: -600,
          startY: 100,
          endX: -600,
          endY: 1000,
        );
      final scroll = DesktopFlowNode.fromJson(
        jsonDecode(jsonEncode(original.toJson())),
      ).copyWith();
      expect(scroll.scrollMode, 'distance');
      expect(scroll.scrollDistance, 17);
      expect(scroll.configSummary, contains('900px'));
      for (final path in [
        scroll.scrollPath!,
        scroll.scrollPath!.reversed,
        const ScrollPath(startX: -600, startY: 100, endX: 300, endY: 100),
        const ScrollPath(startX: 300, startY: 100, endX: -600, endY: 100),
      ]) {
        scroll.scrollPath = path;
        input.result = {
          'status': 'verified',
          'verified': true,
          'measurement': 'visual_translation',
          'movedPx': {'up', 'left'}.contains(path.direction) ? -900 : 900,
        };
        expect(
          await execution.testScroll(scroll),
          contains('approximately 900.0 screen px'),
        );
        final action = input.actions.last;
        expect(action.scrollDistancePx, 900);
        expect(action.amount, isNull);
        expect(action.direction, path.direction);
        expect(action.x, path.centerX);
        expect(action.y, path.centerY);
      }
    },
  );

  test(
    'distance mode rejects partial and unverified movement even if worker claims success',
    () async {
      final scroll = node(DesktopFlowNodeType.scroll, 'distance')
        ..scrollMode = 'distance'
        ..scrollDistance = 900
        ..target = UITargetSelector.coordinate(500, 500);
      for (final result in [
        // Matching pixels inferred from UIA percent are not an independent
        // measurement, even when the old worker calls them verified.
        {
          'status': 'verified',
          'verified': true,
          'movedPx': 900,
          'measurement': 'uia_percent_estimate',
        },
        {'status': 'verified', 'verified': true, 'movedPx': 30},
        {'status': 'verified', 'verified': true, 'movedPx': -900},
        {'status': 'verified', 'verified': true},
        {'status': 'unverified', 'movedPx': 900},
        {'status': 'boundary', 'verified': false, 'movedPx': 300},
        {'status': 'no_movement', 'verified': false, 'movedPx': 0},
      ]) {
        input.result = result;
        await expectLater(
          execution.testScroll(scroll),
          throwsA(isA<FlowExecutionException>()),
        );
      }
    },
  );

  test(
    'a partial distance follows Failure and skips the success branch',
    () async {
      final scroll = node(DesktopFlowNodeType.scroll, 'distance')
        ..scrollMode = 'distance'
        ..scrollDistance = 900
        ..target = UITargetSelector.coordinate(500, 500);
      input.result = {'status': 'partial', 'verified': false, 'movedPx': 30};
      final result = await execution.executeFlow(
        DesktopFlow(
          name: 'measured failure',
          nodes: [
            node(DesktopFlowNodeType.start, 'start'),
            scroll,
            node(DesktopFlowNodeType.typeText, 'success', text: 'must not run')
              ..target = dom('destination', '#field'),
            node(DesktopFlowNodeType.done, 'failure'),
          ],
          edges: [
            edge('start', 'distance'),
            edge('distance', 'success', 'success'),
            edge('distance', 'failure', 'failure'),
          ],
        ),
      );
      expect(result.success, isTrue, reason: result.errorMessage);
      expect(browser.calls, isEmpty);
      expect(input.actions.length, 1);
    },
  );

  test(
    'small distance tolerance cannot approve zero or opposite movement',
    () async {
      final scroll = node(DesktopFlowNodeType.scroll, 'distance')
        ..scrollMode = 'distance'
        ..scrollDistance = 1
        ..target = UITargetSelector.coordinate(500, 500);
      for (final moved in [0.0, -1.0, 0.1]) {
        input.result = {
          'status': 'verified',
          'verified': true,
          'movedPx': moved,
        };
        await expectLater(
          execution.testScroll(scroll),
          throwsA(isA<FlowExecutionException>()),
        );
        scroll.target = dom('source', '#panel');
        browser.scrollResult = {
          'status': 'verified',
          'verified': true,
          'moved': moved,
        };
        await expectLater(
          execution.testScroll(scroll),
          throwsA(isA<FlowExecutionException>()),
        );
        scroll.target = UITargetSelector.coordinate(500, 500);
      }
    },
  );

  test(
    'browser distance uses CSS pixels and rejects insufficient travel',
    () async {
      final scroll = node(DesktopFlowNodeType.scroll, 'distance')
        ..scrollMode = 'distance'
        ..scrollDistance = 900
        ..scrollDirection = 'left'
        ..scrollPath = const ScrollPath(startX: 0, startY: 0, endX: 50, endY: 0)
        ..target = dom('source', '#panel');
      expect(
        await execution.testScroll(scroll),
        contains('observed 900.0 CSS px'),
      );
      expect(browser.calls.single['distancePx'], 900);
      expect(browser.calls.single['direction'], 'left');
      expect(browser.calls.single.containsKey('amount'), isFalse);
      expect(input.actions, isEmpty);
      browser.scrollResult = {
        'status': 'verified',
        'verified': true,
        'moved': -30,
      };
      await expectLater(
        execution.testScroll(scroll),
        throwsA(isA<FlowExecutionException>()),
      );
    },
  );

  test(
    'legacy saves remain wheel mode and invalid distance sends no input',
    () async {
      final legacy = node(DesktopFlowNodeType.scroll, 'legacy').toJson()
        ..remove('scrollMode');
      expect(DesktopFlowNode.fromJson(legacy).scrollMode, 'wheel');
      final scroll = node(DesktopFlowNodeType.scroll, 'distance')
        ..scrollMode = 'distance'
        ..target = UITargetSelector.coordinate(500, 500);
      for (final value in [0.0, -1.0, double.nan, double.infinity, 100001.0]) {
        scroll.scrollDistance = value;
        await expectLater(
          execution.testScroll(scroll),
          throwsA(isA<FlowExecutionException>()),
        );
      }
      expect(input.actions, isEmpty);
      expect(browser.calls, isEmpty);
    },
  );

  test(
    'importable example runs three fields and Save for each record',
    () async {
      final example = DesktopFlow.fromJson(
        jsonDecode(
          await File(
            'examples/browser-flow/people-to-form.json',
          ).readAsString(),
        ),
      );
      example.findNode('people')!.containerTarget = dom('source', '#people');
      example.findNode('people')!.dataIteratorConfig = example
          .findNode('people')!
          .dataIteratorConfig!
          .copyWith({'delayBetweenMs': 0});
      for (final step in example.nodes) {
        step.settleDelayMs = 0;
        if (step.target != null) {
          step.target = dom('destination', '#${step.id}');
        }
      }
      for (final row in browser.rows) {
        (row['fields'] as Map)['email'] =
            '${row['fields']['first_name']}@example.test';
      }
      final result = await execution.executeFlow(example);
      expect(result.success, isTrue, reason: result.errorMessage);
      expect(browser.calls.where((c) => c['operation'] == 'fill').length, 6);
      expect(browser.calls.where((c) => c['operation'] == 'click').length, 2);
    },
  );

  for (final singleNode in [true, false]) {
    test(
      '${singleNode ? 'Test' : 'Run'} awaits window preparation and locks through restoration',
      () async {
        final scroll = node(DesktopFlowNodeType.scroll, 'scroll')
          ..target = UITargetSelector.coordinate(500, 500);
        final ready = Completer<void>();
        final restored = Completer<void>();
        final events = <String>[];
        execution.registerWindowLifecycle(
          owner: events,
          prepare: () async {
            events.add('preparing');
            await ready.future;
            events.add('ready');
          },
          restore: () async {
            events.add('restoring');
            await restored.future;
            events.add('restored');
          },
        );
        input.onExecute = () async {
          events.add('input');
        };
        final pending = singleNode
            ? execution.testScroll(scroll)
            : execution.executeFlow(
                DesktopFlow(
                  name: 'prepared run',
                  nodes: [node(DesktopFlowNodeType.start, 'start'), scroll],
                  edges: [edge('start', 'scroll')],
                ),
              );
        expect(input.actions, isEmpty);
        expect(events, ['preparing']);
        ready.complete();
        await Future<void>.delayed(Duration.zero);
        expect(events, ['preparing', 'ready', 'input', 'restoring']);
        expect(execution.isRunning, isTrue);
        await expectLater(execution.testScroll(scroll), throwsStateError);
        restored.complete();
        await pending;
        expect(events.last, 'restored');
        expect(execution.isRunning, isFalse);
      },
    );
  }

  test(
    'Stop during preparation sends no input and still restores the window',
    () async {
      final ready = Completer<void>();
      var restored = false;
      execution.registerWindowLifecycle(
        owner: ready,
        prepare: () => ready.future,
        restore: () async {
          restored = true;
        },
      );
      final scroll = node(DesktopFlowNodeType.scroll, 'scroll')
        ..target = UITargetSelector.coordinate(500, 500);
      final pending = expectLater(
        execution.testScroll(scroll),
        throwsStateError,
      );
      execution.stopFlow();
      ready.complete();
      await pending;
      expect(input.actions, isEmpty);
      expect(restored, isTrue);
      expect(bridge.stopCalls, 0);
    },
  );

  test('failed preparation restores without executing the node', () async {
    var restored = false;
    execution.registerWindowLifecycle(
      owner: execution,
      prepare: () async {
        throw StateError('Window could not be prepared');
      },
      restore: () async {
        restored = true;
      },
    );
    final scroll = node(DesktopFlowNodeType.scroll, 'scroll')
      ..target = UITargetSelector.coordinate(500, 500);
    await expectLater(execution.testScroll(scroll), throwsStateError);
    expect(input.actions, isEmpty);
    expect(restored, isTrue);
    expect(execution.isRunning, isFalse);
  });

  test(
    'Stop terminates native scroll before restoring and does not take Failure',
    () async {
      final inputPending = Completer<void>();
      final workerExited = Completer<void>();
      var restored = false;
      input.onExecute = () => inputPending.future;
      bridge.onStop = () {
        inputPending.completeError(StateError('Python agent stopped'));
        return workerExited.future;
      };
      execution.registerWindowLifecycle(
        owner: inputPending,
        prepare: () async {},
        restore: () async {
          restored = true;
        },
      );
      final scroll = node(DesktopFlowNodeType.scroll, 'scroll')
        ..target = UITargetSelector.coordinate(500, 500);
      final pending = execution.executeFlow(
        DesktopFlow(
          name: 'cancel native scroll',
          nodes: [
            node(DesktopFlowNodeType.start, 'start'),
            scroll,
            node(DesktopFlowNodeType.done, 'failure'),
          ],
          edges: [
            edge('start', 'scroll'),
            edge('scroll', 'failure', 'failure'),
          ],
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(input.actions.length, 1);
      execution.stopFlow();
      await Future<void>.delayed(Duration.zero);
      expect(bridge.stopCalls, 1);
      expect(restored, isFalse);
      expect(execution.isRunning, isTrue);
      workerExited.complete();
      final result = await pending;
      expect(result.success, isFalse);
      expect(result.errorMessage, 'Stopped by user');
      expect(restored, isTrue);
      expect(execution.isRunning, isFalse);
    },
  );

  test(
    'custom distance and saved window binding reach the native action',
    () async {
      const binding = <String, dynamic>{'hwnd': 123, 'processId': 456};
      final scroll = node(DesktopFlowNodeType.scroll, 'scroll')
        ..scrollMode = 'distance'
        ..scrollDistanceSource = 'custom'
        ..scrollTargetScope = 'recordedApp'
        ..scrollDistance = 800
        ..scrollPath = const ScrollPath(
          startX: 100,
          startY: 100,
          endX: 100,
          endY: 400,
          targetBinding: binding,
        );
      input.result = {
        'status': 'verified',
        'verified': true,
        'movedPx': 800,
        'measurement': 'visual_translation',
      };
      await execution.testScroll(scroll);
      expect(input.actions.single.scrollDistancePx, 800);
      expect(input.actions.single.scrollTarget, binding);
      expect(input.actions.single.y, 250);
      scroll.scrollTargetScope = 'screen';
      await execution.testScroll(scroll);
      expect(input.actions.last.scrollTarget, isNull);
      expect(input.actions.last.scrollDistancePx, 800);
      expect(input.actions.last.x, 100);
      expect(input.actions.last.y, 250);
    },
  );

  test(
    'recorded-app scope requires a remembered window before sending input',
    () async {
      final scroll = node(DesktopFlowNodeType.scroll, 'scroll')
        ..scrollTargetScope = 'recordedApp'
        ..scrollPath = const ScrollPath(
          startX: 10,
          startY: 10,
          endX: 10,
          endY: 500,
        );
      await expectLater(
        execution.testScroll(scroll),
        throwsA(isA<FlowExecutionException>()),
      );
      expect(input.actions, isEmpty);
    },
  );

  test(
    'native rounding requires bounded independently measured calibration',
    () async {
      final scroll = node(DesktopFlowNodeType.scroll, 'scroll')
        ..scrollMode = 'distance'
        ..scrollDistance = 800
        ..target = UITargetSelector.coordinate(500, 500);
      input.result = {
        'status': 'verified',
        'verified': true,
        'movedPx': 845,
        'measurement': 'visual_translation',
        'calibratedStepPx': 100,
      };
      expect(await execution.testScroll(scroll), contains('rounding ±50.0'));
      for (final fields in [
        {'movedPx': 900, 'calibratedStepPx': 100000, 'tolerancePx': 10000},
        {'movedPx': 845, 'calibratedStepPx': double.infinity},
        {'movedPx': 845, 'calibratedStepPx': -100},
        {'movedPx': 845, 'measurement': 'uia_percent_estimate'},
      ]) {
        final valid = Map<String, dynamic>.from(input.result);
        input.result = {...valid, ...fields};
        await expectLater(
          execution.testScroll(scroll),
          throwsA(isA<FlowExecutionException>()),
        );
        input.result = valid;
      }
      scroll.target = dom('source', '#panel');
      browser.scrollResult = {
        'status': 'verified',
        'verified': true,
        'moved': 845,
        'calibratedStepPx': 100,
        'tolerancePx': 1000,
      };
      await expectLater(
        execution.testScroll(scroll),
        throwsA(isA<FlowExecutionException>()),
      );
    },
  );
}
