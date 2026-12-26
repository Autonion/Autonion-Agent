// Opt-in integration test. Connect the unpacked extension to the printed
// loopback URL, then open the printed local receiver page in Chrome.
import 'dart:convert';
import 'package:autonion_cross_device/features/browser_automation/services/flow_browser_service.dart';
import 'package:autonion_cross_device/features/connection/services/websocket_service.dart';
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
import 'flow_builder_execution_test.dart' show node, edge;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Chrome extension and Auto swipe live',
    () async {
      final ws = WebSocketService();
      final port = await ws.startServer();
      final browser = FlowBrowserService(ws);
      final page = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final url = 'http://127.0.0.1:${page.port}/swipe';
      addTearDown(() async {
        await page.close(force: true);
        await ws.stopServer();
        ws.dispose();
      });
      final html = File('test/swipe_receiver.html').readAsStringSync();
      var stats = <String, dynamic>{};
      page.listen((req) async {
        if (req.uri.path == '/swipe') {
          req.response.headers.contentType = ContentType.html;
          req.response.write(html);
          req.response.write('''<script>
        setInterval(()=>fetch('/report',{method:'POST',body:JSON.stringify({
          down,up,touch,wheel,selected,scrollX,scrollY,active:document.hasFocus()
        })}),100)
        </script>''');
        } else if (req.uri.path == '/report' &&
            req.headers.value('origin') == 'http://127.0.0.1:${page.port}') {
          stats = jsonDecode(await utf8.decoder.bind(req).join());
        }
        await req.response.close();
      });
      print('CONNECT ws://127.0.0.1:$port/automation THEN OPEN $url');
      while (stats['active'] != true ||
          !ws.extensionSessions.any((s) => s.extensionId != null)) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      final tab = (await browser.listTabs()).singleWhere(
        (t) => t['url'] == url,
      );
      final target = UITargetSelector(
        mode: UITargetMode.browserDom,
        browser: {...tab, 'frameId': 0, 'selector': 'main', 'frameUrl': url},
      );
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
        browser: browser,
      );

      final swipe = node(DesktopFlowNodeType.swipe, 'swipe')
        ..target = target
        ..swipeDuration = 350
        ..swipeDistance = 210;
      final flow = DesktopFlow(
        name: 'Chrome Swipe Lab',
        nodes: [
          node(DesktopFlowNodeType.start, 'start'),
          swipe,
          node(DesktopFlowNodeType.done, 'done'),
        ],
        edges: [edge('start', 'swipe'), edge('swipe', 'done', 'success')],
      );

      final errors = <String>[];
      for (final route in ['browser', 'auto']) {
        for (final gesture in [
          'drag',
          'touch',
          'wheel',
          'horizontal',
          'cancel',
        ]) {
          swipe
            ..swipeExecution = route
            ..swipeMode = gesture == 'horizontal'
                ? 'wheel'
                : gesture == 'cancel'
                ? 'drag'
                : gesture
            ..swipeDirection = gesture == 'drag' || gesture == 'cancel'
                ? 'right'
                : gesture == 'horizontal'
                ? 'left'
                : 'up'
            ..swipeDuration = gesture == 'cancel' ? 4000 : 350;
          final before = stats;
          final watch = Stopwatch()..start();
          final timer = gesture == 'cancel'
              ? Timer(const Duration(milliseconds: 500), engine.stopFlow)
              : null;
          final result = await engine.executeFlow(flow);
          watch.stop();
          timer?.cancel();
          await Future<void>.delayed(const Duration(milliseconds: 800));
          bool increased(String key) => stats[key] > before[key];
          final ok = gesture == 'cancel'
              ? !result.success &&
                    watch.elapsedMilliseconds < 1500 &&
                    increased('up') &&
                    stats['down'] == stats['up']
              : result.success &&
                    switch (gesture) {
                      'drag' => increased('up') && stats['selected'] > 0,
                      'touch' => increased('touch') && increased('scrollY'),
                      'wheel' => increased('wheel') && increased('scrollY'),
                      _ => increased('wheel') && increased('scrollX'),
                    };
          print(
            'OBSERVED $route $gesture $ok ${watch.elapsedMilliseconds}ms $stats ${result.errorMessage}',
          );
          if (!ok) errors.add('$route/$gesture');
        }
      }
      swipe
        ..target = UITargetSelector(
          mode: UITargetMode.browserDom,
          browser: {...target.browser!, 'selector': '#missing'},
        )
        ..swipeDuration = 350;
      final missing = await engine.executeFlow(flow);
      expect(missing.errorMessage, contains('matched 0 elements'));
      expect(errors, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
