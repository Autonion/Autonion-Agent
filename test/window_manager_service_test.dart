import 'dart:async';

import 'package:autonion_cross_device/features/system/services/window_manager_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:window_manager/window_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const windowChannel = MethodChannel('window_manager');
  const installerChannel = MethodChannel('autonion/installer');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late WindowManagerService service;
  late List<MethodCall> calls;
  late int exits;

  void listen(Future<void> Function() stopServices) {
    service.listenForInstallerShutdown(stopServices, exitAgent: () => exits++);
  }

  Future<void> notify(MethodChannel channel, MethodCall call) async {
    await messenger.handlePlatformMessage(
      channel.name,
      channel.codec.encodeMethodCall(call),
      null,
    );
  }

  Future<void> closeWindow() async {
    await notify(
      windowChannel,
      const MethodCall('onEvent', {'eventName': 'close'}),
    );
    await Future<void>.delayed(Duration.zero);
  }

  Future<void> requestUpdate() =>
      notify(installerChannel, const MethodCall('quitForUpdate'));

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    calls = [];
    exits = 0;
    messenger.setMockMethodCallHandler(windowChannel, (call) async {
      calls.add(call);
      return true;
    });
    service = WindowManagerService();
    windowManager.addListener(service);
  });

  tearDown(() async {
    await service.dispose();
    messenger.setMockMethodCallHandler(windowChannel, null);
  });

  test(
    'close hides to tray, then an installer request shuts down the hidden Agent',
    () async {
      final cleanup = Completer<void>();
      listen(() => cleanup.future);
      await closeWindow();
      expect(calls.map((call) => call.method), ['setSkipTaskbar', 'hide']);
      expect(calls.first.arguments['isSkipTaskbar'], isTrue);
      expect(service.isVisible, isFalse);

      calls.clear();
      final update = requestUpdate();
      await Future<void>.delayed(Duration.zero);
      expect(exits, 0);
      expect(calls, isEmpty);
      cleanup.complete();
      await update;
      expect(exits, 1);
      expect(calls, isEmpty);
      expect(service.minimizeToTray, isTrue);
    },
  );

  test('ordinary close exits when minimize to tray is disabled', () async {
    listen(() async => fail('Unexpected update'));
    await service.setMinimizeToTray(false);
    await closeWindow();
    expect(calls.map((call) => call.method), ['setPreventClose', 'close']);
    expect(calls.first.arguments['isPreventClose'], isFalse);
    expect(exits, 0);
  });

  test('installer can exit even if a service fails during cleanup', () async {
    listen(() async => throw StateError('stop failed'));
    await requestUpdate();
    expect(exits, 1);
    expect(calls, isEmpty);
  });

  testWidgets('a stalled service cannot hold the installer open', (
    tester,
  ) async {
    final cleanup = Completer<void>();
    listen(() => cleanup.future);
    final update = requestUpdate();
    await tester.pump();
    expect(exits, 0);
    await tester.pump(const Duration(seconds: 6));
    expect(exits, 1);
    await update;
    expect(calls, isEmpty);
    cleanup.complete();
  });
}
