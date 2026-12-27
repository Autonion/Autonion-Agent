import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:autonion_cross_device/features/browser_automation/services/flow_browser_service.dart';
import 'package:autonion_cross_device/features/connection/services/websocket_service.dart';

Future<void> until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('Condition not reached');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'an extension without Flow Builder registration gets setup guidance',
    () async {
      final ws = WebSocketService();
      try {
        await expectLater(
          FlowBrowserService(ws).listTabs(),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              contains('Autonion Extension 1.0.2'),
            ),
          ),
        );
      } finally {
        ws.dispose();
      }
    },
  );

  test(
    'two browser connections route requests and responses independently and survive a disconnect',
    () async {
      final ws = WebSocketService();
      final port = await ws.startServer();
      final source = await WebSocket.connect('ws://127.0.0.1:$port/automation');
      final destination = await WebSocket.connect(
        'ws://127.0.0.1:$port/automation',
      );
      final sourceMessages = <Map<String, dynamic>>[];
      final destinationMessages = <Map<String, dynamic>>[];
      final sourceSub = source.listen(
        (m) => sourceMessages.add(jsonDecode(m as String)),
      );
      final destinationSub = destination.listen(
        (m) => destinationMessages.add(jsonDecode(m as String)),
      );
      try {
        source.add(
          jsonEncode({
            'type': 'extension_hello',
            'source': 'extension',
            'browserId': 'source',
            'browserName': 'Chrome',
          }),
        );
        destination.add(
          jsonEncode({
            'type': 'extension_hello',
            'source': 'extension',
            'browserId': 'destination',
            'browserName': 'Edge',
          }),
        );
        await until(
          () =>
              ws.extensionSessions.length == 2 &&
              ws.extensionSessions.every((s) => s.extensionId != null),
        );
        final service = FlowBrowserService(ws);
        final pending = service.request('extract', {
          'browserId': 'source',
          'tabId': 7,
        });
        var completed = false;
        final tracked = pending.then((result) {
          completed = true;
          return result;
        });
        await until(() => sourceMessages.isNotEmpty);
        expect(destinationMessages, isEmpty);
        final request = sourceMessages.single;
        final response = {
          'type': 'flow_browser_response',
          'source': 'extension',
          'requestId': request['requestId'],
          'data': {'children': []},
        };
        // Knowing a request ID is insufficient: it must arrive on the right socket.
        destination.add(jsonEncode(response));
        await Future<void>.delayed(const Duration(milliseconds: 25));
        expect(completed, isFalse);
        source.add(jsonEncode(response));
        expect((await tracked)['children'], isEmpty);

        await source.close();
        await until(() => ws.extensionSessions.length == 1);
        expect(ws.hasExtensionClient, isTrue);
        final second = service.request(
          'fill',
          {'browserId': 'destination', 'tabId': 7},
          {'text': 'Arthur'},
        );
        await until(() => destinationMessages.isNotEmpty);
        final request2 = destinationMessages.single;
        expect(request2['parameters']['text'], 'Arthur');
        destination.add(
          jsonEncode({
            ...response,
            'requestId': request2['requestId'],
            'data': {'status': 'verified'},
          }),
        );
        expect((await second)['status'], 'verified');
        await expectLater(
          service.request('fill', {'browserId': 'source'}),
          throwsStateError,
        );
      } finally {
        await source.close();
        await destination.close();
        await sourceSub.cancel();
        await destinationSub.cancel();
        await ws.stopServer();
        ws.dispose();
      }
    },
  );
}
