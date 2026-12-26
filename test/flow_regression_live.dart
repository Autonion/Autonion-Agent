// Opt in with the local flow_regression_receiver.html open in full-screen
// Chrome. Pass X and Y in physical screen pixels inside the blank input.
import 'dart:async';
import 'dart:io';
import 'package:autonion_cross_device/features/desktop_automation/services/flow_storage_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:autonion_cross_device/core/services/logging_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/models/desktop_flow_models.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/accessibility_tree_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/flow_execution_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/secure_credential_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/python_bridge_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/input_simulation_service.dart';
import 'flow_builder_execution_test.dart' show node, edge;

import 'flow_regression_test.dart' show keyNode, graph, condition;
import 'package:autonion_cross_device/features/desktop_automation/models/desktop_action.dart';

class ReceiverInput extends InputSimulationService {
  final PythonBridgeService agent;
  ReceiverInput(LoggingService log, this.agent)
    : super(log: log, bridge: agent);
  void Function()? stop;
  @override
  Future<Map<String, dynamic>> execute(DesktopAction action) async {
    final win = await agent.sendCommand('get_foreground_hwnd');
    if (win['title'] != 'Autonion Flow Regression Lab - Google Chrome') {
      throw StateError('Local receiver must be active');
    }
    final result = await super.execute(action);
    if (action.type == 'click' && stop != null) {
      Timer(const Duration(milliseconds: 12), stop!);
    }
    return result;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('real Chrome branch sequence, Repeat, and cancellation', () async {
    const x = int.fromEnvironment('X'), y = int.fromEnvironment('Y');
    expect(x, greaterThan(0));
    expect(y, greaterThan(0));
    final log = LoggingService();
    final python =
        '${Platform.environment["APPDATA"]}/Autonion/autonion_cross_device/autonion_venv/Scripts/python.exe';
    final bridge = PythonBridgeService(
      log: log,
      processFactory: () =>
          Process.start(python, ['-B', 'python/desktop_agent.py']),
    );
    addTearDown(bridge.stop);
    final input = ReceiverInput(log, bridge);
    final engine = FlowExecutionService(
      log: log,
      bridge: bridge,
      input: input,
      a11y: AccessibilityTreeService(log: log, bridge: bridge),
      credentials: SecureCredentialService(log: log),
    );

    Future<void> check(DesktopFlow f, [String? failure]) async {
      final r = await engine.executeFlow(f);
      if (failure == null) {
        expect(r.success, true, reason: r.errorMessage);
      } else {
        expect(r.errorMessage, contains(failure));
      }
    }

    await check(
      graph(
        [
          keyNode('s1')..keyboardConfig = const KeyboardNodeConfig(keys: ['s']),
          keyNode('x'),
        ],
        [edge('s1', 'x', 'failure')],
      ),
    );
    await check(
      graph([condition(true), keyNode('x')], [edge('if', 'x', 'false')]),
      'no true branch',
    );
    await check(
      graph(
        [condition(true), keyNode('t'), keyNode('x')],
        [edge('if', 'x', 'false'), edge('if', 't', 'true')],
      ),
    );
    await check(
      graph(
        [
          node(DesktopFlowNodeType.repeat, 'loop')..repeatCount = 3,
          keyNode('a'),
          keyNode('b'),
          keyNode('c'),
          keyNode('x'),
        ],
        [
          edge('loop', 'x', 'failure'),
          edge('loop', 'c', 'done'),
          edge('loop', 'a', 'body'),
          edge('a', 'b'),
          edge('b', 'loop'),
        ],
      ),
    );
    await check(
      graph(
        [
          node(DesktopFlowNodeType.repeat, 'loop'),
          node(DesktopFlowNodeType.keyboard, 'bad'),
          keyNode('r'),
          keyNode('x'),
        ],
        [
          edge('loop', 'r', 'failure'),
          edge('loop', 'x', 'done'),
          edge('loop', 'bad', 'body'),
        ],
      ),
    );
    await check(
      graph([node(DesktopFlowNodeType.dataIterator, 'i'), keyNode('x')], []),
      'Body',
    );
    final root = await Directory.systemTemp.createTemp('autonion_live_flow_');
    addTearDown(() => root.delete(recursive: true));
    final storage = FlowStorageService(log: log, root: root);
    final png = await File(
      'assets/icons/tray_icon.png',
    ).copy('${root.path}/before.png');
    final visual = graph(
      [
        node(DesktopFlowNodeType.visualTrigger, 'image')
          ..templateImagePath = png.path
          ..visualAction = 'assert_exists'
          ..matchThreshold = .9,
        keyNode('v'),
      ],
      [edge('image', 'v', 'success')],
    );
    await storage.saveFlow(visual);
    final exported = '${root.path}/portable.json';
    expect(await storage.exportFlowToFile(visual.id, exported), true);
    await png.delete();
    final restored = await storage.importFlowFromFile(exported);
    expect(restored, isNotNull);
    await check(restored!);
    input.stop = engine.stopFlow;
    for (final kind in [
      DesktopFlowNodeType.typeText,
      DesktopFlowNodeType.doubleClick,
    ]) {
      await check(
        graph(
          [
            node(kind, 'test', text: 'unexpected')
              ..target = UITargetSelector.coordinate(x.toDouble(), y.toDouble())
              ..autoDetectInput = false
              ..postAction = 'enter',
            keyNode('x'),
          ],
          [edge('test', 'x', 'failure')],
        ),
        'Stopped by user',
      );
    }
    // Chrome should report "stabababcrv", two clicks, zero edits and zero Enter events.
  });
}
