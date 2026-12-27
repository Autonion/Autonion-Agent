import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../../core/services/logging_service.dart';
import '../models/screen_state.dart';
import '../models/desktop_flow_models.dart';
import 'flow_execution_service.dart';
import 'flow_storage_service.dart';
import 'python_bridge_service.dart';

/// Monitors saved, explicitly activated triggers while the desktop Agent is open.
/// All paths share the manual runner and its Stop button. Never queue input for
/// later when another flow is running or when an observation is stale.
class FlowTriggerService extends ChangeNotifier {
  FlowTriggerService({
    required this.storage,
    required this.execution,
    required this.bridge,
    required this.log,
  });

  final FlowStorageService storage;
  final FlowExecutionService execution;
  final PythonBridgeService bridge;
  final LoggingService log;

  final _active = <String, DesktopFlow>{};
  final _visible = <String>{};
  final _paused = <String>{};
  final _intervals = <String, Timer>{};
  final _errors = <String, String>{};
  String? issue(String id) => _errors[id];
  Timer? _poll;
  StreamSubscription<String>? _changes;
  bool _observing = false, _binding = false, _bound = false;
  bool _discardHotkeys = true;
  int _revision = 0;
  DateTime _nextScreen = DateTime(0);

  // Windows MOD_* values and virtual key codes. No keyboard hook or key log.
  static ({int modifiers, int vk})? shortcut(String? combo) {
    if (combo == null) return null;
    final parts = combo.toLowerCase().split('+').map((p) => p.trim()).toList();
    final key = parts.removeLast();
    int modifiers = 0;
    for (final part in parts) {
      final bit = const {'ctrl': 2, 'shift': 4, 'alt': 1, 'win': 8}[part];
      if (bit == null || modifiers & bit != 0) return null;
      modifiers |= bit;
    }
    if (modifiers == 0) return null;
    if (RegExp(r'^[a-z0-9]$').hasMatch(key)) {
      return (modifiers: modifiers, vk: key.toUpperCase().codeUnitAt(0));
    }
    if (RegExp(r'^f([1-9]|1[01])$').hasMatch(key)) {
      return (modifiers: modifiers, vk: 111 + int.parse(key.substring(1)));
    }
    return null;
  }

  static String? validate(FlowTrigger t) {
    if (!t.automatic) return null;
    switch (t.type) {
      case FlowTriggerType.hotkey:
        if (!Platform.isWindows) return 'Global shortcuts require Windows.';
        if (shortcut(t.hotkeyCombo) == null) {
          return 'Use Ctrl, Alt, Shift or Win with a letter, digit or F1 to F11.';
        }
      case FlowTriggerType.scheduled:
        if ((t.scheduleIntervalMs ?? 0) < 1000) {
          return 'Choose an interval of at least 1000 ms.';
        }
      case FlowTriggerType.elementAppear:
        if (t.elementMatch?.isDesktopSelector != true) {
          return 'Choose a desktop element to watch.';
        }
      case FlowTriggerType.manual:
        break;
    }
    return null;
  }

  Future<void> start() async {
    if (_changes != null) return;
    execution.addListener(_onExecution);
    _changes = storage.changes.listen((id) {
      _remove(id);
      _paused.remove(id);
      _errors.remove(id);
      unawaited(_reload());
    });
    await _reload();
  }

  void _onExecution() {
    if (execution.isRunning) _discardHotkeys = true;
  }

  void _remove(String id) {
    _intervals.remove(id)?.cancel();
    _visible.remove(id);
    _active.remove(id);
  }

  void _issue(String id, String? message) {
    if (_errors[id] == message) return;
    if (message == null) {
      _errors.remove(id);
    } else {
      _errors[id] = message;
      log.warn('FlowTrigger', '$id $message');
    }
    notifyListeners();
  }

  Future<void> _reload() async {
    final revision = ++_revision;
    try {
      final flows = await storage.listFlows();
      if (revision != _revision || _changes == null) return;
      final ids = flows.map((f) => f.id).toSet();
      for (final id in _active.keys.toList()) {
        if (!ids.contains(id)) _remove(id);
      }
      for (final f in flows) {
        final t = f.trigger;
        if (_active.containsKey(f.id) ||
            !t.automatic ||
            _paused.contains(f.id)) {
          continue;
        }
        final invalid = validate(t);
        if (invalid != null) {
          _issue(f.id, invalid);
          continue;
        }
        _active[f.id] = f;
        if (t.type == FlowTriggerType.scheduled) {
          _intervals[f.id] = Timer.periodic(
            Duration(milliseconds: t.scheduleIntervalMs!),
            (_) => unawaited(_fire(f)),
          );
        }
      }
      _configurePolling();
      notifyListeners();
    } catch (error) {
      log.error('FlowTrigger', 'Could not load triggers: $error');
    }
  }

  bool _has(FlowTriggerType type) =>
      _active.values.any((f) => f.trigger.type == type);
  void _configurePolling() {
    _poll?.cancel();
    final keys = _has(FlowTriggerType.hotkey);
    if (keys || _has(FlowTriggerType.elementAppear) || _bound) {
      _poll = Timer.periodic(
        Duration(milliseconds: keys ? 200 : 1000),
        (_) => _tick(),
      );
      _tick();
    }
  }

  void _tick() {
    if (_changes == null || execution.isRunning) return;
    final revision = _revision;
    if (!_binding && (_bound || _has(FlowTriggerType.hotkey))) {
      unawaited(_keys(revision));
    }
    if (!_observing &&
        _has(FlowTriggerType.elementAppear) &&
        !DateTime.now().isBefore(_nextScreen)) {
      _nextScreen = DateTime.now().add(const Duration(seconds: 1));
      unawaited(_screen(revision));
    }
  }

  Future<void> _screen(int revision) async {
    _observing = true;
    try {
      final screen = ScreenState.fromJson(
        await bridge.sendCommand('observe_flow_target'),
      );
      if (_changes == null ||
          _revision != revision ||
          execution.isRunning ||
          screen.activeWindowProcessId == pid ||
          screen.activeWindowIsSystemSurface ||
          screen.activeWindowSource != 'foreground') {
        return;
      }
      for (final flow in _active.values.toList()) {
        if (flow.trigger.type != FlowTriggerType.elementAppear) continue;
        if (_errors[flow.id]?.startsWith('Element observation') == true) {
          _issue(flow.id, null);
        }
        final found =
            execution.visibleTarget(
              screen.elements,
              flow.trigger.elementMatch,
            ) !=
            null;
        if (!found) {
          if (screen.observationComplete) _visible.remove(flow.id);
        } else if (!_visible.contains(flow.id) &&
            !execution.isRunning &&
            identical(_active[flow.id], flow)) {
          // Only latch an accepted run. If two targets appear together, the
          // next idle poll rechecks the second target against a fresh screen.
          _visible.add(flow.id);
          unawaited(_fire(flow));
        }
      }
    } catch (error) {
      if (_changes == null || revision != _revision) return;
      for (final flow in _active.values) {
        if (flow.trigger.type == FlowTriggerType.elementAppear) {
          _issue(flow.id, 'Element observation unavailable. Retrying.');
        }
      }
      log.warn('FlowTrigger', 'Element observation failed: $error');
      _nextScreen = DateTime.now().add(const Duration(seconds: 5));
    } finally {
      _observing = false;
    }
  }

  Future<void> _keys(int revision) async {
    _binding = true;
    final shortcuts = <Map<String, dynamic>>[];
    for (final flow in _active.values) {
      if (flow.trigger.type != FlowTriggerType.hotkey) continue;
      final key = shortcut(flow.trigger.hotkeyCombo)!;
      shortcuts.add({'id': flow.id, 'modifiers': key.modifiers, 'vk': key.vk});
    }
    try {
      _bound = shortcuts.isNotEmpty;
      final result = await bridge.sendCommand('flow_hotkeys', {
        'bindings': shortcuts,
      });
      if (_changes == null || _revision != revision || execution.isRunning) {
        return;
      }
      final conflicts = result['conflicts'] as List;
      for (final shortcut in shortcuts) {
        final id = shortcut['id'] as String;
        if (conflicts.contains(id)) {
          _issue(id, 'Shortcut unavailable. Choose a different combination.');
        } else if (_errors[id]?.startsWith('Shortcut') == true) {
          _issue(id, null);
        }
      }
      final f = _active[result['pressed']];
      if (!_discardHotkeys &&
          f != null &&
          f.trigger.type == FlowTriggerType.hotkey) {
        unawaited(_fire(f));
      }
      _discardHotkeys = execution.isRunning;
      if (!_bound) _configurePolling();
    } catch (error) {
      if (_changes == null || revision != _revision) return;
      log.warn('FlowTrigger', 'Shortcut registration failed: $error');
      for (final item in shortcuts) {
        _issue(
          item['id'],
          'Shortcut registration failed. Check the desktop driver.',
        );
      }
      await Future<void>.delayed(const Duration(seconds: 3));
    } finally {
      _binding = false;
    }
  }

  Future<void> _fire(DesktopFlow flow) async {
    if (_changes == null ||
        execution.isRunning ||
        !identical(_active[flow.id], flow)) {
      return;
    }
    log.info('FlowTrigger', '${flow.trigger.type.name} started "${flow.name}"');
    try {
      final result = await execution.executeFlow(flow);
      if (_changes == null || !identical(_active[flow.id], flow)) return;
      if (!result.success) {
        _pause(flow, result.errorMessage ?? 'Execution failed');
      }
    } catch (error) {
      if (_changes != null && identical(_active[flow.id], flow)) {
        _pause(flow, error.toString());
      }
    }
  }

  void _pause(DesktopFlow flow, String reason) {
    _paused.add(flow.id);
    _remove(flow.id);
    _issue(
      flow.id,
      'Paused for this session. $reason. Save the flow to resume.',
    );
    _configurePolling();
  }

  @override
  void dispose() {
    execution.removeListener(_onExecution);
    _changes?.cancel();
    _changes = null;
    _revision++;
    _poll?.cancel();
    for (final timer in _intervals.values) {
      timer.cancel();
    }
    if (_bound && bridge.isReady) {
      unawaited(
        bridge
            .sendCommand('flow_hotkeys', {'bindings': []})
            .then<void>((_) {}, onError: (Object _) {}),
      );
    }
    super.dispose();
  }
}
