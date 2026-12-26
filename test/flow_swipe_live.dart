// Opt-in only. Open swipe_receiver.html in full-screen Chrome on the primary
// monitor first and supply its suggested start coordinates via dart-define.
import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:autonion_cross_device/core/services/logging_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/models/desktop_flow_models.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/accessibility_tree_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/flow_execution_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/secure_credential_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/python_bridge_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/input_simulation_service.dart';
import 'flow_builder_execution_test.dart' show RecordingBrowser, node, edge;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('live Swipe against local Chrome receiver', () async {
    const x = int.fromEnvironment('X'), y = int.fromEnvironment('Y');
    const mode = String.fromEnvironment('MODE');
    const cancel = bool.fromEnvironment('CANCEL');
    const horizontal = bool.fromEnvironment('HORIZONTAL');
    expect(x, greaterThan(300));
    expect(y, greaterThan(300));
    expect(['drag', 'touch', 'wheel'], contains(mode));
    final log = LoggingService();
    final python =
        '${Platform.environment["APPDATA"]}/Autonion/autonion_cross_device/autonion_venv/Scripts/python.exe';
    final bridge = PythonBridgeService(
      log: log,
      processFactory: () =>
          Process.start(python, ['-B', 'python/desktop_agent.py']),
    );
    addTearDown(bridge.stop);
    final engine = FlowExecutionService(
      log: log,
      bridge: bridge,
      input: InputSimulationService(log: log, bridge: bridge),
      a11y: AccessibilityTreeService(log: log, bridge: bridge),
      credentials: SecureCredentialService(log: log),
      browser: RecordingBrowser(),
    );
    final swipe = node(DesktopFlowNodeType.swipe, 'swipe')
      ..swipeExecution = const String.fromEnvironment(
        'ROUTE',
        defaultValue: 'native',
      )
      ..swipeMode = mode
      ..swipeDuration = cancel ? 4000 : 350
      ..swipeStartX = x
      ..swipeStartY = y
      ..swipeEndX = mode == 'drag'
          ? x + 300
          : horizontal
          ? x - 240
          : x
      ..swipeEndY = mode == 'drag' || horizontal ? y : y - 240;
    final flow = DesktopFlow(
      name: 'Chrome Swipe Lab',
      nodes: [
        node(DesktopFlowNodeType.start, 'start'),
        swipe,
        node(DesktopFlowNodeType.done, 'done'),
      ],
      edges: [edge('start', 'swipe'), edge('swipe', 'done', 'success')],
    );
    final foreground = await bridge.sendCommand('get_foreground_hwnd');
    expect(
      foreground['title'],
      startsWith('Autonion Swipe Lab - Google Chrome'),
    );
    final watch = Stopwatch()..start();
    final timer = cancel
        ? Timer(const Duration(milliseconds: 350), engine.stopFlow)
        : null;
    final result = await engine.executeFlow(flow);
    timer?.cancel();
    expect(result.success, !cancel, reason: result.errorMessage);
    if (cancel) {
      expect(result.errorMessage, 'Stopped by user');
      expect(watch.elapsedMilliseconds, lessThan(1100));
    }
  });
}
