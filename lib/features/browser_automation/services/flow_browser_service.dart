import 'dart:async';

import 'package:uuid/uuid.dart';

import '../../connection/services/websocket_service.dart';

/// Correlates Flow Builder requests with one particular browser connection.
/// Source and destination never depend on the currently focused tab/window.
class FlowBrowserService {
  static const int requiredDistanceScrollProtocolVersion = 1;

  final WebSocketService ws;

  FlowBrowserService(this.ws);

  Future<Map<String, dynamic>> request(
    String operation,
    Map<String, dynamic> target, [
    Map<String, dynamic> parameters = const {},
  ]) async {
    final matches = ws.extensionSessions
        .where((session) => session.extensionId == target['browserId'])
        .toList();
    if (matches.length != 1) {
      throw StateError(
        'Selected browser is disconnected. Reload the Autonion extension and pick the browser target again.',
      );
    }
    final session = matches.single;
    if (operation == 'scroll' && parameters.containsKey('distancePx')) {
      final protocolVersion = session.extensionProtocolVersion;
      if (protocolVersion != requiredDistanceScrollProtocolVersion) {
        throw StateError(
          'The connected ${session.extensionName ?? 'Autonion'} extension '
          'does not advertise Browser DOM pixel-distance scrolling '
          '(Flow Browser protocol ${protocolVersion ?? 'unknown'}). '
          'Reload the updated Autonion extension and pick the browser target '
          'again before using Distance (CSS px).',
        );
      }
    }
    final id = const Uuid().v4();
    final completer = Completer<Map<String, dynamic>>();
    final subscription = ws.commandStream.listen((command) {
      if (!identical(command.client, session.socket) ||
          !command.session.isExtension ||
          command.data['type'] != 'flow_browser_response' ||
          command.data['requestId'] != id) {
        return;
      }
      if (completer.isCompleted) return;
      if (command.data['error'] != null) {
        completer.completeError(StateError(command.data['error'].toString()));
      } else if (command.data['data'] is! Map) {
        completer.completeError(
          StateError('Invalid browser response. Reload the updated extension.'),
        );
      } else {
        completer.complete(
          Map<String, dynamic>.from(command.data['data'] as Map),
        );
      }
    });
    try {
      ws.sendToClient(session.socket, {
        'type': 'flow_browser_request',
        'requestId': id,
        'operation': operation,
        'target': target,
        'parameters': parameters,
      });
      return await completer.future.timeout(
        Duration(seconds: operation == 'pick' ? 65 : 20),
        onTimeout: () => throw TimeoutException(
          'Browser $operation timed out. Check the extension connection and page permissions.',
        ),
      );
    } finally {
      await subscription.cancel();
    }
  }

  Future<List<Map<String, dynamic>>> listTabs() async {
    final sessions = ws.extensionSessions
        .where((s) => s.extensionId != null)
        .toList();
    if (sessions.isEmpty) {
      throw StateError(
        'No Flow Builder browser registered. Load Autonion Extension 1.0.2 '
        'or a compatible build, reload it in each browser and check the Agent connection.',
      );
    }
    final tabs = <Map<String, dynamic>>[];
    final errors = <String>[];
    for (final session in sessions) {
      try {
        final result = await request('tabs', {
          'browserId': session.extensionId,
        });
        for (final tab in result['tabs'] as List? ?? []) {
          tabs.add({
            ...Map<String, dynamic>.from(tab as Map),
            'browserId': session.extensionId,
            'browserName': session.extensionName,
          });
        }
      } catch (error) {
        errors.add(error.toString());
      }
    }
    if (tabs.isEmpty && errors.isNotEmpty) throw StateError(errors.join('\n'));
    return tabs;
  }
}
