import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:autonion_cross_device/core/services/logging_service.dart';
import 'package:autonion_cross_device/features/connection/services/agent_identity.dart';
import 'package:autonion_cross_device/features/connection/services/ollama_gateway.dart';
import 'package:autonion_cross_device/features/connection/services/paired_device_service.dart';
import 'package:autonion_cross_device/features/connection/services/websocket_service.dart';
import 'package:autonion_cross_device/features/connection/services/device_info_service.dart';
import 'package:autonion_cross_device/features/connection/providers/connection_provider.dart';
import 'package:autonion_cross_device/features/triggers/services/trigger_rule_service.dart';
import 'connection_recovery_test.dart'
    show QuietBrowser, QuietClipboard, DelayedDiscovery, until;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'WSS pairing authorizes only local model calls while sharing is enabled',
    () async {
      final previous = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() {
        HttpOverrides.global = previous;
      });
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
      final identity = await AgentIdentity.load();
      expect((await AgentIdentity.load()).fingerprint, identity.fingerprint);
      final local = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final chats = <Map>[];
      local.listen((request) async {
        expect(request.headers.value('authorization'), isNull);
        final raw = await utf8.decoder.bind(request).join();
        final body = raw.isEmpty ? {} : jsonDecode(raw) as Map;
        final response = request.response;
        response.headers.contentType = ContentType.json;
        switch (request.uri.path) {
          case '/api/tags':
            response.write(
              jsonEncode({
                'models': [
                  {'name': 'test:local'},
                  {'name': 'remote:cloud'},
                  {'name': 'alias'},
                ],
              }),
            );
          case '/api/show':
            response.write(
              jsonEncode(
                body['model'] == 'alias' ? {'remote_host': 'example.org'} : {},
              ),
            );
          case '/api/chat':
            chats.add(body);
            response.write(
              jsonEncode({
                'message': {'role': 'assistant', 'content': 'Fixture answer'},
                'done': true,
              }),
            );
          default:
            fail('Unexpected Ollama operation');
        }
        await response.close();
      });
      final ws = WebSocketService(
        identityLoader: () async => identity,
        localTest: true,
        gateway: OllamaGateway(port: local.port),
      );
      final info = DeviceInfoService();
      final discovery = DelayedDiscovery(info)..gate.complete();
      final log = LoggingService();
      final paired = PairedDeviceService(log: log);
      final provider = ConnectionProvider(
        loggingService: log,
        webSocketService: ws,
        discoveryService: discovery,
        deviceInfoService: info,
        browserLauncherService: QuietBrowser(),
        clipboardSyncService: QuietClipboard(),
        triggerRuleService: TriggerRuleService(),
        pairedDeviceService: paired,
        preloginFingerprint: () async => 'b' * 64,
      );
      final http = HttpClient()..findProxy = (_) => 'DIRECT';
      http.badCertificateCallback = (cert, host, port) =>
          host == '127.0.0.1' &&
          sha256.convert(cert.der).toString() == identity.fingerprint;
      try {
        await provider.startServices();
        expect(provider.isRunning, true);
        expect(ws.shareLocalModels, false);
        final host = '127.0.0.1:${ws.activePort}';
        Future<int> send(String api, {String? token, String? model}) async {
          final request = await http.openUrl(
            model == null ? 'GET' : 'POST',
            Uri.parse('https://$host/ollama/api/$api'),
          );
          if (token != null) {
            request.headers.set('Authorization', 'Bearer $token');
          }
          if (model != null) {
            request.headers.contentType = ContentType.json;
            request.write(
              jsonEncode({
                'model': model,
                'messages': [
                  {'role': 'user', 'content': 'Hello'},
                ],
                'stream': true,
                'options': {
                  'num_ctx': 2048,
                  'num_predict': 65535,
                  'num_gpu': 99,
                },
              }),
            );
          }
          final reply = await request.close();
          final text = await utf8.decoder.bind(reply).join();
          if (api == 'tags' && reply.statusCode == 200) {
            expect(text, isNot(contains('remote:cloud')));
          }
          return reply.statusCode;
        }

        expect(await send('tags'), 404);
        await ws.setShareLocalModels(true);
        expect(await send('tags'), 401);
        expect(await send('tags', token: 'unknown'), 401);
        if (const bool.fromEnvironment('ANDROID_INTEROP')) {
          // Explicit, disposable, loopback-only companion fixture. Never publish via DNS-SD.
          final meta = File('build/tls-fixture.json');
          final code = File('build/tls-test.pin');
          try {
            await meta.writeAsString(
              jsonEncode({
                'port': ws.activePort,
                'pin': identity.fingerprint,
                'id': info.deviceId,
              }),
            );
            while (provider.activePairing == null) {
              await Future<void>.delayed(const Duration(milliseconds: 100));
            }
            await code.writeAsString(provider.activePairing!.pin);
            while (chats.length < 2) {
              await Future<void>.delayed(const Duration(milliseconds: 100));
            }
            expect(chats.first['options']['num_ctx'], 2048);
            expect(chats.last['options']['num_ctx'], 8192);
            await Future<void>.delayed(const Duration(seconds: 1));
            await provider.revokeDevice(
              (await paired.getPairedDevices()).single.id,
            );
            expect(ws.authenticatedClientsCount, 0);
            await Future<void>.delayed(const Duration(seconds: 2));
          } finally {
            if (await meta.exists()) await meta.delete();
            if (await code.exists()) await code.delete();
          }
          return;
        }
        final socket = await WebSocket.connect(
          'wss://$host/automation',
          customClient: http,
        );
        final inbox = StreamIterator(socket);
        Future<Map> receive(String type) async {
          while (await inbox.moveNext()) {
            final value = jsonDecode(inbox.current as String) as Map;
            if (value['type'] == type) return value;
          }
          throw StateError('Closed before $type');
        }

        socket.add(
          jsonEncode({
            'type': 'client_info',
            'deviceId': 'phone',
            'version': '1.1.6',
            'deviceSecret': '',
          }),
        );
        final challenge = await receive('auth_result');
        expect(challenge['status'], 'pairing_required');
        expect(challenge.containsKey('prelogin_tls_sha256'), isFalse);
        expect(provider.companionWarning, contains('1.2.0'));
        await until(() => provider.activePairing != null);
        socket.add(
          jsonEncode({
            'type': 'pairing_submit',
            'deviceId': 'phone',
            'pin': provider.activePairing!.pin,
            'deviceSecret': 'a' * 44,
            'preloginSecret': 'b' * 44,
          }),
        );
        final ack = await receive('auth_result');
        expect(ack['status'], 'paired_success');
        expect(ack['prelogin_tls_sha256'], 'b' * 64);
        expect(ack['min_companion_version'], '1.2.0');
        final token = (await receive('ollama_access'))['token'] as String;
        expect(await send('tags', token: token), 200);
        expect(await send('pull', token: token, model: 'test:local'), 404);
        expect(await send('chat', token: token, model: 'alias'), 403);
        expect(await send('chat', token: token, model: 'remote:cloud'), 404);
        expect(await send('chat', token: token, model: 'test:local'), 200);
        expect(chats.single['stream'], false);
        expect(chats.single['options'], {'num_ctx': 2048, 'num_predict': 8192});
        await ws.setShareLocalModels(false);
        expect((await receive('ollama_access'))['token'], isNull);
        expect(await send('tags', token: token), 404);
        await ws.setShareLocalModels(true);
        final fresh = (await receive('ollama_access'))['token'] as String;
        expect(await send('tags', token: token), 401);
        expect(await send('tags', token: fresh), 200);
        await provider.revokeDevice('phone');
        expect(await send('tags', token: fresh), 401);
        await inbox.cancel();
        await socket.close();
      } finally {
        http.close(force: true);
        await provider.stopServices();
        await local.close(force: true);
        provider.dispose();
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
