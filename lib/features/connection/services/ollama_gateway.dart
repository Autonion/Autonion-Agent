import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:shelf/shelf.dart';

/// Session capabilities are issued over the authenticated WSS channel only.
/// No token is persisted or passed to the local model server.
class OllamaGateway {
  OllamaGateway({this.port = 11434});
  final int port;
  final _sessions = <Object, String>{};
  final _calls = <HttpClient, Object>{};
  bool _enabled = false;
  bool get enabled => _enabled;

  void setEnabled(bool value) {
    if (!value) {
      for (final peer in _sessions.keys.toList()) {
        revoke(peer);
      }
    }
    _enabled = value;
  }

  String? grant(Object peer) {
    revoke(peer);
    if (!enabled) return null;
    final random = Random.secure();
    final token = base64Url.encode(
      List.generate(32, (_) => random.nextInt(256)),
    );
    _sessions[peer] = token;
    return token;
  }

  void revoke(Object peer) {
    _sessions.remove(peer);
    for (final call
        in _calls.keys.where((c) => identical(_calls[c], peer)).toList()) {
      call.close(force: true);
      _calls.remove(call);
    }
  }

  static Future<Map<String, dynamic>> _read(
    Stream<List<int>> body,
    int limit,
  ) async {
    final bytes = <int>[];
    await for (final part in body) {
      if (bytes.length + part.length > limit) throw const FormatException();
      bytes.addAll(part);
    }
    final json = jsonDecode(utf8.decode(bytes));
    if (json is! Map<String, dynamic>) throw const FormatException();
    return json;
  }

  Future<Map<String, dynamic>> _local(
    HttpClient client,
    String path, [
    Map<String, dynamic>? payload,
  ]) async {
    final url = Uri.http('127.0.0.1:$port', path);
    final request = await client.openUrl(payload == null ? 'GET' : 'POST', url);
    request.followRedirects = false;
    if (payload != null) {
      request.headers.contentType = ContentType.json;
      request.add(utf8.encode(jsonEncode(payload)));
    }
    final reply = await request.close();
    if (reply.statusCode != 200) {
      throw const HttpException('Local model unavailable');
    }
    return _read(reply, 8 * 1024 * 1024);
  }

  bool _localModel(Map item) {
    final name = item['name'];
    return name is String &&
        name.isNotEmpty &&
        !name.toLowerCase().endsWith('cloud') &&
        item['remote_host'] == null &&
        item['remote_model'] == null;
  }

  Future<Response> handle(Request request) async {
    if (!enabled) return Response.notFound('Sharing is off');
    if (request.headers.containsKey('origin')) {
      return Response.forbidden('Browser access disabled');
    }
    final auth = request.headers['authorization'];
    final session = _sessions.entries
        .where((e) => auth == 'Bearer ${e.value}')
        .firstOrNull;
    if (session == null) return Response(401);
    final tags =
        request.method == 'GET' && request.url.path == 'ollama/api/tags';
    final chat =
        request.method == 'POST' && request.url.path == 'ollama/api/chat';
    if ((!tags && !chat) || request.url.hasQuery) {
      return Response.notFound('Unsupported operation');
    }
    if (_calls.length >= 6 ||
        _calls.values.where((p) => identical(p, session.key)).length >= 2) {
      return Response(429);
    }
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 3)
      ..findProxy = (_) => 'DIRECT';
    _calls[client] = session.key;
    bool live() => enabled && _sessions[session.key] == session.value;
    try {
      Map<String, dynamic>? data;
      if (chat) {
        if (request.mimeType != 'application/json') return Response(415);
        data = await _read(
          request.read(),
          1024 * 1024,
        ).timeout(const Duration(seconds: 12));
        final msgs = data['messages'];
        if (data['model'] is! String ||
            msgs is! List ||
            msgs.isEmpty ||
            !msgs.every(
              (m) =>
                  m is Map &&
                  const ['system', 'user', 'assistant'].contains(m['role']) &&
                  m['content'] is String &&
                  m.keys.every((k) => k == 'role' || k == 'content'),
            ) ||
            (data['options'] != null && data['options'] is! Map)) {
          return Response(400);
        }
      }
      if (!live()) return Response(401);
      final result = await _local(
        client,
        '/api/tags',
      ).timeout(const Duration(seconds: 6));
      final models = (result['models'] as List)
          .whereType<Map>()
          .where(_localModel)
          .toList();
      if (!live()) return Response(401);
      Object response = {'models': models};
      if (data != null) {
        final model = data['model'];
        if (!models.any((m) => m['name'] == model)) return Response(404);
        // Model aliases may refer to a remote backend despite a local-looking name.
        final meta = await _local(client, '/api/show', {
          'model': model,
        }).timeout(const Duration(seconds: 10));
        if (meta['remote_host'] != null ||
            meta['remote_model'] != null ||
            !live()) {
          return Response(403);
        }
        final options = data['options'] as Map? ?? {};
        final body = <String, dynamic>{
          'model': model,
          'messages': data['messages'],
          'stream': false,
          if (data['format'] is Map || data['format'] == 'json')
            'format': data['format'],
          if (data['think'] is bool) 'think': data['think'],
          'options': {
            for (final key in [
              'temperature',
              'top_p',
              'top_k',
              'seed',
              'repeat_penalty',
            ])
              if (options[key] is num) key: options[key],
            if (options['num_ctx'] is int)
              'num_ctx': (options['num_ctx'] as int).clamp(512, 8192),
            'num_predict': options['num_predict'] is int
                ? (options['num_predict'] as int).clamp(1, 8192)
                : 2048,
          },
        };
        response = await _local(
          client,
          '/api/chat',
          body,
        ).timeout(const Duration(minutes: 5));
      }
      if (!live()) return Response(401);
      return Response.ok(
        jsonEncode(response),
        headers: {
          'content-type': 'application/json; charset=utf-8',
          'cache-control': 'no-store',
        },
      );
    } on TimeoutException {
      return Response(504);
    } on FormatException {
      return Response(400);
    } catch (_) {
      return Response(502, body: 'Check local Ollama');
    } finally {
      _calls.remove(client);
      client.close(force: true);
    }
  }
}
