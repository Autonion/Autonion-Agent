import 'dart:async';
import 'agent_identity.dart';
import 'ollama_gateway.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_web_socket/shelf_web_socket.dart';
import 'package:web_socket_channel/web_socket_channel.dart';
import '../../../core/config/app_config.dart';
import '../../../core/services/logging_service.dart';

/// Tracks metadata and authentication state for a connected WebSocket client.
class ConnectedClient {
  final WebSocketChannel socket;
  final bool isLoopback;
  final String remoteIp;

  bool _isAuthenticated = false;
  bool _isExtension = false;
  bool _isPairingPending = false;
  Timer? _authTimeoutTimer;
  String? _deviceId;
  String? _deviceName;
  int _failedPinAttempts = 0;
  String? extensionId;
  String? extensionName;
  int? extensionProtocolVersion;
  String? extensionVersion;

  ConnectedClient({
    required this.socket,
    required this.isLoopback,
    required this.remoteIp,
  });

  bool get isAuthenticated => _isAuthenticated;
  bool get isExtension => _isExtension;
  bool get isPairingPending => _isPairingPending;
  String? get deviceId => _deviceId;
  String? get deviceName => _deviceName;
  int get failedPinAttempts => _failedPinAttempts;

  void markAuthenticated({
    required String deviceId,
    required String deviceName,
  }) {
    _isAuthenticated = true;
    _isPairingPending = false;
    _authTimeoutTimer?.cancel();
    _deviceId = deviceId;
    _deviceName = deviceName;
    _failedPinAttempts = 0;
  }

  void markPairingPending() {
    _isPairingPending = true;
    _authTimeoutTimer?.cancel();
  }

  void startAuthTimeout(Duration duration, void Function() onTimeout) {
    _authTimeoutTimer?.cancel();
    _authTimeoutTimer = Timer(duration, onTimeout);
  }

  void cancelAuthTimeout() {
    _authTimeoutTimer?.cancel();
  }

  void markAsExtension() {
    _isExtension = true;
    _isAuthenticated = true;
    _authTimeoutTimer?.cancel();
  }

  int incrementFailedPinAttempts() {
    _failedPinAttempts++;
    return _failedPinAttempts;
  }
}

/// Container for an incoming command from a specific client.
class WebSocketClientCommand {
  final WebSocketChannel client;
  final Map<String, dynamic> data;
  final ConnectedClient session;

  WebSocketClientCommand(this.client, this.data, this.session);
}

/// Manages the WebSocket server with loopback-verified extension access,
/// default-deny quarantine for unauthenticated LAN clients, and pairing support.
class WebSocketService extends ChangeNotifier {
  HttpServer? _server;
  HttpServer? _extensionServer;
  final Future<AgentIdentity> Function()? identityLoader;
  AgentIdentity? _identity;
  final OllamaGateway _ollama;
  final bool localTest;
  WebSocketService({
    this.identityLoader,
    this.localTest = false,
    OllamaGateway? gateway,
  }) : _ollama = gateway ?? OllamaGateway();

  String? get tlsFingerprint => _identity?.fingerprint;
  String? get comparisonCode => _identity?.comparisonCode;
  bool get shareLocalModels => _ollama.enabled;

  void sendOllamaAccess(ConnectedClient session) {
    if (_identity == null ||
        !session.isAuthenticated ||
        session.isExtension ||
        session.isLoopback ||
        !_sessions.contains(session)) {
      return;
    }
    sendToClient(session.socket, {
      'type': 'ollama_access',
      'token': _ollama.grant(session),
    });
  }

  Future<void> setShareLocalModels(bool enabled) async {
    if (_identity == null || !isRunning) return;
    _ollama.setEnabled(enabled);
    for (final session in _sessions.toList()) {
      sendOllamaAccess(session);
    }
    notifyListeners();
    await (await SharedPreferences.getInstance()).setBool(
      'share_local_ollama_v1',
      enabled,
    );
  }

  Future<int>? _starting;
  bool _disposed = false;

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  final List<ConnectedClient> _sessions = [];
  final StreamController<WebSocketClientCommand> _commandController =
      StreamController.broadcast();
  final StreamController<bool> _extensionConnectionController =
      StreamController.broadcast();
  LoggingService? _loggingService;
  bool _extensionConnected = false;
  WebSocketChannel? _extensionClient;

  Stream<WebSocketClientCommand> get commandStream => _commandController.stream;
  Stream<bool> get extensionConnectionStream =>
      _extensionConnectionController.stream;

  int get connectedClients => _sessions.length;
  int get authenticatedClientsCount =>
      _sessions.where((s) => s.isAuthenticated && !s.isExtension).length;
  bool get hasExtensionClient => _extensionConnected;
  List<ConnectedClient> get extensionSessions =>
      _sessions.where((session) => session.isExtension).toList();
  int? get activePort => _server?.port;
  bool get isRunning => _server != null;

  void setLoggingService(LoggingService loggingService) {
    _loggingService = loggingService;
  }

  void _log(String message) {
    _loggingService?.info('WS', message);
  }

  ConnectedClient? getClientSession(WebSocketChannel client) {
    try {
      return _sessions.firstWhere((s) => identical(s.socket, client));
    } catch (_) {
      return null;
    }
  }

  ConnectedClient? getSessionByDeviceId(String deviceId) {
    try {
      return _sessions.firstWhere((s) => s.deviceId == deviceId);
    } catch (_) {
      return null;
    }
  }

  List<ConnectedClient> getSessionsByDeviceId(String deviceId) {
    return _sessions
        .where((s) => s.deviceId == deviceId && !s.isExtension)
        .toList();
  }

  void markClientAuthenticated(
    WebSocketChannel client, {
    required String deviceId,
    required String deviceName,
  }) {
    final session = getClientSession(client);
    if (session != null) {
      session.markAuthenticated(deviceId: deviceId, deviceName: deviceName);
      for (final old in getSessionsByDeviceId(deviceId)) {
        if (!identical(old, session)) {
          disconnectClient(
            old.socket,
            code: 4000,
            reason: 'Replaced by authenticated connection',
          );
        }
      }
      _log(
        'Client authenticated: $deviceName ($deviceId) from ${session.remoteIp}',
      );
      notifyListeners();
    }
  }

  int recordFailedPinAttempt(WebSocketChannel client) {
    final session = getClientSession(client);
    if (session == null) return 0;

    final attempts = session.incrementFailedPinAttempts();
    _log('Failed PIN attempt #$attempts from ${session.remoteIp}');
    if (attempts >= 3) {
      _log('Max PIN attempts reached, disconnecting ${session.remoteIp}');
      disconnectClient(
        client,
        code: 4003,
        reason: 'Too many failed pairing attempts',
      );
    }
    return attempts;
  }

  void disconnectClientByDeviceId(
    String deviceId, {
    int code = 4001,
    String reason = 'Pairing revoked',
  }) {
    final matching = _sessions.where((s) => s.deviceId == deviceId).toList();
    for (final session in matching) {
      _log(
        'Severing connection for revoked device: $deviceId (${session.remoteIp})',
      );
      disconnectClient(session.socket, code: code, reason: reason);
    }
  }

  void disconnectClient(
    WebSocketChannel client, {
    int code = 1000,
    String reason = 'Disconnected',
  }) {
    final session = getClientSession(client);
    if (session != null) _removeSession(session);
    try {
      client.sink.close(code, reason);
    } catch (e) {
      _log('Error closing socket: $e');
    }
  }

  void sendToClient(WebSocketChannel client, Map<String, dynamic> event) {
    try {
      client.sink.add(jsonEncode(event));
    } catch (e) {
      _log('Error sending to client: $e');
    }
  }

  /// Broadcasts only to authenticated clients.
  void broadcastEvent(Map<String, dynamic> event) {
    final payload = jsonEncode(event);
    final authenticatedSessions = _sessions
        .where((s) => s.isAuthenticated)
        .toList();

    _log(
      'Broadcasting to ${authenticatedSessions.length} authenticated client(s): ${event['type'] ?? 'unknown'}',
    );
    for (final session in authenticatedSessions) {
      try {
        session.socket.sink.add(payload);
      } catch (e) {
        _log('Error sending to client: $e');
      }
    }
  }

  /// Send event only to the verified extension client.
  void sendToExtension(Map<String, dynamic> event) {
    if (_extensionClient == null) {
      _log('No extension client connected');
      return;
    }
    try {
      _extensionClient!.sink.add(jsonEncode(event));
    } catch (e) {
      _log('Error sending to extension: $e');
    }
  }

  Future<int> startServer() {
    if (_server != null) return Future.value(_server!.port);
    return _starting ??= _startServer().whenComplete(() {
      _starting = null;
    });
  }

  Future<int> _startServer() async {
    // Top-level request handler captures connection metadata per request
    Future<Response> handler(Request request, {bool secure = false}) async {
      if (secure && request.url.path.startsWith('ollama/')) {
        return _ollama.handle(request);
      }
      if (secure && request.headers.containsKey('origin')) {
        return Response.forbidden('Not a browser endpoint');
      }
      if (request.url.path == 'automation') {
        final connInfo =
            request.context['shelf.io.connection_info'] as HttpConnectionInfo?;
        final isLoopback =
            !secure && (connInfo?.remoteAddress.isLoopback ?? false);
        final remoteIp = connInfo?.remoteAddress.address ?? 'unknown';

        final perRequestWsHandler = webSocketHandler((
          WebSocketChannel webSocket,
          String? protocol,
        ) {
          _handleNewConnection(
            webSocket,
            isLoopback: isLoopback,
            remoteIp: remoteIp,
          );
        }, pingInterval: const Duration(seconds: 15));

        return await perRequestWsHandler(request);
      }

      final serverPort = _server?.port ?? '?';
      return Response.ok(
        'Autonion Agent is running.\n'
        'WebSocket endpoint: ${secure ? 'wss' : 'ws'}://<IP>:$serverPort${AppConfig.webSocketPath}\n',
        headers: {'Content-Type': 'text/plain'},
      );
    }

    // Browser integration stays on localhost. Never expose plaintext on a LAN listener.
    if (identityLoader == null) {
      _server = await shelf_io.serve(handler, InternetAddress.loopbackIPv4, 0);
    } else {
      final identity = await identityLoader!();
      _identity = identity;
      _ollama.setEnabled(
        (await SharedPreferences.getInstance()).getBool(
              'share_local_ollama_v1',
            ) ??
            false,
      );
      Future<HttpServer> secureServer(int port) => shelf_io.serve(
        (req) => handler(req, secure: true),
        localTest ? InternetAddress.loopbackIPv4 : InternetAddress.anyIPv4,
        port,
        securityContext: identity.context,
      );
      try {
        _server = await secureServer(localTest ? 0 : 4546);
      } on SocketException {
        _server = await secureServer(0);
      }
      try {
        if (!localTest) {
          _extensionServer = await shelf_io.serve(
            handler,
            InternetAddress.loopbackIPv4,
            AppConfig.defaultWebSocketPort,
          );
        }
      } on SocketException {
        _log(
          'Browser extension port busy. Close the other Agent instance and restart.',
        );
      }
      _log('Secure companion endpoint on port ${_server!.port}');
    }
    notifyListeners();
    return _server!.port;
  }

  void _handleNewConnection(
    WebSocketChannel webSocket, {
    required bool isLoopback,
    required String remoteIp,
  }) {
    final session = ConnectedClient(
      socket: webSocket,
      isLoopback: isLoopback,
      remoteIp: remoteIp,
    );
    _sessions.add(session);
    _log(
      'Client connected from $remoteIp (loopback=$isLoopback)! Total sockets: ${_sessions.length}',
    );
    notifyListeners();

    // Enforce 10s authentication window for LAN sockets
    if (!isLoopback) {
      session.startAuthTimeout(const Duration(seconds: 10), () {
        if (!session.isAuthenticated && !session.isPairingPending) {
          _log(
            'Quarantine: Disconnecting unauthenticated socket from $remoteIp (auth timeout)',
          );
          disconnectClient(
            webSocket,
            code: 4008,
            reason: 'Authentication timeout (no valid client_info received)',
          );
        }
      });
    }

    webSocket.stream.listen(
      (message) {
        try {
          final data = jsonDecode(message);
          if (data is Map<String, dynamic>) {
            if (!_sessions.contains(session)) return;
            final type = data['type'] as String?;

            // 1. Keep-alive pings are always answered
            if (type == 'ping') {
              try {
                webSocket.sink.add(
                  jsonEncode({
                    'type': 'pong',
                    'timestamp': DateTime.now().toIso8601String(),
                  }),
                );
              } catch (e) {
                _log('Error sending pong: $e');
              }
              return;
            }

            // 2. Loopback-only browser extension auto-detection
            if (session.isLoopback &&
                data['source'] == 'extension' &&
                !session.isExtension) {
              session.markAsExtension();
              _extensionConnected = true;
              _extensionClient ??= webSocket;
              _extensionConnectionController.add(true);
              _log(
                'Extension client verified on loopback ($remoteIp) and tracked',
              );
              notifyListeners();
            }
            if (session.isExtension && type == 'extension_hello') {
              session.extensionId = data['browserId'] as String?;
              session.extensionName =
                  data['browserName'] as String? ?? 'Browser';
              final protocolVersion = data['flowBrowserProtocolVersion'];
              session.extensionProtocolVersion =
                  protocolVersion is num &&
                      protocolVersion.isFinite &&
                      protocolVersion == protocolVersion.roundToDouble()
                  ? protocolVersion.toInt()
                  : null;
              session.extensionVersion = data['extensionVersion'] as String?;
              _log(
                'Browser extension registered: ${session.extensionName} '
                '(extension ${session.extensionVersion ?? 'unknown'}, '
                'Flow Browser protocol '
                '${session.extensionProtocolVersion ?? 'unknown'})',
              );
              notifyListeners();
            }

            if (_identity != null &&
                session.isLoopback &&
                !session.isExtension) {
              return;
            }
            if ((session.isAuthenticated || session.isExtension) &&
                (type == 'client_info' || type == 'pairing_submit')) {
              return;
            }

            // 3. Strict Default-Deny Allowlist for unauthenticated sockets
            const allowedUnauthTypes = {'client_info', 'pairing_submit'};
            if (!session.isAuthenticated &&
                !allowedUnauthTypes.contains(type)) {
              _log(
                'Quarantine: dropped unauthenticated "$type" from $remoteIp',
              );
              return;
            }

            // 4. Forward allowed/authenticated commands
            _commandController.add(
              WebSocketClientCommand(webSocket, data, session),
            );
          }
        } catch (e) {
          _log('Error decoding message: $e');
        }
      },
      onDone: () => _removeSession(session),
      onError: (Object error) => _removeSession(session),
    );
  }

  void _removeSession(ConnectedClient session) {
    if (!_sessions.remove(session)) return;
    _ollama.revoke(session);
    session.cancelAuthTimeout();
    _onClientDisconnected(session.socket);
    notifyListeners();
  }

  void _onClientDisconnected(WebSocketChannel client) {
    if (_extensionConnected && identical(client, _extensionClient)) {
      final remaining = extensionSessions;
      _extensionConnected = remaining.isNotEmpty;
      _extensionClient = remaining.isEmpty ? null : remaining.first.socket;
      _extensionConnectionController.add(_extensionConnected);
      _log('Extension client disconnected');
    }
    _log('Client disconnected. Remaining sockets: ${_sessions.length}');
  }

  Future<void> stopServer() async {
    try {
      await _starting;
    } catch (_) {}
    try {
      _ollama.setEnabled(false);
      _identity = null;
      await _extensionServer?.close(force: true);
      _extensionServer = null;
      await _server?.close(force: true);
    } catch (e) {
      _log('Error closing server: $e');
    }
    _server = null;

    final snapshot = List.of(_sessions);
    for (final session in snapshot) {
      _removeSession(session);
      try {
        session.socket.sink.close();
      } catch (_) {}
    }

    _extensionConnected = false;
    _extensionClient = null;
    _log('Server stopped');
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(
      stopServer().whenComplete(() {
        _commandController.close();
        _extensionConnectionController.close();
      }),
    );
    super.dispose();
  }
}
