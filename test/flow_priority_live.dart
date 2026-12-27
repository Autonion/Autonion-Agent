import 'dart:convert';
import 'package:autonion_cross_device/features/desktop_automation/services/flow_trigger_service.dart';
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
    if (action.type == 'key_up') {
      actions.add(action);
      return super.execute(action);
    }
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
      var running = false, finished = false, beacon = false;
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
                'beacon': beacon,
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
      final extra = report['extras'];
      expect(extra['guarded'], true);
      expect(extra['double'], true);
      expect(extra['states'], ['true', 'false']);
      expect(extra['lines'], ['First Last', 'New York']);
      pass(
        '61 63 67 68 Stale row and second click blocked, checkbox states and lines retained',
      );
      expect(extra['constrained'], true);
      expect(extra['focusAppend'], true);
      expect(extra['richAppend'], true);
      expect(extra['tableSpans'], ['10', '15', '25']);
      expect(extra['sparse'], '10');
      pass(
        '49 50 51 52 Protected controls, focus changes, rich text, merged tables and sparse grids passed',
      );
      expect(extra['rows'], 1);
      expect(extra['columns'], 'Ada Lovelace');
      expect(extra['records'], 'ABC');
      expect(extra['blocked'], true);
      expect(extra['moved'], closeTo(-50, 1));
      expect(extra['readonly'], true);
      expect(extra['ambiguous'], true);
      expect(extra['selected'], ['A', 'B', 'Cextra']);
      expect(extra['wrapped'], [
        ['Solo', 'Item'],
      ]);
      expect(extra['visible'], ['shown']);
      pass(
        '38 39 42 43 Read-only, explicit rows, wrappers and hidden cells passed',
      );
      pass('DOM tables, lists, disabled fields and reverse scroll passed');
      Future<void> check(DesktopFlow flow, [String? error]) async {
        final r = await engine.executeFlow(flow);
        if (error == null) {
          expect(r.success, true, reason: r.errorMessage);
        } else {
          expect(r.success, false);
          expect(r.errorMessage, contains(error));
        }
      }

      final flat = File('${root.path}/solid.png');
      await flat.writeAsBytes(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAoAAAAKCAIAAAACUFjqAAAAJ0lEQVQYGXXBAQEAAAABIP6PzgJV5CvyFfmKfEW+Il+Rr8hX5CvyDbQ9He1IP/R9AAAAAElFTkSuQmCC',
        ),
      );
      final image = node(DesktopFlowNodeType.visualTrigger, 'a')
        ..templateImagePath = flat.path
        ..visualAction = 'assert_exists'
        ..matchThreshold = .99;
      await check(graph([image], []), 'contrast');
      image.matchThreshold = -1;
      await check(graph([keyNode('v'), image], [edge('v', 'a')]), 'threshold');
      final blank = node(DesktopFlowNodeType.typeText, 'a', text: '')
        ..autoDetectInput = false
        ..postAction = 'enter';
      await check(graph([keyNode('v'), blank], [edge('v', 'a')]), 'Enter text');
      final missing = node(DesktopFlowNodeType.conditional, 'cond')
        ..target = UITargetSelector.fromAttributes(name: 'Never click');
      await check(
        graph(
          [keyNode('v'), missing, keyNode('a')],
          [edge('v', 'cond'), edge('cond', 'a', 'false')],
        ),
        'no true branch',
      );
      pass(
        '59 60 62 65 Flat templates, threshold errors, blank submissions and missing branches blocked',
      );
      final keyboardFile = File('${root.path}/keyboard.json');
      final keyboard = graph([keyNode('p')], []).toJson();
      final config = keyboard['nodes'][1]['keyboardConfig'] as Map;
      config['action'] = 'future_key_action';
      await keyboardFile.writeAsString(jsonEncode(keyboard));
      String? importError;
      expect(
        await storage.importFlowFromFile(
          keyboardFile.path,
          onError: (message) => importError = message,
        ),
        isNull,
      );
      expect(importError, contains('Unsupported keyboard action'));
      final target = UITargetSelector.fromAttributes(name: 'Never click');
      final cases = <DesktopFlowNode, String>{
        node(DesktopFlowNodeType.conditional, 'rule')
              ..target = target
              ..conditionOperator = 'future':
            'Unsupported condition',
        node(DesktopFlowNodeType.conditional, 'rule')
              ..target = target
              ..conditionOperator = 'name_contains'
              ..conditionValue = ' ':
            'nonempty comparison',
        node(DesktopFlowNodeType.uiDetect, 'rule')
              ..target = target
              ..detectAction = 'future':
            'Unsupported UI Detect',
        node(DesktopFlowNodeType.delay, 'rule')..delayMs = -1000: 'Delay must',
      };
      for (final entry in cases.entries) {
        final f = graph(
          [keyNode('v'), entry.key, keyNode('a'), keyNode('b')],
          [
            edge('v', 'rule'),
            edge('rule', 'a', 'success'),
            edge('rule', 'b', 'failure'),
          ],
        );
        await check(f, entry.value);
      }
      for (final bad in [
        node(DesktopFlowNodeType.click, 'bad')
          ..target = UITargetSelector.region(100, 200, 100, 0),
        node(DesktopFlowNodeType.typeText, 'bad', text: 'bad')
          ..postAction = 'delete',
        node(DesktopFlowNodeType.uiDetect, 'bad')
          ..detectAction = 'count'
          ..target = UITargetSelector.fromStableId(' '),
      ]) {
        await check(
          graph([keyNode('v'), bad], [edge('v', 'bad')]),
          bad.configurationError!,
        );
      }
      final badFile = File('${root.path}/invalid.json');
      for (final field in ['mode', 'itemMode', 'direction']) {
        final selector = field == 'mode';
        final data = graph([
          node(
            selector
                ? DesktopFlowNodeType.click
                : DesktopFlowNodeType.dataIterator,
            'bad',
          ),
        ], []).toJson();
        data['nodes'][1][selector ? 'target' : 'dataIteratorConfig'] = {
          field: 'custom',
          'x': 12,
          'y': 14,
        };
        await badFile.writeAsString(jsonEncode(data));
        expect(await storage.importFlowFromFile(badFile.path), isNull);
      }
      await check(
        graph(
          [
            keyNode('v'),
            node(DesktopFlowNodeType.conditional, 'if')..target = target,
            keyNode('a'),
            keyNode('b'),
          ],
          [
            edge('v', 'if'),
            edge('if', 'a', 'true'),
            edge('if', 'b', 'success'),
          ],
        ),
        'Multiple connections',
      );
      await check(
        graph(
          [
            keyNode('v'),
            node(DesktopFlowNodeType.repeat, 'A'),
            node(DesktopFlowNodeType.repeat, 'B'),
          ],
          [edge('v', 'A'), edge('A', 'B', 'body'), edge('B', 'A', 'body')],
        ),
        'Recursive Repeat',
      );
      final recorded = (await storage.createFlowFromActionHistory(
        'Targeted typing',
        [
          {
            'action': {
              'type': 'hotkey',
              'keys': ['win'],
            },
          },
          {
            'action': {
              'type': 'type',
              'targetName': 'Autonion sample text',
              'text': 'Example',
            },
          },
          {
            'action': {
              'type': 'hotkey',
              'keys': ['enter'],
            },
          },
        ],
      ))!;
      expect(recorded.nodes[2].target!.name, 'Autonion sample text');
      expect(recorded.nodes[2].postAction, 'enter');
      expect(
        recorded.nodes.any((n) => n.nodeType == DesktopFlowNodeType.launchApp),
        false,
      );
      expect(input.actions, isEmpty);
      pass(
        '44 45 46 47 48 54 55 57 Invalid settings, wires and recursion stopped before input, recorded field retained',
      );
      expect(report['text'], 'seed');
      expect(report['edits'], 0);
      expect(report['validPress'], 0);
      pass('35 36 37 40 41 Invalid imports and rules blocked before input');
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
      // A valid old keyboard node can still use the original Press default.
      config.remove('action');
      await keyboardFile.writeAsString(jsonEncode(keyboard));
      final legacy = (await storage.importFlowFromFile(keyboardFile.path))!;
      await check(legacy);
      await waitFor(() => report['validPress'] == 1, 'Legacy Press');
      final validRule = node(DesktopFlowNodeType.conditional, 'condition')
        ..target = target
        ..conditionOperator = 'name_contains'
        ..conditionValue = ' NEVER ';
      await check(
        graph(
          [
            validRule,
            node(DesktopFlowNodeType.delay, 'delay')..delayMs = 0,
            keyNode('p'),
            keyNode('x'),
          ],
          [
            edge('condition', 'delay', 'true'),
            edge('condition', 'x', 'false'),
            edge('delay', 'p'),
          ],
        ),
      );
      await waitFor(
        () => report['validPress'] == 2,
        'Condition and zero delay',
      );
      expect(report['text'], 'goodaaaacef');
      pass('Legacy Press, matching condition and zero delay passed');
      final detect = node(DesktopFlowNodeType.uiDetect, 'detect')
        ..target = UITargetSelector.fromAttributes(name: 'Never click')
        ..detectAction = 'count'
        ..detectOutputKey = 'hits';
      final write = node(
        DesktopFlowNodeType.typeText,
        'write',
        text: '{{hits}}',
      )..target = UITargetSelector.fromAttributes(name: 'Autonion sample text');
      await check(graph([detect, write], [edge('detect', 'write')]));
      await waitFor(() => report['text'] == '1', 'Detect count');
      detect.detectAction = 'extract_text';
      await check(graph([detect, write], [edge('detect', 'write')]));
      await waitFor(() => report['text'] == 'Never click', 'Detect text');
      detect.target = UITargetSelector.fromAttributes(
        name: 'Disabled fixture button',
      );
      detect.detectAction = 'count';
      await check(graph([detect, write], [edge('detect', 'write')]));
      await waitFor(() => report['text'] == '1', 'Count disabled button');
      detect.detectAction = 'extract_text';
      await check(graph([detect, write], [edge('detect', 'write')]));
      await waitFor(
        () => report['text'] == 'Disabled fixture button',
        'Read disabled button',
      );
      detect.detectAction = 'wait_until_visible';
      await check(graph([detect], []));
      pass('56 Count, read and wait found a visible disabled button');
      await check(graph([field..text = 'goodaaaacef'], []));
      await waitFor(() => report['text'] == 'goodaaaacef', 'Restore field');
      final pressed = keyNode('shift')
        ..keyboardConfig = const KeyboardNodeConfig(
          keys: ['shift'],
          action: KeyboardActionType.hold,
          holdDurationMs: 320,
        );
      final released = keyNode('release')
        ..keyboardConfig = const KeyboardNodeConfig(
          keys: ['shift'],
          action: KeyboardActionType.release,
        );
      await check(graph([pressed, released], [edge('shift', 'release')]));
      await waitFor(() => report['hold'] > 0, 'Timed key release');
      expect(report['hold'], greaterThanOrEqualTo(295));
      expect(report['heldCount'], 1);
      pass(
        'Detect outputs and ${report['hold'].round()} ms keyboard hold passed',
      );
      final invalidChord = keyNode('test')
        ..keyboardConfig = const KeyboardNodeConfig(
          keys: ['shift', 'not_a_real_key', 'p'],
        );
      await check(graph([invalidChord], []), 'Unknown keyboard key');
      expect(report['validPress'], 2);
      final mouseTest = (await storage.createFlowFromActionHistory(
        'Mouse test',
        [
          for (final button in ['right', 'middle', 'left'])
            {
              'action': {
                'type': 'click',
                'button': button,
                'targetName': 'Mouse replay test',
              },
            },
          {
            'action': {'type': 'wait', 'durationMs': 100},
          },
          {
            'action': {'type': 'wait'},
          },
        ],
      ))!;
      final waits = mouseTest.nodes.where(
        (n) => n.nodeType == DesktopFlowNodeType.delay,
      );
      expect(waits.map((n) => n.delayMs), [100, 1000]);
      expect(waits.map((n) => n.settleDelayMs), everyElement(0));
      await check((await storage.loadFlow(mouseTest.id))!);
      expect(report['buttons'], [2, 1, 0]);
      pass(
        '58 64 66 Right, middle and left mouse replay, invalid shortcut and wait durations passed',
      );
      final auto = FlowTriggerService(
        storage: storage,
        execution: engine,
        bridge: bridge,
        log: log,
      );
      var disposed = false;
      addTearDown(() {
        if (!disposed) auto.dispose();
      });
      await auto.start();
      final timed = graph([keyNode('j')], [])
        ..trigger = const FlowTrigger(
          type: FlowTriggerType.scheduled,
          armed: true,
          scheduleIntervalMs: 1000,
        );
      await storage.saveFlow(timed);
      await waitFor(() => report['ticks'] == 2, 'Two scheduled runs');
      timed.trigger = timed.trigger.copyWith(enabled: false);
      await storage.saveFlow(timed);
      final watch = graph([keyNode('q')], [])
        ..trigger = FlowTrigger(
          type: FlowTriggerType.elementAppear,
          armed: true,
          elementMatch: UITargetSelector.fromAttributes(
            name: 'Flow watch beacon',
          ),
        );
      final twin = graph([keyNode('y')], [])
        ..trigger = FlowTrigger(
          type: FlowTriggerType.elementAppear,
          armed: true,
          elementMatch: UITargetSelector.fromAttributes(
            name: 'Simultaneous beacon',
          ),
        );
      await storage.saveFlow(watch);
      await storage.saveFlow(twin);
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(report['appearances'], 0);
      expect(report['ticks'], 2);
      beacon = true;
      await waitFor(
        () => report['appearances'] == 1 && report['twins'] == 1,
        'First pair of appearances',
      );
      await Future<void>.delayed(const Duration(milliseconds: 1600));
      expect(report['appearances'], 1);
      beacon = false;
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final absent = await bridge.sendCommand('observe_flow_target');
      final elements = (absent['elements'] as List);
      stdout.writeln(
        "LAB Hidden beacon observation complete=${absent['observationComplete']} source=${absent['activeWindowSource']} elements=${elements.length}",
      );
      expect(elements.where((e) => e['name'] == 'Flow watch beacon'), isEmpty);
      expect(
        absent['observationComplete'],
        true,
        reason: 'Incomplete foreground observation prevents a reliable re-arm.',
      );
      await Future<void>.delayed(const Duration(milliseconds: 2200));
      beacon = true;
      await waitFor(
        () => report['appearances'] == 2 && report['twins'] == 2,
        'Second pair of appearances',
      );
      await storage.deleteFlow(twin.id);
      pass('53 Both simultaneous appearance triggers fired once each, twice');
      await storage.deleteFlow(watch.id);
      pass('Schedule, disable and two separate appearances passed');
      final scan = await bridge.sendCommand('observe_flow_target');
      final bounds = (scan['elements'] as List).singleWhere(
        (el) => el['name'] == 'Flow watch beacon' && el['isClickable'] == true,
      )['boundingBox'];
      final x = (bounds['x'] + bounds['width'] / 2).round();
      final y = (bounds['y'] + bounds['height'] / 2).round();
      expect(bounds['width'], greaterThan(140));
      expect(bounds['height'], greaterThan(65));
      final motion = await storage.createFlowFromActionHistory(
        'recorded motion',
        [
          {
            'action': {
              'type': 'drag',
              'coordinateSpace': 'screen',
              'durationMs': 450,
              'path': [
                [x - 54, y],
                [x, y - 26],
                [x + 54, y],
              ],
            },
            'result': {'status': 'executed'},
          },
          {
            'action': {'type': 'scroll', 'amount': 120, 'direction': 'down'},
            'result': {'status': 'verified', 'targetX': x, 'targetY': y},
          },
        ],
      );
      await check((await storage.loadFlow(motion!.id))!);
      await waitFor(
        () =>
            report['travel'] > 40 && report['arc'] > 6 && report['scroll'] > 0,
        'Saved path and wheel target',
      );
      expect(
        report['active'],
        true,
        reason: 'The native scroll stole page focus',
      );
      pass('Three-point recorded drag and captured wheel target passed');
      final hot = graph([keyNode('z')], [])
        ..trigger = const FlowTrigger(
          type: FlowTriggerType.hotkey,
          armed: true,
          hotkeyCombo: 'ctrl+shift+f8',
        );
      await storage.saveFlow(hot);
      await Future<void>.delayed(const Duration(milliseconds: 650));
      expect(auto.issue(hot.id), isNull);
      pass('Ready. Press Ctrl + Shift + F8 in the test tab.');
      await waitFor(
        () => report['shortcuts'] == 1 || auto.issue(hot.id) != null,
        'Global hotkey',
        seconds: 120,
      );
      expect(auto.issue(hot.id), isNull);
      await storage.deleteFlow(hot.id);
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(report['shortcuts'], 1);
      auto.dispose();
      disposed = true;
      pass('Global shortcut passed');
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
      expect(report['validPress'], 2);
      expect(report['enters'], 0);
      expect(report['ticks'], 2);
      expect(report['appearances'], 2);
      expect(report['twins'], 2);
      expect(report['shortcuts'], 1);
      expect(result.stepsExecuted, report['loops']);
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
