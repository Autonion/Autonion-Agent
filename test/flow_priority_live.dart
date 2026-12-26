import 'dart:convert';
import 'dart:io';

import 'package:autonion_cross_device/core/di/service_locator.dart';
import 'package:autonion_cross_device/core/services/logging_service.dart';
import 'package:autonion_cross_device/features/connection/providers/connection_provider.dart';
import 'package:autonion_cross_device/features/connection/services/device_info_service.dart';
import 'package:autonion_cross_device/features/connection/services/paired_device_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/models/desktop_action.dart';
import 'package:autonion_cross_device/features/desktop_automation/models/desktop_flow_models.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/accessibility_tree_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/flow_execution_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/flow_storage_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/input_simulation_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/python_bridge_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/secure_credential_service.dart';
import 'package:autonion_cross_device/features/triggers/services/trigger_rule_service.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'flow_builder_execution_test.dart' show node, edge;
import 'flow_priority_test.dart' show MockSocket;
import 'flow_regression_test.dart' show graph, keyNode;
import 'connection_recovery_test.dart'
    show QuietBrowser, QuietClipboard, DelayedDiscovery;

// Opt in by opening only the printed loopback address in a foreground Chrome tab.
// The actual native driver may type into this local receiver. Close other test labs.
class LabInput extends InputSimulationService {
  LabInput(this.agent, this.ready, LoggingService log)
    : super(log: log, bridge: agent);
  final PythonBridgeService agent;
  final bool Function() ready;
  final actions = <DesktopAction>[];
  @override
  Future<Map<String, dynamic>> execute(DesktopAction action) async {
    final win = await agent.sendCommand('get_foreground_hwnd');
    if (win['title'] != 'Autonion Priority Lab - Google Chrome' || !ready()) {
      throw StateError('Local Chrome receiver must be active');
    }
    actions.add(action);
    return super.execute(action);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'priority fixes with a live Chrome receiver',
    () async {
      final page = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => page.close(force: true));
      final url = 'http://127.0.0.1:${page.port}';
      final log = LoggingService();
      final root = await Directory.systemTemp.createTemp('flow_priority_live_');
      addTearDown(() => root.delete(recursive: true));
      final storage = FlowStorageService(log: log, root: root);
      final python =
          '${Platform.environment["APPDATA"]}/Autonion/autonion_cross_device/autonion_venv/Scripts/python.exe';
      final bridge = PythonBridgeService(
        log: log,
        processFactory: () =>
            Process.start(python, ['-B', 'python/desktop_agent.py']),
      );
      addTearDown(bridge.stop);
      var report = <String, dynamic>{};
      final input = LabInput(bridge, () => report['active'] == true, log);
      final engine = FlowExecutionService(
        log: log,
        bridge: bridge,
        input: input,
        a11y: AccessibilityTreeService(log: log, bridge: bridge),
        credentials: SecureCredentialService(log: log),
      );
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final info = DeviceInfoService(),
          ws = MockSocket(),
          rules = TriggerRuleService();
      final discovery = DelayedDiscovery(info)..gate.complete();
      final paired = PairedDeviceService(
        log: log,
        syncTrust: (_) async => true,
      );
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
      getIt.registerSingleton<FlowExecutionService>(engine);
      getIt.registerSingleton<FlowStorageService>(storage);
      await conn.startServices();
      addTearDown(() async {
        engine.stopFlow();
        await conn.stopServices();
        await ws.queue.close();
        await getIt.reset();
        paired.dispose();
        rules.dispose();
        ws.dispose();
      });
      final checks = <String>[];
      var running = false, finished = false;
      void pass(String s) {
        checks.add(s);
        stdout.writeln('LAB $s');
      }

      Future<void> waitFor(
        bool Function() ok,
        String description, {
        int seconds = 8,
      }) async {
        final end = DateTime.now().add(Duration(seconds: seconds));
        while (!ok()) {
          if (DateTime.now().isAfter(end)) {
            fail('$description timed out. Receiver $report');
          }
          await Future<void>.delayed(const Duration(milliseconds: 60));
        }
      }

      const marker = 'assets/icons/tray_icon.png';
      page.listen((req) async {
        final response = req.response;
        response.headers.set('Cache-Control', 'no-store');
        if (req.method == 'GET' && req.uri.path == '/') {
          response.headers.contentType = ContentType.html;
          response.write(
            await File('test/flow_priority_receiver.html').readAsString(),
          );
        } else if (req.uri.path == '/marker') {
          response.headers.contentType = ContentType('image', 'png');
          response.add(await File(marker).readAsBytes());
        } else if (req.uri.path == '/flow-browser.js') {
          response.headers.contentType = ContentType(
            'application',
            'javascript',
          );
          response.add(
            await File(
              '../Autonion-Extension/utils/flow-browser.js',
            ).readAsBytes(),
          );
        } else if (req.method == 'POST' && req.headers.value('origin') == url) {
          if (req.uri.path == '/report') {
            report = jsonDecode(await utf8.decoder.bind(req).join());
            response.headers.contentType = ContentType.json;
            response.write(
              jsonEncode({
                'message': checks.join('\n'),
                'running': running,
                'finished': finished,
              }),
            );
          } else if (req.uri.path == '/stop' && running) {
            running = false;
            ws.emit(
              'stop_flow',
              engine.currentFlowId!,
              'stop',
              runId: engine.currentRunId,
            );
          }
        } else {
          response.statusCode = 404;
        }
        await response.close();
      });
      stdout.writeln('OPEN $url/');
      await waitFor(
        () => report['active'] == true && report['focused'] == true,
        'Open receiver',
        seconds: 200,
      );
      expect(report['dom'], true);
      pass('09  Hidden columns and DOM append passed');
      Future<void> check(DesktopFlow flow, [String? error]) async {
        final r = await engine.executeFlow(flow);
        if (error == null) {
          expect(r.success, true, reason: r.errorMessage);
        } else {
          expect(r.success, false);
          expect(r.errorMessage, contains(error));
        }
      }

      final bad = node(DesktopFlowNodeType.typeText, 't', text: 'wrong')
        ..target = UITargetSelector.fromAttributes(name: 'Never click')
        ..postAction = 'enter';
      await check(graph([bad], []), 'editable');
      await check(
        graph([
          node(DesktopFlowNodeType.click, 'c')
            ..target = const UITargetSelector(mode: UITargetMode.uiaAttribute),
        ], []),
        'attributes',
      );
      await check(
        graph([keyNode('x'), keyNode('y')], [edge('x', 'y'), edge('y', 'x')]),
        'Cycle',
      );
      expect(input.actions, isEmpty);
      pass('01  02  04  Unsafe targets and circular wires blocked');
      final imported = File('${root.path}/unknown.json');
      await imported.writeAsString(
        jsonEncode(
          graph([keyNode('a')], []).toJson(),
        ).replaceFirst('"nodeType":"keyboard"', '"nodeType":"unknown"'),
      );
      expect(await storage.importFlowFromFile(imported.path), isNull);
      pass('11  Unknown node rejected');
      final saved = (await storage.createFlowFromActionHistory('lab', [
        {
          'action': {
            'type': 'hotkey',
            'keys': ['x'],
          },
          'result': {'status': 'failed'},
        },
        {
          'action': {'type': 'type', 'text': '-ok', 'replace': false},
          'result': {'status': 'executed'},
        },
      ]))!;
      await check((await storage.loadFlow(saved.id))!);
      await waitFor(() => report['text'] == 'seed-ok', 'Preserve prefix');
      expect(input.actions.length, 1);
      expect(report['focused'], false);
      pass('03  10  Appended to seed and skipped failed key');
      final field = node(
        DesktopFlowNodeType.typeText,
        'verified',
        text: 'good',
      )..target = UITargetSelector.fromAttributes(name: 'Autonion sample text');
      await check(graph([field], []));
      await waitFor(() => report['text'] == 'good', 'Auto Type Text');
      expect(input.actions.map((a) => a.type), ['type', 'click', 'type']);
      pass('01  Reacquired field focus before replacement');
      await check(
        graph([
          node(DesktopFlowNodeType.visualTrigger, 'marker')
            ..templateImagePath = marker
            ..matchThreshold = .90
            ..visualAction = 'assert_exists',
        ], []),
      );
      pass('06  Visual template matched on desktop');
      DesktopFlowNode repeat(String id) =>
          node(DesktopFlowNodeType.repeat, id)..repeatCount = 2;
      await check(
        graph(
          [repeat('outer'), repeat('inner'), keyNode('a'), keyNode('c')],
          [
            edge('outer', 'inner', 'body'),
            edge('inner', 'a', 'body'),
            edge('a', 'c'),
            edge('outer', 'c', 'done'),
          ],
        ),
      );
      await waitFor(() => report['text'] == 'goodaaaac', 'Outer Done once');
      final draft = graph([keyNode('e'), keyNode('f')], [edge('e', 'f')]);
      final snap = await engine.executeFlow(
        draft,
        onProgress: (p) {
          if (p.status == 'started') draft.nodes.removeLast();
        },
      );
      expect(snap.success, true);
      await waitFor(() => report['text'] == 'goodaaaacef', 'Draft isolation');
      pass('05  07  Outer Done ran once and edits stayed separate');
      final continuous = graph(
        [
          repeat('r')..repeatUntilStopped = true,
          keyNode('k')..settleDelayMs = 300,
          keyNode('d'),
          keyNode('x'),
        ],
        [
          edge('r', 'k', 'body'),
          edge('k', 'r'),
          edge('r', 'd', 'done'),
          edge('r', 'x', 'failure'),
        ],
      );
      final run = engine.executeFlow(continuous);
      await waitFor(() => report['loops'] >= 2, 'Continuous loop');
      ws.emit('stop_flow', 'unrelated', 'other');
      await waitFor(() => ws.forTxn('other').isNotEmpty, 'Wrong flow request');
      expect(ws.forTxn('other').single['status'], 'failed');
      await waitFor(() => report['loops'] >= 4, 'Kept running');
      pass('08  Wrong Stop ignored. Press Stop to end Repeat.');
      running = true;
      final result = await run.timeout(
        const Duration(minutes: 2),
        onTimeout: () {
          engine.stopFlow();
          throw StateError('Stop not clicked');
        },
      );
      expect(result.errorMessage, contains('Stopped'));
      expect(ws.forTxn('stop').single['status'], 'stopped');
      final stopped = input.actions.length;
      await Future<void>.delayed(const Duration(milliseconds: 750));
      expect(input.actions.length, stopped);
      expect(report['text'], 'goodaaaacef');
      expect(report['wrong'], 0);
      expect(report['enters'], 0);
      pass(
        '04  08  Stopped after ${report['loops']} passes. All checks passed.',
      );
      finished = true;
      stdout.writeln('LAB FINAL $report');
      await Future<void>.delayed(const Duration(seconds: 1));
    },
    timeout: const Timeout(Duration(minutes: 7)),
  );
}
