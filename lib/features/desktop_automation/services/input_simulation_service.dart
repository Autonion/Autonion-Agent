import 'dart:io';

import '../../../core/services/logging_service.dart';
import '../models/desktop_action.dart';
import 'python_bridge_service.dart';
import 'window_task.dart';

class InputSimulationService {
  final LoggingService _log;
  final PythonBridgeService _bridge;

  InputSimulationService({
    required LoggingService log,
    required PythonBridgeService bridge,
  }) : _log = log,
       _bridge = bridge;

  bool get supportsNotepad => Platform.isWindows;
  bool get supportsWindowTasks => Platform.isWindows;

  Future<Map<String, dynamic>> windowTask(WindowTask task) async {
    final result = await _bridge.sendCommand(task.kind, task.arguments);
    if (result is! Map<String, dynamic> || result['verified'] != true) {
      throw PythonBridgeException(
        'The requested window change could not be verified.',
      );
    }
    return result;
  }

  Future<Map<String, dynamic>> notepadDocument([
    Map<String, dynamic>? edit,
  ]) async {
    final reply = await _bridge.sendCommand('notepad_document', edit ?? {});
    if (reply is! Map<String, dynamic>) {
      throw PythonBridgeException('The editor returned no document state.');
    }
    return reply;
  }

  Future<Map<String, dynamic>> openApp(String name) async {
    final result = await _bridge.sendCommand('open_app', {'appName': name});
    if (result is! Map<String, dynamic> ||
        result['status'] != 'verified' ||
        result['window'] is! Map) {
      throw PythonBridgeException(
        'Native application window could not be verified.',
      );
    }
    return result;
  }

  Future<Map<String, dynamic>> execute(DesktopAction action) async {
    _log.info('InputService', 'Executing action: ${action.type}');

    final result = await _bridge.sendCommand('execute_action', {
      'type': action.type,
      if (action.requiredFocusId != null)
        'requiredFocusId': action.requiredFocusId,
      if (action.requiredWindowHandle != null)
        'requiredWindowHandle': action.requiredWindowHandle,
      if (action.swipePermit != null) 'swipePermit': action.swipePermit,
      'targetIndex': action.targetIndex,
      'targetStableId': action.targetStableId,
      'endTargetIndex': action.endTargetIndex,
      'endTargetStableId': action.endTargetStableId,
      'x': action.x,
      'y': action.y,
      'endX': action.endX,
      'endY': action.endY,
      'path': action.path,
      'text': action.text,
      'appName': action.appName,
      'appPath': action.appPath,
      'direction': action.direction,
      'amount': action.amount,
      if (action.scrollDistancePx != null)
        'scrollDistancePx': action.scrollDistancePx,
      if (action.scrollTarget != null) 'scrollTarget': action.scrollTarget,
      'keys': action.keys,
      'durationMs': action.durationMs,
      'button': action.button,
      'coordinateSpace': action.coordinateSpace,
      'replace': action.replace,
    });

    if (result is Map<String, dynamic>) {
      return result;
    }
    return {'status': 'executed', 'raw': result};
  }
}
