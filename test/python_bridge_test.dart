import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:autonion_cross_device/core/services/logging_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/python_bridge_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/models/desktop_flow_models.dart';
import 'package:autonion_cross_device/features/desktop_automation/models/desktop_action.dart';
import 'package:autonion_cross_device/features/desktop_automation/providers/flow_builder_provider.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/accessibility_tree_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/flow_execution_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/flow_storage_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/input_simulation_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/secure_credential_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/unlock_admin_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/unlock_service_pipe.dart';

class FakeAgentProcess implements Process {
  final input = StreamController<List<int>>();
  final output = StreamController<List<int>>();
  final errors = StreamController<List<int>>();
  final exited = Completer<int>();
  final commands = <Map<String, dynamic>>[];
  late final IOSink sink;
  bool killed = false;
  bool autoPong;
  FakeAgentProcess({this.autoPong = true}) {
    sink = IOSink(input.sink);
    input.stream.transform(utf8.decoder).transform(const LineSplitter()).listen(
      (line) {
        final command = jsonDecode(line) as Map<String, dynamic>;
        commands.add(command);
        if (autoPong && command['action'] == 'ping') {
          reply(command['id'], 'pong');
        }
      },
    );
  }
  void reply(int id, dynamic value) => output.add(
    utf8.encode('${jsonEncode({'id': id, 'success': true, 'data': value})}\n'),
  );
  @override
  IOSink get stdin => sink;
  @override
  Stream<List<int>> get stdout => output.stream;
  @override
  Stream<List<int>> get stderr => errors.stream;
  @override
  Future<int> get exitCode => exited.future;
  @override
  int get pid => 42;
  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    if (!exited.isCompleted) exited.complete(0);
    return true;
  }

  Future<void> dispose() async {
    kill();
    await sink.close();
    await output.close();
    await errors.close();
  }
}

Future<void> until(bool Function() predicate) async {
  final deadline = DateTime.now().add(const Duration(seconds: 2));
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) fail('Condition did not become true');
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

void main() {
  test(
    'Concurrent hotkey cleanup, observations and input serialize writes only',
    () async {
      final process = FakeAgentProcess();
      final bridge = PythonBridgeService(
        log: LoggingService(),
        processFactory: () async => process,
      );
      await bridge.init();
      try {
        const commands = [
          'flow_hotkeys',
          'observe_flow_target',
          'get_foreground_hwnd',
          'execute_action',
        ];
        final responses = Future.wait([
          for (final action in commands) bridge.sendCommand(action),
        ]);
        await until(() => process.commands.length == commands.length + 1);
        final messages = process.commands.skip(1);
        expect(messages.map((m) => m['action']), commands);
        for (final m in messages.toList().reversed) {
          process.reply(m['id'], m['action']);
        }
        expect(await responses, commands);
      } finally {
        await bridge.stop();
        await process.dispose();
      }
    },
  );

  test(
    'native distance and measured result cross the actual input bridge',
    () async {
      final process = FakeAgentProcess();
      final log = LoggingService();
      final bridge = PythonBridgeService(
        log: log,
        processFactory: () async => process,
      );
      await bridge.init();
      try {
        final action = DesktopAction.fromJson(
          const DesktopAction(
            type: 'scroll',
            x: -400,
            y: 350,
            coordinateSpace: 'screen',
            direction: 'down',
            scrollDistancePx: 900,
            scrollTarget: {
              'hwnd': 1234,
              'processId': 42,
              'point': {'xRatio': 0.5, 'yRatio': 0.4},
            },
          ).toJson(),
        );
        final pending = InputSimulationService(
          log: log,
          bridge: bridge,
        ).execute(action);
        await until(() => process.commands.last['action'] == 'execute_action');
        final payload = process.commands.last['payload'] as Map;
        expect(payload['scrollDistancePx'], 900);
        expect(payload['amount'], isNull);
        expect(payload['coordinateSpace'], 'screen');
        expect(payload['scrollTarget'], action.scrollTarget);
        process.reply(process.commands.last['id'], {
          'status': 'verified',
          'verified': true,
          'requestedPx': 900,
          'movedPx': 899,
          'measurement': 'visual_translation',
        });
        expect((await pending)['movedPx'], 899);
      } finally {
        await bridge.stop();
        await process.dispose();
      }
    },
  );
  test(
    'Scroll picker sends saved points through the bridge and handles selection/cancel',
    () async {
      final process = FakeAgentProcess();
      final log = LoggingService();
      final bridge = PythonBridgeService(
        log: log,
        processFactory: () async => process,
      );
      final a11y = AccessibilityTreeService(log: log, bridge: bridge);
      final credentials = SecureCredentialService(log: log);
      final pipe = UnlockServicePipe(log: log);
      final provider = FlowBuilderProvider(
        storage: FlowStorageService(log: log),
        execution: FlowExecutionService(
          input: InputSimulationService(log: log, bridge: bridge),
          a11y: a11y,
          bridge: bridge,
          log: log,
          credentials: credentials,
        ),
        a11y: a11y,
        bridge: bridge,
        log: log,
        credentials: credentials,
        pipe: pipe,
        adminService: UnlockAdminService(pipe: pipe, log: log),
      );
      await bridge.init();
      try {
        const original = ScrollPath(
          startX: -600,
          startY: 100,
          endX: -300,
          endY: 600,
          targetBinding: {
            'hwnd': 1234,
            'processId': 42,
            'point': {'xRatio': 0.5, 'yRatio': 0.4},
          },
        );
        var pending = provider.selectScrollPoints(initialPath: original);
        await until(
          () => process.commands.last['action'] == 'select_scroll_points',
        );
        expect(process.commands.last['payload'], {
          'initialPoints': original.toJson(),
        });
        process.reply(process.commands.last['id'], {
          'cancelled': false,
          ...original.reversed.toJson(),
        });
        final selected = await pending;
        expect(selected!.direction, 'up');
        expect(selected.toJson(), original.reversed.toJson());
        final previousId = process.commands.last['id'];
        pending = provider.selectScrollPoints(
          initialPath: selected,
          bindTarget: false,
        );
        await until(() => process.commands.last['id'] != previousId);
        expect(process.commands.last['payload']['bindTarget'], isFalse);
        process.reply(process.commands.last['id'], {'cancelled': true});
        expect(await pending, isNull);
        expect(selected.toJson(), original.reversed.toJson());
      } finally {
        provider.dispose();
        await bridge.stop();
        await process.dispose();
      }
    },
  );

  test('point pickers stay alive beyond the normal command timeout', () async {
    final process = FakeAgentProcess();
    final bridge = PythonBridgeService(
      log: LoggingService(),
      commandTimeout: const Duration(milliseconds: 50),
      processFactory: () async => process,
    );
    await bridge.init();
    try {
      for (final action in [
        'select_scroll_points',
        'select_swipe_points',
        'select_click_point',
      ]) {
        final pending = bridge.sendCommand(action);
        await until(() => process.commands.last['action'] == action);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(process.killed, isFalse);
        process.reply(process.commands.last['id'], {'cancelled': true});
        expect(await pending, {'cancelled': true});
      }
    } finally {
      await bridge.stop();
      await process.dispose();
    }
  });

  test(
    'concurrent initialization waits on one process and a completed handshake',
    () async {
      final process = FakeAgentProcess(autoPong: false);
      var starts = 0;
      final bridge = PythonBridgeService(
        log: LoggingService(),
        processFactory: () async {
          starts++;
          return process;
        },
      );
      final first = bridge.init();
      final second = bridge.init();
      expect(identical(first, second), isTrue);
      await until(() => process.commands.isNotEmpty);
      expect(bridge.isReady, isFalse);
      expect(starts, 1);
      process.reply(process.commands.first['id'], 'pong');
      await Future.wait([first, second]);
      expect(bridge.isReady, isTrue);
      await bridge.stop();
      await process.dispose();
    },
  );
  test(
    'observation timeout terminates worker and allows a fresh worker',
    () async {
      final first = FakeAgentProcess();
      final second = FakeAgentProcess();
      var starts = 0;
      final bridge = PythonBridgeService(
        log: LoggingService(),
        commandTimeout: const Duration(milliseconds: 50),
        processFactory: () async => ++starts == 1 ? first : second,
      );
      await bridge.init();
      await expectLater(
        bridge.sendCommand('get_screen_state'),
        throwsA(isA<PythonBridgeException>()),
      );
      expect(first.killed, isTrue);
      expect(bridge.isReady, isFalse);
      await bridge.init();
      expect(starts, 2);
      expect(bridge.isReady, isTrue);
      await bridge.stop();
      await first.dispose();
      await second.dispose();
    },
  );
  test(
    'worker exit fails pending work without waiting for the command timeout',
    () async {
      final process = FakeAgentProcess();
      final bridge = PythonBridgeService(
        log: LoggingService(),
        processFactory: () async => process,
      );
      await bridge.init();
      final outcome = expectLater(
        bridge.sendCommand('open_app'),
        throwsA(isA<PythonBridgeException>()),
      );
      await until(() => process.commands.length == 2);
      process.kill();
      await outcome.timeout(const Duration(seconds: 1));
      expect(bridge.isReady, isFalse);
      await process.dispose();
    },
  );
  test('stop during startup cannot publish a late ready state', () async {
    final process = FakeAgentProcess(autoPong: false);
    final bridge = PythonBridgeService(
      log: LoggingService(),
      processFactory: () async => process,
    );
    final outcome = expectLater(
      bridge.init(),
      throwsA(isA<PythonBridgeException>()),
    );
    await until(() => process.commands.isNotEmpty);
    await bridge.stop();
    await outcome;
    expect(bridge.isReady, isFalse);
    await process.dispose();
  });
}
