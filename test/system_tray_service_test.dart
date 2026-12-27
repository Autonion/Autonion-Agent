import 'dart:async';
import 'dart:io';

import 'package:autonion_cross_device/features/system/services/system_tray_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tray_manager/tray_manager.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('tray_manager');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late SystemTrayService service;

  setUp(() {
    service = SystemTrayService();
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('right-click requests foreground ownership only on Windows', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    service.setCallbacks(
      onShowWindow: () => fail('Right-click must not show the Agent'),
      onQuit: () => fail('Right-click must not quit the Agent'),
    );

    await service.onTrayIconRightMouseDown();

    expect(calls.single.method, 'popUpContextMenu');
    expect(calls.single.arguments['bringAppToFront'], Platform.isWindows);
  });

  test(
    'ignores overlapping popups and allows reopening after dismissal',
    () async {
      final dismissed = Completer<void>();
      var opened = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        opened++;
        await dismissed.future;
        return true;
      });

      final first = service.onTrayIconRightMouseDown();
      final repeat = service.onTrayIconRightMouseDown();
      dismissed.complete();
      await Future.wait([first, repeat]);
      expect(opened, 1);

      await service.onTrayIconRightMouseDown();
      expect(opened, 2);
    },
  );

  test('a failed popup does not block the next right-click', () async {
    var attempts = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (++attempts == 1) throw PlatformException(code: 'popup_failed');
      return true;
    });

    await service.onTrayIconRightMouseDown();
    await service.onTrayIconRightMouseDown();
    expect(attempts, 2);
  });

  test('shutdown removes the tray icon', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    await service.dispose();
    expect(calls.single.method, 'destroy');
  });

  test('left-click, Show Autonion and Quit keep their actions', () {
    final actions = <String>[];
    service.setCallbacks(
      onShowWindow: () => actions.add('show'),
      onQuit: () => actions.add('quit'),
    );

    service.onTrayIconMouseDown();
    service.onTrayMenuItemClick(MenuItem(key: 'show', label: 'Show Autonion'));
    service.onTrayMenuItemClick(MenuItem(key: 'quit', label: 'Quit'));

    expect(actions, ['show', 'show', 'quit']);
  });
}
