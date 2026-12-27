import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../../core/services/logging_service.dart';
import '../models/desktop_flow_models.dart';

/// File-based persistence for Desktop flows.
///
/// Each flow is stored as a JSON file at `~/.autonion/flows/<id>.json`.
/// The service handles CRUD operations and provides lightweight manifests
/// for listing/syncing without loading full flow graphs.
class FlowStorageService {
  final LoggingService _log;
  final _changes = StreamController<String>.broadcast(sync: true);
  Stream<String> get changes => _changes.stream;
  late final Directory _flowsDir;
  final Directory? root;
  Future<void>? _initializing;

  FlowStorageService({required LoggingService log, this.root}) : _log = log;

  /// Ensure the flows directory exists. Called lazily on first operation.
  Future<void> _ensureInitialized() => _initializing ??= _initialize();

  Future<void> _initialize() async {
    final home =
        Platform.environment['USERPROFILE'] ??
        Platform.environment['HOME'] ??
        '.';
    _flowsDir = Directory(
      p.join(root?.path ?? p.join(home, '.autonion'), 'flows'),
    );

    if (!await _flowsDir.exists()) {
      await _flowsDir.create(recursive: true);
      _log.info('FlowStorage', 'Created flows directory: ${_flowsDir.path}');
    }
  }

  /// Path for a given flow ID.
  String _flowPath(String id) {
    if (id.isEmpty ||
        id == '.' ||
        id == '..' ||
        p.basename(id) != id ||
        id.contains(RegExp(r'[\\/:]'))) {
      throw const FormatException('Invalid flow ID');
    }
    return p.join(_flowsDir.path, '$id.json');
  }

  // A trigger refresh can hold a Windows read handle across an atomic
  // replacement. Rename/delete can then report access denied (5) as well
  // as sharing violation (32). Keep the retry bounded for permanent errors.
  Future<T> _retrySharingViolation<T>(
    Future<T> Function() operation, {
    bool replacingOrRemoving = false,
  }) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await operation();
      } on FileSystemException catch (error) {
        final code = error.osError?.errorCode;
        if (!Platform.isWindows ||
            (code != 32 && !(replacingOrRemoving && code == 5)) ||
            attempt >= 5) {
          rethrow;
        }
        await Future<void>.delayed(Duration(milliseconds: 10 << attempt));
      }
    }
  }

  /// Save a flow to disk. Updates `updatedAt` timestamp.
  Future<void> saveFlow(DesktopFlow flow) async {
    final invalid = flow.configurationError;
    if (invalid != null) throw FormatException(invalid);
    await _ensureInitialized();
    flow.updatedAt = DateTime.now();
    final file = File(_flowPath(flow.id));
    final json = const JsonEncoder.withIndent('  ').convert(flow.toJson());
    final temp = File('${file.path}.${const Uuid().v4()}.tmp');
    try {
      await temp.writeAsString(json, flush: true);
      await _retrySharingViolation(
        () => temp.rename(file.path),
        replacingOrRemoving: true,
      );
      _changes.add(flow.id);
    } finally {
      if (await temp.exists()) await temp.delete();
    }
    _log.info('FlowStorage', 'Saved flow: "${flow.name}" (${flow.id})');
  }

  /// Load a single flow by ID. Returns null if not found.
  Future<DesktopFlow?> loadFlow(String id) async {
    await _ensureInitialized();
    final file = File(_flowPath(id));
    if (!await file.exists()) {
      _log.warn('FlowStorage', 'Flow not found: $id');
      return null;
    }

    try {
      final content = await _retrySharingViolation(() => file.readAsString());
      final json = jsonDecode(content) as Map<String, dynamic>;
      return DesktopFlow.fromJson(json);
    } catch (e) {
      _log.error('FlowStorage', 'Failed to load flow $id: $e');
      return null;
    }
  }

  /// List all saved flows (full objects).
  Future<List<DesktopFlow>> listFlows() async {
    await _ensureInitialized();
    final flows = <DesktopFlow>[];

    if (!await _flowsDir.exists()) return flows;

    await for (final entity in _flowsDir.list()) {
      if (entity is File && entity.path.endsWith('.json')) {
        try {
          final content = await _retrySharingViolation(
            () => entity.readAsString(),
          );
          final json = jsonDecode(content) as Map<String, dynamic>;
          flows.add(DesktopFlow.fromJson(json));
        } on PathNotFoundException {
          // Deleting a flow triggers a refresh. Another deletion can finish
          // between listing this entry and reading its contents.
          continue;
        } catch (e) {
          _log.warn(
            'FlowStorage',
            'Skipping corrupt flow file: ${entity.path}: $e',
          );
        }
      }
    }

    // Sort by most recently updated first
    flows.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return flows;
  }

  /// Delete a flow by ID. Returns true if deleted, false if not found.
  Future<bool> deleteFlow(String id) async {
    await _ensureInitialized();
    final file = File(_flowPath(id));
    if (await file.exists()) {
      final flow = await loadFlow(id);
      await _retrySharingViolation(() => file.delete(), replacingOrRemoving: true);
      _changes.add(id);
      if (flow != null) await _deleteOwnedTemplates(id, flow);
      _log.info('FlowStorage', 'Deleted flow: $id');
      return true;
    }
    _log.warn('FlowStorage', 'Cannot delete — flow not found: $id');
    return false;
  }

  Future<void> _deleteOwnedTemplates(String id, DesktopFlow flow) async {
    final base = p.join(_flowsDir.parent.path, 'visual_templates');
    final dir = Directory(p.join(base, id));
    if (!await dir.exists() ||
        await FileSystemEntity.isLink(base) ||
        await FileSystemEntity.isLink(dir.path)) {
      return;
    }
    final remaining = (await listFlows())
        .expand((f) => f.nodes)
        .map((n) => n.templateImagePath)
        .whereType<String>()
        .toList();
    // A replacement has a new name. Earlier crops still belong to the
    // same flow, even after the original node has been removed.
    final referenced = flow.nodes
        .map((n) => n.templateImagePath)
        .whereType<String>()
        .toList();
    final generated = RegExp(
      r'^(?:[a-zA-Z0-9_-]+_)?[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}\.png$',
    );
    await for (final entry in dir.list(followLinks: false)) {
      if (entry is! File || p.extension(entry.path).toLowerCase() != '.png') {
        continue;
      }
      if (!generated.hasMatch(p.basename(entry.path)) &&
          !referenced.any((path) => p.equals(path, entry.path))) {
        continue;
      }
      if (remaining.any((path) => p.equals(path, entry.path))) continue;
      await entry.delete();
    }
    if (await dir.list().isEmpty) await dir.delete();
  }

  /// Check if a flow exists on disk.
  Future<bool> flowExists(String id) async {
    await _ensureInitialized();
    return File(_flowPath(id)).exists();
  }

  /// Return lightweight manifests for all flows (for sync to Android).
  Future<List<FlowManifest>> listFlowManifests() async {
    final flows = await listFlows();
    return flows.map((f) => FlowManifest.fromFlow(f)).toList();
  }

  // Templates travel inside the JSON. Never read a path supplied by an import.
  Future<Map<String, dynamic>> _portable(DesktopFlow flow) async {
    final json = flow.toJson()
      ..['trigger'] = flow.trigger.copyWith(armed: false).toJson();
    final templates = <String, String>{};
    for (final map in json['nodes'] as List) {
      map.remove('hasUnlockPassword');
      final path = map.remove('templateImagePath') as String?;
      if (path == null || path.isEmpty) continue;
      final bytes = await File(path).readAsBytes();
      await _checkTemplate(bytes);
      templates[map['id'] as String] = base64Encode(bytes);
    }
    if (templates.isNotEmpty) json['templatePngs'] = templates;
    return json;
  }

  Future<void> _checkTemplate(Uint8List bytes) async {
    const png = [137, 80, 78, 71, 13, 10, 26, 10];
    if (bytes.length < 33 ||
        !png.asMap().entries.every((e) => bytes[e.key] == e.value)) {
      throw const FormatException('Invalid visual template PNG');
    }
    final header = ByteData.sublistView(bytes);
    final width = header.getUint32(16), height = header.getUint32(20);
    if (width < 1 ||
        height < 1 ||
        width * height > 64000000 ||
        header.getUint32(bytes.length - 8) != 0x49454e44) {
      throw const FormatException(
        'Invalid visual template PNG dimensions or data.',
      );
    }
    try {
      final codec = await ui.instantiateImageCodec(bytes);
      try {
        final frame = await codec.getNextFrame();
        frame.image.dispose();
      } finally {
        codec.dispose();
      }
    } catch (_) {
      throw const FormatException(
        'Invalid visual template PNG. Choose a readable image.',
      );
    }
  }

  Future<DesktopFlow> _restoreCopy(
    Map<String, dynamic> json, {
    Future<Uint8List?> Function(String)? replaceTemplate,
  }) async {
    final original = DesktopFlow.fromJson(json);
    final invalid = original.configurationError;
    if (invalid != null) throw FormatException(invalid);
    final copy = DesktopFlow(
      name: original.name,
      description: original.description,
      version: original.version,
      tags: original.tags,
      trigger: original.trigger.copyWith(armed: false),
    );
    final images = <String, Uint8List>{};
    final templates = json['templatePngs'] as Map? ?? const {};
    final ids = <String, String>{};
    final dir = Directory(
      p.join(_flowsDir.parent.path, 'visual_templates', copy.id),
    );
    for (final node in original.nodes) {
      if (ids.containsKey(node.id)) {
        throw const FormatException('Duplicate node ID');
      }
      final id = const Uuid().v4();
      ids[node.id] = id;
      final clone = DesktopFlowNode.fromJson({
        ...node.toJson(),
        'id': id,
        'hasUnlockPassword': false,
        'templateImagePath': null,
      });
      final encoded = templates[node.id] as String?;
      if (node.nodeType == DesktopFlowNodeType.visualTrigger &&
          (encoded != null || node.templateImagePath?.isNotEmpty == true)) {
        final bytes = encoded != null
            ? base64Decode(encoded)
            : await replaceTemplate?.call(node.label);
        if (bytes == null) {
          throw const FormatException(
            'This flow is missing a visual template. Choose a replacement PNG or export it again.',
          );
        }
        await _checkTemplate(bytes);
        images[id] = bytes;
        clone.templateImagePath = p.join(dir.path, '$id.png');
      }
      copy.nodes.add(clone);
    }
    for (final edge in original.edges) {
      copy.edges.add(
        DesktopFlowEdge.fromJson({
          ...edge.toJson(),
          'fromNodeId': ids[edge.fromNodeId]!,
          'toNodeId': ids[edge.toNodeId]!,
        }),
      );
    }
    if (images.isNotEmpty) {
      await dir.create(recursive: true);
      for (final image in images.entries) {
        await File(
          p.join(dir.path, '${image.key}.png'),
        ).writeAsBytes(image.value, flush: true);
      }
    }
    return copy;
  }

  /// Duplicate an existing flow with a new ID and name.
  Future<DesktopFlow?> duplicateFlow(String id, {String? newName}) async {
    final original = await loadFlow(id);
    if (original == null) return null;

    final duplicate = await _restoreCopy(await _portable(original));
    duplicate.name = newName ?? '${original.name} (Copy)';

    await saveFlow(duplicate);
    _log.info(
      'FlowStorage',
      'Duplicated flow "${original.name}" → "${duplicate.name}"',
    );
    return duplicate;
  }

  /// Export a flow to a file at the given path.
  Future<bool> exportFlowToFile(String id, String filePath) async {
    final flow = await loadFlow(id);
    if (flow == null) {
      _log.warn('FlowStorage', 'Cannot export — flow not found: $id');
      return false;
    }

    try {
      final json = const JsonEncoder.withIndent(
        '  ',
      ).convert(await _portable(flow));
      final file = File(filePath);
      await file.writeAsString(json);
      _log.info('FlowStorage', 'Exported flow "${flow.name}" to: $filePath');
      return true;
    } catch (e) {
      _log.error('FlowStorage', 'Failed to export flow: $e');
      return false;
    }
  }

  /// Import a flow from a JSON file. Assigns a new ID to avoid collisions.
  Future<DesktopFlow?> importFlowFromFile(
    String filePath, {
    void Function(String)? onError,
    Future<Uint8List?> Function(String)? replaceTemplate,
  }) async {
    await _ensureInitialized();

    try {
      final file = File(filePath);
      if (!await file.exists()) {
        _log.warn('FlowStorage', 'Import file not found: $filePath');
        return null;
      }

      final content = await file.readAsString();
      final json = jsonDecode(content) as Map<String, dynamic>;
      final newFlow = await _restoreCopy(
        json,
        replaceTemplate: replaceTemplate,
      );
      await saveFlow(newFlow);
      _log.info(
        'FlowStorage',
        'Imported flow "${newFlow.name}" from: $filePath',
      );
      return newFlow;
    } catch (e) {
      _log.error('FlowStorage', 'Failed to import flow: $e');
      onError?.call(e is FormatException ? e.message : 'Invalid flow file.');
      return null;
    }
  }

  /// Create a flow from AI action history (cross-device "Save as Flow").
  ///
  /// Converts a list of action maps (from DesktopAgentService._history)
  /// into a proper DesktopFlow with auto-layout and edge wiring.
  Future<DesktopFlow?> createFlowFromActionHistory(
    String flowName,
    List<Map<String, dynamic>> actionHistory, {
    void Function(String)? onWarning,
  }) async {
    await _ensureInitialized();

    try {
      final nodes = <DesktopFlowNode>[];
      final edges = <DesktopFlowEdge>[];

      // ── Start node ──
      const startX = 9900.0;
      const startY = 10000.0;
      const hSpacing = 250.0;

      final startNode = DesktopFlowNode(
        nodeType: DesktopFlowNodeType.start,
        label: 'Start',
        x: startX,
        y: startY,
      );
      nodes.add(startNode);

      // ── Pre-process: merge common AI action patterns ──
      // The AI uses hotkey+type+hotkey sequences to launch apps and
      // type+hotkey sequences to enter commands. These are fragile as
      // individual flow nodes — merge them into purpose-built node types.
      var skipped = 0;
      final mergedActions = _preprocessActionHistory(
        actionHistory,
        () => skipped++,
      );

      String previousNodeId = startNode.id;
      int actionIndex = 0;

      for (final entry in mergedActions) {
        final actionMap = entry['action'] as Map<String, dynamic>?;
        if (actionMap == null) continue;

        final type =
            (actionMap['type'] ?? actionMap['action'])?.toString() ?? '';
        if (type == 'done' || type == 'needs_browser') {
          continue; // Skip non-actionable entries
        }

        final thought =
            entry['thought']?.toString() ?? actionMap['thought']?.toString();
        if (type == 'wait' && actionMap['durationMs'] != null) {
          final duration = _asDouble(actionMap['durationMs']);
          if (duration == null ||
              !duration.isFinite ||
              duration < 0 ||
              duration != duration.truncateToDouble()) {
            onWarning?.call(
              'A recorded delay must be a whole number of milliseconds, zero or greater.',
            );
            return null;
          }
        }
        if (type == 'click' || type == 'double_click') {
          final button = (actionMap['button'] ?? 'left')
              .toString()
              .toLowerCase();
          if (!const {'left', 'right', 'middle'}.contains(button)) {
            onWarning?.call('Unsupported recorded mouse button "$button".');
            return null;
          }
        }
        if (type == 'scroll' && _targetFromAction(actionMap) == null) {
          onWarning?.call(
            'Scroll has no recorded position. Select a scroll target and record this action again.',
          );
          return null;
        }
        final node = _actionToFlowNode(
          actionMap,
          type,
          thought,
          actionIndex,
          startX,
          startY,
          hSpacing,
        );
        if (node == null) {
          skipped++;
          continue;
        }

        nodes.add(node);
        edges.add(
          DesktopFlowEdge.create(
            fromNodeId: previousNodeId,
            toNodeId: node.id,
            label: 'success',
          ),
        );
        previousNodeId = node.id;
        actionIndex++;
      }

      if (actionIndex == 0) {
        _log.warn('FlowStorage', 'No completed actions could be saved.');
        return null;
      }

      // ── Done node ──
      final doneNode = DesktopFlowNode(
        nodeType: DesktopFlowNodeType.done,
        label: 'Done',
        x: startX + (actionIndex + 1) * hSpacing,
        y: startY,
      );
      nodes.add(doneNode);
      edges.add(
        DesktopFlowEdge.create(
          fromNodeId: previousNodeId,
          toNodeId: doneNode.id,
          label: 'success',
        ),
      );

      final warning =
          'Review before running. Skipped $skipped failed or unconfirmed action(s).';
      if (skipped > 0) onWarning?.call(warning);
      final flow = DesktopFlow(
        name: flowName,
        description: skipped == 0
            ? 'Generated from AI prompt execution'
            : warning,
        nodes: nodes,
        edges: edges,
        tags: ['ai-generated'],
      );

      await saveFlow(flow);
      _log.info(
        'FlowStorage',
        'Created flow "$flowName" from ${actionHistory.length} AI actions '
            '(${mergedActions.length} after merge → $actionIndex flow nodes)',
      );
      return flow;
    } catch (e) {
      _log.error('FlowStorage', 'Failed to create flow from actions: $e');
      return null;
    }
  }

  /// Convert a single action map into a DesktopFlowNode.
  DesktopFlowNode? _actionToFlowNode(
    Map<String, dynamic> actionMap,
    String type,
    String? thought,
    int index,
    double startX,
    double startY,
    double hSpacing,
  ) {
    final x = startX + (index + 1) * hSpacing;
    final y = startY;
    final settleDelayMs = _settleDelayForAction(type, actionMap);

    switch (type) {
      case 'click':
        final button = (actionMap['button'] ?? 'left').toString().toLowerCase();
        return DesktopFlowNode(
          nodeType: button == 'right'
              ? DesktopFlowNodeType.rightClick
              : DesktopFlowNodeType.click,
          clickButton: button == 'right' ? 'left' : button,
          label: thought ?? (button == 'right' ? 'Right Click' : 'Click'),
          x: x,
          y: y,
          target: _targetFromAction(actionMap),
          settleDelayMs: settleDelayMs,
        );
      case 'double_click':
        return DesktopFlowNode(
          nodeType: DesktopFlowNodeType.doubleClick,
          clickButton: (actionMap['button'] ?? 'left').toString().toLowerCase(),
          label: thought ?? 'Double Click',
          x: x,
          y: y,
          target: _targetFromAction(actionMap),
          settleDelayMs: settleDelayMs,
        );
      case 'right_click':
        return DesktopFlowNode(
          nodeType: DesktopFlowNodeType.rightClick,
          label: thought ?? 'Right Click',
          x: x,
          y: y,
          target: _targetFromAction(actionMap),
          settleDelayMs: settleDelayMs,
        );
      case 'type':
        final typeTarget = _targetFromAction(actionMap);
        return DesktopFlowNode(
          nodeType: DesktopFlowNodeType.typeText,
          label: thought ?? 'Type Text',
          x: x,
          y: y,
          text: actionMap['text']?.toString(),
          target: typeTarget,
          // When the AI typed without a target, it typed into whatever was
          // focused (e.g. a terminal/CMD window). Disable auto-detect to
          // preserve that behaviour — UIA auto-detection would scan for
          // standard edit controls and potentially click an unrelated field.
          autoDetectInput: typeTarget != null,
          replaceText: actionMap['replace'] == true,
          postAction: _nonEmpty(actionMap['_postAction']),
          settleDelayMs: settleDelayMs,
        );
      case 'drag':
        final path = DesktopFlowNode.parseDragPath(actionMap['path']);
        final startDragX = _asInt(path?.first['x'] ?? actionMap['x']);
        final startDragY = _asInt(path?.first['y'] ?? actionMap['y']);
        final endDragX = _asInt(path?.last['x'] ?? actionMap['endX']);
        final endDragY = _asInt(path?.last['y'] ?? actionMap['endY']);
        if (startDragX == null ||
            startDragY == null ||
            endDragX == null ||
            endDragY == null) {
          return null;
        }
        return DesktopFlowNode(
          nodeType: DesktopFlowNodeType.swipe,
          label: thought ?? 'Drag',
          x: x,
          y: y,
          swipeButton: _nonEmpty(actionMap['button']),
          swipePath: path,
          swipeStartX: startDragX,
          swipeStartY: startDragY,
          swipeEndX: endDragX,
          swipeEndY: endDragY,
          swipeDuration: (_asInt(actionMap['durationMs']) ?? 500).clamp(
            100,
            5000,
          ),
          settleDelayMs: settleDelayMs,
        );
      case 'scroll':
        return DesktopFlowNode(
          nodeType: DesktopFlowNodeType.scroll,
          label: thought ?? 'Scroll',
          x: x,
          y: y,
          target: _targetFromAction(actionMap),
          scrollDirection: actionMap['direction']?.toString() ?? 'down',
          scrollMode: actionMap['scrollDistancePx'] != null
              ? 'distance'
              : 'wheel',
          scrollDistanceSource: actionMap['scrollDistancePx'] != null
              ? 'custom'
              : 'arrow',
          scrollDistance: _asDouble(actionMap['scrollDistancePx']),
          // Recorded desktop actions use 120 wheel units per click.
          scrollAmount: ((_asInt(actionMap['amount']) ?? 600).abs() / 120)
              .round()
              .clamp(1, 20),
          settleDelayMs: settleDelayMs,
        );
      case 'hotkey':
        final keys =
            (actionMap['keys'] as List<dynamic>?)
                ?.map((k) => k.toString())
                .where((k) => k.isNotEmpty)
                .toList() ??
            [];
        if (keys.isEmpty) return null;
        return DesktopFlowNode(
          nodeType: DesktopFlowNodeType.keyboard,
          label: thought ?? 'Keyboard: ${keys.join('+')}',
          x: x,
          y: y,
          keyboardConfig: KeyboardNodeConfig(keys: keys),
          settleDelayMs: settleDelayMs,
        );
      case 'wait':
        // Match the desktop driver's default and maximum without stacking
        // a second settling pause onto an explicit wait.
        final delayMs = (_asDouble(actionMap['durationMs']) ?? 1000)
            .clamp(0, 10000)
            .toInt();
        return DesktopFlowNode(
          nodeType: DesktopFlowNodeType.delay,
          label: thought ?? 'Wait',
          x: x,
          y: y,
          delayMs: delayMs,
          settleDelayMs: 0,
        );
      case 'launch_app':
        return DesktopFlowNode(
          nodeType: DesktopFlowNodeType.launchApp,
          label: thought ?? 'Launch App',
          x: x,
          y: y,
          appName: _nonEmpty(actionMap['appName']),
          appPath: _nonEmpty(actionMap['appPath']),
          settleDelayMs: settleDelayMs,
        );
      case 'take_screenshot':
        return DesktopFlowNode(
          nodeType: DesktopFlowNodeType.screenshot,
          label: thought ?? 'Screenshot',
          x: x,
          y: y,
          settleDelayMs: settleDelayMs,
        );
      default:
        _log.warn('FlowStorage', 'Skipping unsupported AI action: $type');
        return null;
    }
  }

  int _settleDelayForAction(String type, Map<String, dynamic> actionMap) {
    switch (type) {
      case 'launch_app':
        return 2500;
      case 'hotkey':
        final keys =
            (actionMap['keys'] as List<dynamic>?)
                ?.map((k) => k.toString().toLowerCase())
                .toList() ??
            [];
        if (keys.contains('enter') || keys.contains('return')) return 1800;
        if (keys.contains('win') || keys.contains('super')) return 700;
        return 500;
      case 'click':
      case 'double_click':
      case 'right_click':
      case 'drag':
        return 700;
      case 'type':
      case 'scroll':
      case 'take_screenshot':
        return 500;
      default:
        return 200;
    }
  }

  /// Build a UITargetSelector from an action's recorded target snapshot.
  ///
  /// AI execution resolves target ids against a live accessibility snapshot.
  /// A saved flow needs more durable data, so prefer recorded UIA attributes
  /// with spatial hints, then coordinates, and only then the ephemeral id.
  UITargetSelector? _targetFromAction(Map<String, dynamic> actionMap) {
    final xVal = _asDouble(actionMap['x']);
    final yVal = _asDouble(actionMap['y']);
    final name = _nonEmpty(actionMap['targetName']);
    final automationId = _nonEmpty(actionMap['targetAutomationId']);
    final className = _nonEmpty(actionMap['targetClassName']);
    final role = _nonEmpty(actionMap['targetRole']);
    final controlType = _nonEmpty(actionMap['targetControlType']);
    final hintValue = _nonEmpty(actionMap['targetHintValue']);

    if (name != null || automationId != null || className != null) {
      return UITargetSelector.fromAttributes(
        automationId: automationId,
        className: className,
        name: name,
        role: role,
        controlType: controlType,
        hintX: _asDouble(actionMap['targetHintX']) ?? xVal,
        hintY: _asDouble(actionMap['targetHintY']) ?? yVal,
        hintWidth: _asDouble(actionMap['targetHintWidth']),
        hintHeight: _asDouble(actionMap['targetHintHeight']),
        hintValue: hintValue,
      );
    }

    if (xVal != null && yVal != null) {
      return UITargetSelector.coordinate(xVal, yVal);
    }

    final stableId = _nonEmpty(actionMap['targetStableId']);
    if (stableId != null) {
      return UITargetSelector.fromStableId(stableId);
    }

    return null;
  }

  static double? _asDouble(dynamic value) {
    if (value is int) return value.toDouble();
    if (value is double) return value;
    if (value is num) return value.toDouble();
    return double.tryParse(value?.toString() ?? '');
  }

  static int? _asInt(dynamic value) {
    if (value is int) return value;
    if (value is num) return value.round();
    return int.tryParse(value?.toString() ?? '');
  }

  static String? _nonEmpty(dynamic value) {
    final text = value?.toString().trim();
    if (text == null || text.isEmpty || text == 'null') return null;
    return text;
  }

  // ═══════════════════════════════════════════════════════════════════
  //  AI ACTION HISTORY PRE-PROCESSING
  // ═══════════════════════════════════════════════════════════════════

  /// Pre-process the raw AI action history to detect and merge common
  /// multi-step patterns into single, more robust flow nodes.
  ///
  /// Patterns detected:
  /// 1. **App Launch**: hotkey(['win']) → type(name) → hotkey(['enter'])
  ///    Merged into a single `launch_app` action.
  /// 2. **Type-then-Enter/Tab**: type(text) → hotkey(['enter'/'tab'])
  ///    Merged into a single `type` action with `_postAction` metadata.
  List<Map<String, dynamic>> _preprocessActionHistory(
    List<Map<String, dynamic>> raw,
    void Function() onSkipped,
  ) {
    // Older clients sent bare actions. For histories carrying outcomes, avoid
    // replaying failed attempts or steps recorded just before cancellation.
    final hasResults = raw.any(
      (entry) => entry['action'] is Map && entry['result'] != null,
    );
    final actionable = <Map<String, dynamic>>[];
    final merged = <Map<String, dynamic>>[];
    for (final entry in raw) {
      final actionMap = entry['action'] as Map<String, dynamic>?;
      if (actionMap == null) continue;
      final type = (actionMap['type'] ?? actionMap['action'])?.toString() ?? '';
      if (type.isEmpty) continue;
      if (type == 'done' || type == 'needs_browser') continue;
      final result = entry['result'];
      final status = result is Map
          ? result['status']?.toString().toLowerCase()
          : null;
      if (hasResults &&
          (!const {
                'executed',
                'verified',
                'success',
                'completed',
                'ok',
              }.contains(status) ||
              (result is Map && result['success'] == false))) {
        onSkipped();
        // Do not merge gestures across a failed or cancelled attempt.
        merged.addAll(_mergeActions(actionable));
        actionable.clear();
        continue;
      }
      if (type == 'scroll' &&
          result is Map &&
          _targetFromAction(actionMap) == null &&
          result['targetX'] is num &&
          result['targetY'] is num) {
        actionable.add({
          ...entry,
          'action': <String, dynamic>{
            ...actionMap,
            'x': result['targetX'],
            'y': result['targetY'],
          },
        });
      } else {
        actionable.add(entry);
      }
    }
    merged.addAll(_mergeActions(actionable));
    return merged;
  }

  List<Map<String, dynamic>> _mergeActions(
    List<Map<String, dynamic>> actionable,
  ) {
    final merged = <Map<String, dynamic>>[];
    int i = 0;

    while (i < actionable.length) {
      final entry = actionable[i];
      final actionMap = entry['action'] as Map<String, dynamic>;
      final type = (actionMap['type'] ?? actionMap['action'])?.toString() ?? '';

      // ── Pattern 1: App Launch ──
      // hotkey(['win']) → type(appName) → hotkey(['enter'])
      if (type == 'hotkey' &&
          _isWinKeyOnly(actionMap) &&
          i + 2 < actionable.length) {
        final next = actionable[i + 1];
        final nextAction = next['action'] as Map<String, dynamic>;
        final nextType =
            (nextAction['type'] ?? nextAction['action'])?.toString() ?? '';

        // An explicit destination means this was a field edit. Preserve
        // the Win key and the selected field when replaying that history.
        if (nextType == 'type' &&
            _targetFromAction(nextAction) == null &&
            _nonEmpty(nextAction['targetRole']) == null &&
            _nonEmpty(nextAction['targetControlType']) == null) {
          final afterNext = actionable[i + 2];
          final afterAction = afterNext['action'] as Map<String, dynamic>;
          final afterType =
              (afterAction['type'] ?? afterAction['action'])?.toString() ?? '';

          if (afterType == 'hotkey' && _isEnterOnly(afterAction)) {
            // Merge all three into a launch_app action.
            final appName = nextAction['text']?.toString() ?? '';
            _log.info(
              'FlowStorage',
              'Merging Win→Type→Enter into launch_app: "$appName"',
            );
            merged.add({
              'thought': 'Launch $appName',
              'action': <String, dynamic>{
                'type': 'launch_app',
                'appName': appName,
              },
            });
            i += 3; // Skip all three entries
            continue;
          }
        }
      }

      // ── Pattern 2: Type-then-Enter/Tab ──
      // type(text) → hotkey(['enter']) or hotkey(['tab'])
      if (type == 'type' && i + 1 < actionable.length) {
        final next = actionable[i + 1];
        final nextAction = next['action'] as Map<String, dynamic>;
        final nextType =
            (nextAction['type'] ?? nextAction['action'])?.toString() ?? '';

        if (nextType == 'hotkey') {
          final postKey = _singlePostActionKey(nextAction);
          if (postKey != null) {
            // Merge type + hotkey into a single type with _postAction.
            final mergedAction = Map<String, dynamic>.from(actionMap);
            mergedAction['_postAction'] = postKey;
            _log.info(
              'FlowStorage',
              'Merging Type+Hotkey($postKey) into typeText with postAction',
            );
            merged.add({'thought': entry['thought'], 'action': mergedAction});
            i += 2; // Skip both entries
            continue;
          }
        }
      }

      // No pattern matched — keep the entry as-is.
      merged.add(entry);
      i++;
    }

    return merged;
  }

  /// True if the hotkey action is Win key only (opening Start menu).
  bool _isWinKeyOnly(Map<String, dynamic> actionMap) {
    final keys = (actionMap['keys'] as List<dynamic>?)
        ?.map((k) => k.toString().toLowerCase())
        .where((k) => k.isNotEmpty)
        .toList();
    if (keys == null || keys.length != 1) return false;
    return keys.first == 'win' || keys.first == 'super';
  }

  /// True if the hotkey action is Enter only.
  bool _isEnterOnly(Map<String, dynamic> actionMap) {
    final keys = (actionMap['keys'] as List<dynamic>?)
        ?.map((k) => k.toString().toLowerCase())
        .where((k) => k.isNotEmpty)
        .toList();
    if (keys == null || keys.length != 1) return false;
    return keys.first == 'enter' || keys.first == 'return';
  }

  /// If the hotkey is a single post-action key (enter or tab), return it.
  /// Returns null for multi-key combos or non-post-action keys.
  String? _singlePostActionKey(Map<String, dynamic> actionMap) {
    final keys = (actionMap['keys'] as List<dynamic>?)
        ?.map((k) => k.toString().toLowerCase())
        .where((k) => k.isNotEmpty)
        .toList();
    if (keys == null || keys.length != 1) return null;
    final key = keys.first;
    if (key == 'enter' || key == 'return') return 'enter';
    if (key == 'tab') return 'tab';
    return null;
  }
}
