import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:autonion_cross_device/core/services/logging_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/models/desktop_flow_models.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/accessibility_tree_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/flow_execution_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/secure_credential_service.dart';
import 'flow_builder_execution_test.dart'
    show RecordingBridge, RecordingBrowser, RecordingInput, node, edge;

class SwipeBrowser extends RecordingBrowser {
  @override
  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> target, [
    Map<String, dynamic> parameters = const {},
  ]) async {
    calls.add({'operation': operation, ...parameters});
    if (target['browserId'] == 'offline') throw StateError('disconnected');
    return {'id': parameters['id'], 'status': 'dispatched'};
  }
}

void main() {
  late SwipeBrowser browser;
  TestWidgetsFlutterBinding.ensureInitialized();
  late RecordingInput input;
  late FlowExecutionService engine;
  late DesktopFlowNode swipe;
  late DesktopFlow flow;
  setUp(() {
    final log = LoggingService();
    final bridge = RecordingBridge(log);
    input = RecordingInput(bridge);
    engine = FlowExecutionService(
      input: input,
      log: log,
      bridge: bridge,
      a11y: AccessibilityTreeService(log: log, bridge: bridge),
      credentials: SecureCredentialService(log: log),
      browser: browser = SwipeBrowser(),
    );
    swipe = node(DesktopFlowNodeType.swipe, 'swipe');
    flow = DesktopFlow(
      name: 'Swipe',
      nodes: [
        node(DesktopFlowNodeType.start, 'start'),
        swipe,
        node(DesktopFlowNodeType.done, 'done'),
      ],
      edges: [edge('start', 'swipe'), edge('swipe', 'done', 'success')],
    );
  });
  Future<bool> run() async => (await engine.executeFlow(
    DesktopFlow.fromJson(jsonDecode(jsonEncode(flow.toJson()))),
  )).success;
  for (final d in {
    'left': [-75, 0],
    'right': [75, 0],
    'up': [0, -75],
    'down': [0, 75],
  }.entries) {
    test('round trip ${d.key}', () async {
      swipe
        ..swipeStartX = 300
        ..swipeStartY = 200
        ..swipeDirection = d.key
        ..swipeDistance = 75;
      expect(await run(), isTrue);
      final a = input.actions.single;
      expect(
        [a.type, a.coordinateSpace, a.x, a.y, a.endX, a.endY, a.durationMs],
        [
          'drag',
          'screen',
          300,
          200,
          300 + d.value.first,
          200 + d.value.last,
          350,
        ],
      );
    });
  }
  test('picked diagonal across monitors overrides direction', () async {
    swipe
      ..swipeStartX = -200
      ..swipeStartY = 0
      ..swipeEndX = 150
      ..swipeEndY = 250
      ..swipeDuration = 800
      ..swipeDirection = 'left';
    expect(await run(), isTrue);
    final a = input.actions.single;
    expect([a.x, a.y, a.endX, a.endY, a.durationMs], [-200, 0, 150, 250, 800]);
  });
  for (final mode in ['drag', 'touch', 'wheel']) {
    test('manual $mode delegates centering to desktop', () async {
      swipe.swipeMode = mode;
      expect(await run(), isTrue);
      final a = input.actions.single;
      expect(
        [a.x, a.y, a.direction, a.amount, a.type],
        [null, null, 'down', 300, mode == 'drag' ? 'drag' : '${mode}_swipe'],
      );
      expect(Directory(a.swipePermit!).existsSync(), isFalse);
    });
  }
  for (final invalid in <String, void Function()>{
    'zero distance': () => swipe.swipeDistance = 0,
    'negative distance': () => swipe.swipeDistance = -100,
    'missing end Y': () => swipe.swipeEndX = 100,
    'missing start X': () => swipe.swipeStartY = 0,
    'unknown direction': () => swipe.swipeDirection = 'invalid',
    'duration too short': () => swipe.swipeDuration = 99,
    'duration too long': () => swipe.swipeDuration = 5001,
    'same point': () {
      swipe
        ..swipeStartX = 0
        ..swipeStartY = 0
        ..swipeEndX = 0
        ..swipeEndY = 0;
    },
  }.entries) {
    test('reject ${invalid.key} before input', () async {
      invalid.value();
      expect(await run(), isFalse);
      expect(input.actions, isEmpty);
    });
  }
  test('Stop waits for pending drag and suppresses next action', () async {
    flow.nodes.add(node(DesktopFlowNodeType.swipe, 'next'));
    flow.edges
      ..removeLast()
      ..add(edge('swipe', 'next'));
    final started = Completer<void>(), released = Completer<void>();
    input.onExecute = () {
      started.complete();
      return released.future;
    };
    final result = run();
    await started.future;
    final permit = Directory(input.actions.single.swipePermit!);
    expect(permit.existsSync(), isTrue);
    engine.stopFlow();
    expect(permit.existsSync(), isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(engine.isRunning, isTrue);
    released.complete();
    expect(await result, isFalse);
    expect(input.actions, hasLength(1));
  });
  for (final route in ['auto', 'browser', 'native']) {
    for (final mode in ['drag', 'wheel', 'touch']) {
      test('$route / $mode selects exactly one backend', () async {
        swipe
          ..swipeExecution = route
          ..swipeMode = mode
          ..swipeDistance = 125
          ..swipeDirection = 'left'
          ..swipeStartX = 200
          ..swipeStartY = 100
          ..swipeEndX = 80
          ..swipeEndY = 50
          ..target = const UITargetSelector(
            mode: UITargetMode.browserDom,
            browser: {'browserId': 'chrome', 'selector': '#item'},
          );
        expect(await run(), isTrue);
        if (route == 'native') {
          expect(input.actions.single.endX, 80);
          expect(browser.calls, isEmpty);
        } else {
          expect(input.actions, isEmpty);
          expect(browser.calls.single, containsPair('mode', mode));
          expect(browser.calls.single['distancePx'], 125);
          expect(browser.calls.single['direction'], 'left');
        }
      });
    }
  }
  test(
    'missing and offline browser targets never send desktop input',
    () async {
      swipe.swipeExecution = 'browser';
      expect(await run(), isFalse);
      swipe
        ..swipeExecution = 'auto'
        ..target = const UITargetSelector(
          mode: UITargetMode.browserDom,
          browser: {'browserId': 'offline', 'selector': 'main'},
        );
      expect(await run(), isFalse);
      expect(input.actions, isEmpty);
    },
  );
  test('input exception fails flow', () async {
    input.onExecute = () async => throw StateError('outside desktop');
    expect(await run(), isFalse);
  });
}
