import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:io';
import 'package:uuid/uuid.dart';
import '../../browser_automation/services/flow_browser_service.dart';

import 'package:flutter/foundation.dart';

import '../../../core/services/logging_service.dart';
import '../models/desktop_flow_models.dart';
import 'input_simulation_service.dart';
import 'accessibility_tree_service.dart';
import 'python_bridge_service.dart';
import 'secure_credential_service.dart';
import '../models/automation_tier.dart';
import '../models/desktop_action.dart';
import '../models/screen_state.dart';
import '../models/ui_element.dart';

// ═══════════════════════════════════════════════════════════════════
//  PROGRESS & RESULT MODELS
// ═══════════════════════════════════════════════════════════════════

/// Reports step-by-step progress during flow execution.
class FlowStepProgress {
  final String flowId;
  final String
  status; // started, step_executing, step_completed, completed, failed
  final String message;
  final int currentStep;
  final int totalSteps;
  final String? nodeLabel;
  final String? nodeId;

  const FlowStepProgress({
    required this.flowId,
    required this.status,
    required this.message,
    required this.currentStep,
    required this.totalSteps,
    this.nodeLabel,
    this.nodeId,
  });

  Map<String, dynamic> toJson() => {
    'flowId': flowId,
    'status': status,
    'message': message,
    'currentStep': currentStep,
    'totalSteps': totalSteps,
    if (nodeLabel != null) 'nodeLabel': nodeLabel,
    if (nodeId != null) 'nodeId': nodeId,
  };
}

/// Final result after a flow completes (or fails).
class FlowExecutionResult {
  final bool success;
  final int stepsExecuted;
  final String? errorMessage;
  final Duration elapsed;

  const FlowExecutionResult({
    required this.success,
    required this.stepsExecuted,
    this.errorMessage,
    required this.elapsed,
  });
}

/// Window preparation belongs to the execution lifetime, not to a notifier
/// listener: native input must wait until Autonion has moved out of the way.
class _FlowWindowLifecycle {
  final Object owner;
  final Future<void> Function() prepare;
  final Future<void> Function() restore;

  const _FlowWindowLifecycle(this.owner, this.prepare, this.restore);
}

// ═══════════════════════════════════════════════════════════════════
//  FLOW EXECUTION SERVICE
// ═══════════════════════════════════════════════════════════════════

/// Executes a [DesktopFlow] step-by-step using the existing
/// [InputSimulationService] and [AccessibilityTreeService].
///
/// Traverses the flow graph from the Start node, following edges.
/// At each node, executes the mapped action, waits for a configurable
/// settle time, then follows the success edge. On failure, follows
/// the failure edge (if defined) or stops.
class FlowExecutionService extends ChangeNotifier {
  final InputSimulationService _input;
  final AccessibilityTreeService _a11y;
  final PythonBridgeService _bridge;
  final LoggingService _log;
  final SecureCredentialService _credentials;
  final FlowBrowserService? _browser;

  static const _targetResolveTimeout = Duration(seconds: 30);
  static const _targetResolvePollInterval = Duration(milliseconds: 300);

  bool _isRunning = false;
  bool _stopRequested = false;
  String? _currentFlowId;
  String? _currentRunId;
  String? get currentRunId => _currentRunId;
  FlowStepProgress? _currentProgress;

  /// Context variables populated during data iterator execution.
  /// Keys like 'current_item', 'current_index', 'total_items' are set
  /// per-iteration and can be referenced in downstream nodes via
  /// the `{{variable_name}}` syntax.
  int _actionCount = 0;
  int _plannedActions = 0;
  bool _isControl(DesktopFlowNode node) => const {
    DesktopFlowNodeType.start,
    DesktopFlowNodeType.done,
    DesktopFlowNodeType.dataIterator,
    DesktopFlowNodeType.repeat,
    DesktopFlowNodeType.conditional,
  }.contains(node.nodeType);

  final Map<String, String> _executionContext = {};
  final Set<String> _activeIterators = {};
  String? _lastActionDetail;
  _FlowWindowLifecycle? _windowLifecycle;
  bool _nativeScrollActive = false;
  Future<void>? _nativeScrollStop;

  bool _preferLastLaunchedApp = false;
  String? _activeLaunchedAppName;
  String? _activeLaunchedAppPath;

  bool get isRunning => _isRunning;
  bool get stopRequested => _stopRequested;
  String? get currentFlowId => _currentFlowId;
  FlowStepProgress? get currentProgress => _currentProgress;

  FlowExecutionService({
    required InputSimulationService input,
    required AccessibilityTreeService a11y,
    required PythonBridgeService bridge,
    required LoggingService log,
    required SecureCredentialService credentials,
    FlowBrowserService? browser,
  }) : _input = input,
       _a11y = a11y,
       _bridge = bridge,
       _log = log,
       _credentials = credentials,
       _browser = browser;

  void registerWindowLifecycle({
    required Object owner,
    required Future<void> Function() prepare,
    required Future<void> Function() restore,
  }) {
    _windowLifecycle = _FlowWindowLifecycle(owner, prepare, restore);
  }

  void unregisterWindowLifecycle(Object owner) {
    if (identical(_windowLifecycle?.owner, owner)) _windowLifecycle = null;
  }

  Future<void> _restoreExecutionWindow(_FlowWindowLifecycle? lifecycle) async {
    try {
      await _nativeScrollStop;
    } catch (error) {
      _log.error('FlowExec', 'Could not finish stopping native scroll: $error');
    } finally {
      _nativeScrollStop = null;
    }
    try {
      await lifecycle?.restore();
    } catch (error) {
      _log.error('FlowExec', 'Could not restore the Autonion window: $error');
    }
  }

  List<DesktopFlowNode> _unreachableActionNodes(
    DesktopFlow flow,
    String startNodeId,
  ) {
    final nodesById = {for (final node in flow.nodes) node.id: node};
    // A wire is reachable only if the runner can select it. In particular,
    // Start has no failure output and Done never runs a successor.
    if (nodesById.length != flow.nodes.length ||
        flow.nodes
                .where((n) => n.nodeType == DesktopFlowNodeType.start)
                .length !=
            1) {
      throw const FlowExecutionException('Use one Start and unique node IDs.');
    }
    final edgeIds = <String>{};
    for (final edge in flow.edges) {
      if (!edgeIds.add(edge.id) ||
          !nodesById.containsKey(edge.fromNodeId) ||
          !nodesById.containsKey(edge.toNodeId)) {
        throw const FlowExecutionException(
          'A connection is duplicated or points to a missing node.',
        );
      }
    }

    final reachable = <String>{};
    final queue = <String>[startNodeId];
    for (var index = 0; index < queue.length; index++) {
      final nodeId = queue[index];
      if (!reachable.add(nodeId)) continue;
      final node = nodesById[nodeId]!;
      if (node.nodeType == DesktopFlowNodeType.done) continue;
      if (node.onFailureEdgeId != null) {
        final failure = flow.findEdge(node.onFailureEdgeId!);
        if (failure != null && failure.fromNodeId != node.id) {
          throw FlowExecutionException(
            'Invalid failure connection for ${node.label}.',
          );
        }
      }
      if (node.nodeType == DesktopFlowNodeType.conditional) {
        queue.addAll(flow.nextNodes(node.id).map((n) => n.id));
        continue;
      }
      void enqueue(DesktopFlowNode? target) {
        if (target != null) queue.add(target.id);
      }

      if (node.nodeType == DesktopFlowNodeType.repeat ||
          node.nodeType == DesktopFlowNodeType.dataIterator) {
        enqueue(_loopBody(node, flow));
        enqueue(_loopDone(node, flow));
      } else {
        enqueue(_resolveSuccessBranch(node, flow));
      }
      if (node.nodeType != DesktopFlowNodeType.start) {
        enqueue(_resolveFailureBranch(node, flow));
      }
    }

    return flow.nodes
        .where(
          (node) =>
              node.nodeType != DesktopFlowNodeType.start &&
              node.nodeType != DesktopFlowNodeType.done &&
              !reachable.contains(node.id),
        )
        .toList();
  }

  // A Body is its own traversal. Returning to its owner is a valid back edge,
  // but following ordinary ports around a cycle can never end safely.
  void _validatePaths(DesktopFlow flow, DesktopFlowNode start) {
    void checkPath(DesktopFlowNode first, {DesktopFlowNode? owner}) {
      final exit = owner == null ? null : _loopDone(owner, flow);
      final visiting = <String>{};
      final complete = <String>{};
      void visit(DesktopFlowNode? node) {
        if (node == null ||
            node == owner ||
            node == exit ||
            node.nodeType == DesktopFlowNodeType.done ||
            complete.contains(node.id)) {
          return;
        }
        if (!visiting.add(node.id)) {
          final scope = owner == null
              ? 'flow'
              : owner.nodeType == DesktopFlowNodeType.repeat
              ? 'Repeat'
              : 'iterator';
          throw FlowExecutionException(
            'Cycle inside $scope at "${node.label}". Use Repeat with a count or Repeat until stopped.',
          );
        }
        if (node.nodeType == DesktopFlowNodeType.repeat ||
            node.nodeType == DesktopFlowNodeType.dataIterator) {
          visit(_loopDone(node, flow));
          visit(_resolveFailureBranch(node, flow));
        } else if (node.nodeType == DesktopFlowNodeType.conditional) {
          for (final branch in flow.nextNodes(node.id)) {
            visit(branch);
          }
        } else {
          visit(_resolveSuccessBranch(node, flow));
          if (node.nodeType != DesktopFlowNodeType.start) {
            visit(_resolveFailureBranch(node, flow));
          }
        }
        visiting.remove(node.id);
        complete.add(node.id);
      }

      visit(first);
    }

    checkPath(start);
    for (final loop in flow.nodes) {
      if (loop.nodeType == DesktopFlowNodeType.repeat ||
          loop.nodeType == DesktopFlowNodeType.dataIterator) {
        checkPath(_loopBody(loop, flow)!, owner: loop);
      }
    }
  }

  /// Execute a flow, reporting progress via callback.
  Future<FlowExecutionResult> executeFlow(
    DesktopFlow flow, {
    void Function(FlowStepProgress)? onProgress,
  }) async {
    if (_isRunning) {
      return const FlowExecutionResult(
        success: false,
        stepsExecuted: 0,
        errorMessage: 'Another flow is already running',
        elapsed: Duration.zero,
      );
    }

    // Detach every node, port, selector and configuration before notifying
    // listeners. A draft edit may only change a future execution.
    flow = flow.snapshot();
    _isRunning = true;
    _stopRequested = false;
    _currentFlowId = flow.id;
    _currentRunId = const Uuid().v4();
    _currentProgress = null;
    _executionContext.clear();
    _preferLastLaunchedApp = false;
    _activeLaunchedAppName = null;
    _activeLaunchedAppPath = null;

    final stopwatch = Stopwatch()..start();
    final windowLifecycle = _windowLifecycle;
    var windowLifecycleStarted = false;
    _actionCount = 0;

    void emitProgress(FlowStepProgress progress) {
      _currentProgress = progress;
      onProgress?.call(progress);
      notifyListeners();
    }

    // Count executable nodes (exclude start and done)
    final executableNodes = flow.nodes.where(
      (n) =>
          n.nodeType != DesktopFlowNodeType.start &&
          n.nodeType != DesktopFlowNodeType.done,
    );
    // A loop or branch has no known action total until traversal completes.
    _plannedActions =
        executableNodes.any(_isControl) ||
            flow.nodes.any((n) => flow.outgoingEdges(n.id).length > 1)
        ? 0
        : executableNodes.length;
    final totalSteps = _plannedActions;

    _log.info(
      'FlowExec',
      'Starting flow: "${flow.name}" (${totalSteps == 0 ? 'dynamic action count' : '$totalSteps actions'})',
    );

    try {
      emitProgress(
        FlowStepProgress(
          flowId: flow.id,
          status: 'started',
          message: 'Starting flow: ${flow.name}',
          currentStep: 0,
          totalSteps: totalSteps,
        ),
      );

      final invalid = flow.configurationError;
      if (invalid != null) throw FlowExecutionException(invalid);

      // Find the start node
      final startNode = flow.startNode;
      if (startNode == null) {
        throw FlowExecutionException('Flow has no Start node');
      }
      // Diagnose missing loop ports before reporting the actions they orphan.
      for (final loop in flow.nodes) {
        if (loop.nodeType == DesktopFlowNodeType.dataIterator ||
            loop.nodeType == DesktopFlowNodeType.repeat) {
          final body = _loopBody(loop, flow);
          final done = _loopDone(loop, flow);
          if (body == null ||
              body.id == loop.id ||
              body.id == done?.id ||
              body.nodeType == DesktopFlowNodeType.done ||
              body.nodeType == DesktopFlowNodeType.start) {
            throw FlowExecutionException(
              'Connect the ${loop.nodeType.displayName} Body output to its actions.',
            );
          }
        }
      }
      final unreachableNodes = _unreachableActionNodes(flow, startNode.id);
      if (unreachableNodes.isNotEmpty) {
        final labels = unreachableNodes
            .map(
              (node) =>
                  '"${node.label.isEmpty ? node.nodeType.name : node.label}"',
            )
            .join(', ');
        throw FlowExecutionException(
          'Flow has action nodes that are not connected to Start: $labels. '
          'Connect them before running the flow.',
        );
      }

      final entry = _resolveSuccessBranch(startNode, flow);
      if (entry == null || entry.nodeType == DesktopFlowNodeType.done) {
        throw const FlowExecutionException(
          'Connect Start to an action using its Success output.',
        );
      }
      _validatePaths(flow, startNode);
      if (windowLifecycle != null) {
        windowLifecycleStarted = true;
        await windowLifecycle.prepare();
      }

      // Begin graph traversal from start node
      var currentNode = startNode;

      while (!_stopRequested) {
        final stepNode = currentNode;

        // If this is a terminal node, we're done
        if (currentNode.nodeType == DesktopFlowNodeType.done) {
          _log.info('FlowExec', 'Reached Done node — flow complete');
          break;
        }

        // Execute the node (skip Start — it's just an entry point)
        // Also skip node types whose execution is handled directly below
        // in the traversal logic (dataIterator, conditional, repeat).
        final isTraversalHandled =
            currentNode.nodeType == DesktopFlowNodeType.dataIterator ||
            currentNode.nodeType == DesktopFlowNodeType.conditional ||
            currentNode.nodeType == DesktopFlowNodeType.repeat;

        if (currentNode.nodeType != DesktopFlowNodeType.start) {
          if (!isTraversalHandled) _actionCount++;

          emitProgress(
            FlowStepProgress(
              flowId: flow.id,
              status: 'step_executing',
              message: '${currentNode.label}: ${currentNode.configSummary}',
              currentStep: _actionCount,
              totalSteps: totalSteps,
              nodeLabel: currentNode.label,
              nodeId: currentNode.id,
            ),
          );

          _checkStopped();
          if (!isTraversalHandled) {
            try {
              await _executeNode(currentNode, flow);

              emitProgress(
                FlowStepProgress(
                  flowId: flow.id,
                  status: 'step_completed',
                  message:
                      _lastActionDetail ?? '${currentNode.label} completed',
                  currentStep: _actionCount,
                  totalSteps: totalSteps,
                  nodeLabel: currentNode.label,
                  nodeId: currentNode.id,
                ),
              );
            } catch (e) {
              if (_stopRequested) {
                throw FlowExecutionException('Stopped by user');
              }
              _log.error('FlowExec', 'Node "${currentNode.label}" failed: $e');

              final failureTarget = _resolveFailureBranch(currentNode, flow);
              if (failureTarget != null) {
                _log.info(
                  'FlowExec',
                  'Following failure edge to: ${failureTarget.label}',
                );
                currentNode = failureTarget;
                continue;
              }

              // No failure edge - stop
              throw FlowExecutionException(
                'Node "${currentNode.label}" failed: $e',
              );
            }
          }
        }

        _checkStopped();
        DesktopFlowNode? next;
        if (currentNode.nodeType == DesktopFlowNodeType.conditional) {
          next = await _resolveConditionalBranch(currentNode, flow);
        } else if (currentNode.nodeType == DesktopFlowNodeType.dataIterator ||
            currentNode.nodeType == DesktopFlowNodeType.repeat) {
          try {
            next = await _runLoop(currentNode, flow, onProgress);
          } catch (error) {
            _checkStopped();
            next = _resolveFailureBranch(currentNode, flow);
            if (next == null) rethrow;
          }
        } else {
          next = _resolveSuccessBranch(currentNode, flow);
        }
        if (next == null) break;
        currentNode = next;

        // Per-node settle delay (defaults to 200ms if not configured)
        final settleMs = stepNode.settleDelayMs ?? 200;
        if (settleMs > 0) {
          await _delayInterruptibly(Duration(milliseconds: settleMs));
        }
      }

      stopwatch.stop();

      if (_stopRequested) {
        _log.info('FlowExec', 'Flow stopped by user after $_actionCount steps');
        emitProgress(
          FlowStepProgress(
            flowId: flow.id,
            status: 'failed',
            message: 'Flow stopped by user',
            currentStep: _actionCount,
            totalSteps: totalSteps,
          ),
        );
        return FlowExecutionResult(
          success: false,
          stepsExecuted: _actionCount,
          errorMessage: 'Stopped by user',
          elapsed: stopwatch.elapsed,
        );
      }

      _log.info(
        'FlowExec',
        'Flow "${flow.name}" completed successfully ($_actionCount steps, ${stopwatch.elapsed.inMilliseconds}ms)',
      );

      emitProgress(
        FlowStepProgress(
          flowId: flow.id,
          status: 'completed',
          message: 'Flow completed successfully',
          currentStep: _actionCount,
          totalSteps: _actionCount,
        ),
      );

      return FlowExecutionResult(
        success: true,
        stepsExecuted: _actionCount,
        elapsed: stopwatch.elapsed,
      );
    } on FlowExecutionException catch (e) {
      stopwatch.stop();
      emitProgress(
        FlowStepProgress(
          flowId: flow.id,
          status: 'failed',
          message: e.message,
          currentStep: _actionCount,
          totalSteps: totalSteps,
        ),
      );
      return FlowExecutionResult(
        success: false,
        stepsExecuted: _actionCount,
        errorMessage: e.message,
        elapsed: stopwatch.elapsed,
      );
    } catch (e) {
      stopwatch.stop();
      _log.error('FlowExec', 'Unexpected error: $e');
      emitProgress(
        FlowStepProgress(
          flowId: flow.id,
          status: 'failed',
          message: 'Unexpected error: $e',
          currentStep: _actionCount,
          totalSteps: totalSteps,
        ),
      );
      return FlowExecutionResult(
        success: false,
        stepsExecuted: _actionCount,
        errorMessage: '$e',
        elapsed: stopwatch.elapsed,
      );
    } finally {
      // Keep the execution lock until focus restoration is finished. Otherwise
      // a previous run can steal focus from the next run's native action.
      await _restoreExecutionWindow(
        windowLifecycleStarted ? windowLifecycle : null,
      );
      _isRunning = false;
      _stopRequested = false;
      _currentFlowId = null;
      _currentRunId = null;
      _preferLastLaunchedApp = false;
      _activeLaunchedAppName = null;
      _activeLaunchedAppPath = null;
      notifyListeners();
    }
  }

  /// Stop the currently running flow.
  Directory? _swipePermit;
  ({String id, UITargetSelector target})? _browserSwipe;

  Future<void> _cancelBrowserSwipe(String id, UITargetSelector target) async {
    try {
      await _browser!.request('cancelSwipe', target.browser!, {'id': id});
    } catch (error) {
      _log.warn('FlowExec', 'Browser swipe cancellation failed: $error');
    }
  }

  void _revokeSwipe() {
    final permit = _swipePermit;
    if (permit == null) return;
    try {
      if (permit.existsSync()) permit.deleteSync();
      _swipePermit = null;
    } on FileSystemException catch (error) {
      _log.error('FlowExec', 'Cannot revoke swipe permit: $error');
    }
  }

  void stopFlow() {
    if (_isRunning) {
      _stopRequested = true;
      _revokeSwipe();
      final active = _browserSwipe;
      if (active != null) {
        unawaited(_cancelBrowserSwipe(active.id, active.target));
      }
      if (_nativeScrollActive && _nativeScrollStop == null) {
        // The bridge worker consumes commands sequentially. A queued cancel
        // command cannot interrupt its input loop; terminate the worker so no
        // further wheel batches can run, then await exit before restoring.
        _nativeScrollStop = _bridge.stop();
        unawaited(
          _nativeScrollStop!.catchError((Object error) {
            _log.error(
              'FlowExec',
              'Could not stop native scroll input: $error',
            );
          }),
        );
      }
      _log.info('FlowExec', 'Stop requested for flow: $_currentFlowId');
      notifyListeners();
    }
  }

  // ═══════════════════════════════════════════════════════════════
  //  NODE EXECUTION
  // ═══════════════════════════════════════════════════════════════

  /// Execute a single node by mapping its type to an InputSimulationService call.
  Future<void> _executeNode(DesktopFlowNode node, DesktopFlow flow) async {
    _lastActionDetail = null;
    _log.info(
      'FlowExec',
      'Executing: ${node.nodeType.displayName} — "${node.label}"',
    );

    switch (node.nodeType) {
      case DesktopFlowNodeType.start:
      case DesktopFlowNodeType.done:
        // No-op — these are structural nodes
        break;

      case DesktopFlowNodeType.click:
        await _executeClickAction(node, 'click');
        break;

      case DesktopFlowNodeType.doubleClick:
        await _executeClickAction(node, 'double_click');
        break;

      case DesktopFlowNodeType.rightClick:
        await _executeClickAction(node, 'right_click');
        break;

      case DesktopFlowNodeType.typeText:
        await _executeTypeText(node);
        break;

      case DesktopFlowNodeType.keyboard:
      case DesktopFlowNodeType.hotkey:
        await _executeKeyboard(node);
        break;

      case DesktopFlowNodeType.launchApp:
        await _executeLaunchApp(node);
        break;

      case DesktopFlowNodeType.delay:
        await _executeDelay(node);
        break;

      case DesktopFlowNodeType.screenshot:
        await _executeScreenshot();
        break;

      case DesktopFlowNodeType.scroll:
        await _executeScroll(node);
        break;

      case DesktopFlowNodeType.swipe:
        await _executeSwipe(node);
        break;

      case DesktopFlowNodeType.repeat:
        // Repeat logic is handled in the traversal loop
        break;

      case DesktopFlowNodeType.conditional:
        // Conditional branching is handled in the traversal loop
        break;

      case DesktopFlowNodeType.visualTrigger:
        await _executeVisualTrigger(node);
        break;

      case DesktopFlowNodeType.uiDetect:
        await _executeUIDetect(node);
        break;

      case DesktopFlowNodeType.unlock:
        await _executeUnlock(node, flow.id);
        break;

      case DesktopFlowNodeType.dataIterator:
        // Data iterator traversal is handled in the main loop;
        // the actual iteration is triggered from there.
        break;
    }
  }

  DesktopFlowNode? _resolveSuccessBranch(
    DesktopFlowNode node,
    DesktopFlow flow,
  ) {
    return _resolveLabeledBranch(node, flow, const ['success', 'true']) ??
        _resolveUnlabeledBranch(node, flow);
  }

  DesktopFlowNode? _resolveFailureBranch(
    DesktopFlowNode node,
    DesktopFlow flow,
  ) {
    if (node.onFailureEdgeId != null) {
      final explicitEdge = flow.findEdge(node.onFailureEdgeId!);
      final explicitTarget = explicitEdge == null
          ? null
          : flow.findNode(explicitEdge.toNodeId);
      if (explicitTarget != null) return explicitTarget;
    }
    return _resolveLabeledBranch(node, flow, const ['failure', 'false']);
  }

  DesktopFlowNode? _resolveLabeledBranch(
    DesktopFlowNode node,
    DesktopFlow flow,
    List<String> labels,
  ) {
    for (final edge in flow.outgoingEdges(node.id)) {
      final label = edge.label?.toLowerCase();
      if (edge.id == node.onFailureEdgeId) continue;
      if (label != null && labels.contains(label)) {
        final target = flow.findNode(edge.toNodeId);
        if (target != null) return target;
      }
    }
    return null;
  }

  DesktopFlowNode? _resolveUnlabeledBranch(
    DesktopFlowNode node,
    DesktopFlow flow,
  ) {
    for (final edge in flow.outgoingEdges(node.id)) {
      if (edge.id != node.onFailureEdgeId &&
          (edge.label == null || edge.label!.isEmpty)) {
        final target = flow.findNode(edge.toNodeId);
        if (target != null) return target;
      }
    }
    return null;
  }

  Future<ScreenState> _getFlowScreenState(AutomationTier tier) {
    return _a11y.getScreenState(
      tier,
      preferLastLaunchedApp: _preferLastLaunchedApp,
      preferredAppName: _activeLaunchedAppName,
      preferredAppPath: _activeLaunchedAppPath,
    );
  }

  /// Resolve a target from the current screen state.
  ///
  /// Saved flows can run faster than target apps become interactive. For
  /// element-based targets, wait until the current accessibility tree contains
  /// the target and then click its current center point. This avoids replaying
  /// stale stable IDs from a previous AI observation/cache.
  Future<Map<String, dynamic>> _resolveTarget(UITargetSelector? target) async {
    if (target == null) {
      throw FlowExecutionException('No target specified for action');
    }

    switch (target.mode) {
      case UITargetMode.browserDom:
        throw FlowExecutionException(
          'Browser targets must use the DOM bridge.',
        );
      case UITargetMode.coordinate:
        final x = target.centerX ?? target.x;
        final y = target.centerY ?? target.y;
        if (x == null || y == null) {
          throw FlowExecutionException('Coordinates not set');
        }
        return {'x': x, 'y': y};

      case UITargetMode.stableId:
      case UITargetMode.uiaAttribute:
        final element = await _waitForTargetElement(target);
        return _targetParamsForElement(element);
    }
  }

  void _validateSelector(UITargetSelector? target) {
    if (target != null &&
        target.mode == UITargetMode.uiaAttribute &&
        !target.hasAnyAttribute) {
      throw const FlowExecutionException(
        'No target attributes configured. Pick an element or enter an attribute.',
      );
    }
  }

  Future<UIElement> _waitForTargetElement(
    UITargetSelector target, {
    Duration timeout = _targetResolveTimeout,
    bool requireEditable = false,
  }) async {
    _validateSelector(target);
    final deadline = DateTime.now().add(timeout);
    var loggedWaiting = false;

    while (!_stopRequested) {
      final screenState = await _getFlowScreenState(
        AutomationTier.accessibilityOnly,
      );
      final element = _findElementInList(
        screenState.elements,
        target,
        requireEditable: requireEditable,
      );
      if (element != null) {
        if (loggedWaiting) {
          _log.info('FlowExec', 'Target ready: ${target.summary}');
        }
        return element;
      }

      if (!loggedWaiting) {
        _log.info('FlowExec', 'Waiting for target: ${target.summary}');
        loggedWaiting = true;
      }
      if (DateTime.now().isAfter(deadline)) break;
      await _delayInterruptibly(_targetResolvePollInterval);
    }

    if (_stopRequested) {
      throw FlowExecutionException('Target resolution stopped');
    }
    throw FlowExecutionException(
      'Target did not become available within ${timeout.inSeconds}s: ${target.summary}',
    );
  }

  Future<UIElement?> _findCurrentElement(
    UITargetSelector? target, {
    bool requireEditable = false,
  }) async {
    _validateSelector(target);
    final screenState = await _getFlowScreenState(
      AutomationTier.accessibilityOnly,
    );
    if (requireEditable &&
        screenState.activeWindowSource == 'desktopFallback') {
      throw const FlowExecutionException(
        'Could not identify an active window for typing.',
      );
    }
    if (target == null) {
      return _bestElement(
        screenState.elements,
        requireEditable: requireEditable,
      );
    }
    return _findElementInList(
      screenState.elements,
      target,
      requireEditable: requireEditable,
    );
  }

  UIElement? _findElementInList(
    List<UIElement> elements,
    UITargetSelector target, {
    bool requireEditable = false,
    bool requireEnabled = true,
  }) {
    final candidates = elements.where((element) {
      if (element.isOffscreen || (requireEnabled && !element.isEnabled)) {
        return false;
      }
      if (_isSystemSurfaceElement(element)) return false;
      if (requireEditable && !_isEditableElement(element)) return false;

      switch (target.mode) {
        case UITargetMode.browserDom:
          return false;
        case UITargetMode.stableId:
          return target.stableId != null && element.stableId == target.stableId;
        case UITargetMode.uiaAttribute:
          return _matchesAttributes(element, target);
        case UITargetMode.coordinate:
          return _matchesCoordinateTarget(element, target);
      }
    }).toList();

    if (candidates.isEmpty) return null;
    if (!requireEnabled || target.mode == UITargetMode.uiaAttribute) {
      return _pickBestMatch(candidates, target);
    }
    return _bestElement(candidates, requireEditable: requireEditable);
  }

  UIElement? _bestElement(
    List<UIElement> elements, {
    bool requireEditable = false,
  }) {
    final candidates = elements.where((element) {
      if (element.isOffscreen || !element.isEnabled) return false;
      if (_isSystemSurfaceElement(element)) return false;
      if (requireEditable && !_isEditableElement(element)) return false;
      return !requireEditable ||
          element.isKeyboardFocusable ||
          element.isFocused;
    }).toList();

    if (candidates.isEmpty) return null;
    if (requireEditable &&
        candidates.length > 1 &&
        !candidates.any((e) => e.isFocused)) {
      throw const FlowExecutionException(
        'Multiple input fields found. Pick a target or focus a field first.',
      );
    }
    candidates.sort((a, b) {
      if (a.isFocused != b.isFocused) return a.isFocused ? -1 : 1;
      final aEditable = _isEditableElement(a);
      final bEditable = _isEditableElement(b);
      if (aEditable != bEditable) return aEditable ? -1 : 1;
      return _elementArea(a).compareTo(_elementArea(b));
    });
    return candidates.first;
  }

  bool _isSystemSurfaceElement(UIElement element) {
    if (element.isSystemSurface) return true;

    final classes = <String>{
      (element.windowClassName ?? '').toLowerCase(),
      (element.className ?? '').toLowerCase(),
    };
    const blockedClasses = <String>{
      'shell_traywnd',
      'shell_secondarytraywnd',
      'notifyiconoverflowwindow',
      'tasklistthumbnailwnd',
      'taskswitcherwnd',
      'multitaskingviewframe',
      'foregroundstaging',
      'progman',
      'workerw',
    };
    if (classes.any(blockedClasses.contains)) return true;

    final title = (element.windowTitle ?? '').trim().toLowerCase();
    const blockedTitles = <String>{
      'start',
      'search',
      'task view',
      'notification center',
      'quick settings',
      'program manager',
    };
    return blockedTitles.contains(title);
  }

  bool _matchesAttributes(UIElement element, UITargetSelector target) {
    if (!target.hasAnyAttribute) return false;
    if (target.automationId != null && target.automationId!.isNotEmpty) {
      if (element.automationId != target.automationId) return false;
    }
    if (target.className != null && target.className!.isNotEmpty) {
      if (element.className != target.className) return false;
    }
    if (target.name != null && target.name!.isNotEmpty) {
      if (!element.name.toLowerCase().contains(target.name!.toLowerCase())) {
        return false;
      }
    }
    if (target.role != null && target.role!.isNotEmpty) {
      if (element.role.toLowerCase() != target.role!.toLowerCase()) {
        return false;
      }
    }
    if (target.controlType != null && target.controlType!.isNotEmpty) {
      if (element.type.toLowerCase() != target.controlType!.toLowerCase()) {
        return false;
      }
    }
    return true;
  }

  bool _matchesCoordinateTarget(UIElement element, UITargetSelector target) {
    if (target.x == null || target.y == null) return false;
    if (target.hasRegion) {
      return _elementIntersectsRect(
        element,
        target.x!,
        target.y!,
        target.width!,
        target.height!,
      );
    }
    return _elementContainsPoint(element, target.x!, target.y!);
  }

  Map<String, dynamic> _targetParamsForElement(UIElement element) {
    final bbox = element.boundingBox;
    final cx = _asDouble(bbox['x']) + _asDouble(bbox['width']) / 2;
    final cy = _asDouble(bbox['y']) + _asDouble(bbox['height']) / 2;
    return {'x': cx, 'y': cy};
  }

  bool _isEditableElement(UIElement element) {
    if (element.isEditable != null) return element.isEditable!;
    // Older agents provide a UIA type number or role, without ValuePattern.
    const edits = {'50004', 'edit', 'editcontrol', 'textbox', 'textfield'};
    return edits.contains(element.type.toLowerCase()) ||
        edits.contains(element.role.toLowerCase());
  }

  bool _elementContainsPoint(UIElement element, double x, double y) {
    final bbox = element.boundingBox;
    final left = _asDouble(bbox['x']);
    final top = _asDouble(bbox['y']);
    final width = _asDouble(bbox['width']);
    final height = _asDouble(bbox['height']);
    return x >= left && x <= left + width && y >= top && y <= top + height;
  }

  bool _elementIntersectsRect(
    UIElement element,
    double x,
    double y,
    double width,
    double height,
  ) {
    final bbox = element.boundingBox;
    final left = _asDouble(bbox['x']);
    final top = _asDouble(bbox['y']);
    final right = left + _asDouble(bbox['width']);
    final bottom = top + _asDouble(bbox['height']);
    final targetRight = x + width;
    final targetBottom = y + height;
    return left < targetRight && right > x && top < targetBottom && bottom > y;
  }

  double _elementArea(UIElement element) {
    final bbox = element.boundingBox;
    return _asDouble(bbox['width']) * _asDouble(bbox['height']);
  }

  double _asDouble(dynamic value) {
    if (value is num) return value.toDouble();
    return double.tryParse(value?.toString() ?? '') ?? 0;
  }

  void _checkStopped() {
    if (_stopRequested) throw const FlowExecutionException('Stopped by user');
  }

  Future<Map<String, dynamic>> _dispatchInput(DesktopAction action) {
    _checkStopped();
    return _input.execute(action);
  }

  Future<void> _delayInterruptibly(Duration duration) async {
    final end = DateTime.now().add(duration);
    while (!_stopRequested) {
      final remaining = end.difference(DateTime.now());
      if (remaining <= Duration.zero) break;
      final slice = remaining > const Duration(milliseconds: 100)
          ? const Duration(milliseconds: 100)
          : remaining;
      await Future.delayed(slice);
    }
  }

  Future<void> _executeClickAction(
    DesktopFlowNode node,
    String clickType,
  ) async {
    if (node.target?.mode == UITargetMode.browserDom) {
      await _browserRequest(clickType, node.target!);
      return;
    }
    final targetParams = await _resolveTarget(node.target);
    await _dispatchInput(
      DesktopAction(
        type: clickType == 'double_click' ? 'click' : clickType,
        x: targetParams['x'] as double?,
        y: targetParams['y'] as double?,
        targetStableId: targetParams['targetStableId'] as String?,
        coordinateSpace: 'screen',
        button: clickType == 'right_click' ? 'right' : 'left',
      ),
    );
    // For double-click, click twice quickly
    if (clickType == 'double_click') {
      await _delayInterruptibly(const Duration(milliseconds: 50));
      await _dispatchInput(
        DesktopAction(
          type: 'click',
          x: targetParams['x'] as double?,
          y: targetParams['y'] as double?,
          targetStableId: targetParams['targetStableId'] as String?,
          coordinateSpace: 'screen',
          button: 'left',
        ),
      );
    }
  }

  Future<void> _executeTypeText(DesktopFlowNode node) async {
    final resolvedText = _substituteContextVariables(node.text ?? '');
    if (node.target?.mode == UITargetMode.browserDom) {
      await _browserRequest('fill', node.target!, {
        'text': resolvedText,
        if (!node.replaceText) 'replace': false,
        'postAction': node.postAction ?? 'none',
      });
      return;
    }
    String? requiredFocusId;
    if (node.autoDetectInput) {
      final field = await _findCurrentElement(
        node.target,
        requireEditable: true,
      );
      if (field == null) {
        throw const FlowExecutionException(
          'No editable input field found. Choose a field before typing.',
        );
      }
      if (!field.isFocused) {
        await _clickTarget(_targetParamsForElement(field));
        await _delayInterruptibly(const Duration(milliseconds: 150));
      }
      _checkStopped();
      // A click may have opened a dialog or moved focus to another window.
      final state = await _getFlowScreenState(AutomationTier.accessibilityOnly);
      final identity = field.stableId ?? field.id;
      final confirmed = state.elements.any(
        (e) =>
            (e.stableId ?? e.id) == identity &&
            e.windowHandle == field.windowHandle &&
            e.processId == field.processId &&
            e.isFocused &&
            e.isEnabled &&
            !e.isOffscreen &&
            !_isSystemSurfaceElement(e) &&
            _isEditableElement(e),
      );
      if (!confirmed) {
        throw const FlowExecutionException(
          'Could not confirm focus on the selected input field.',
        );
      }
      requiredFocusId = identity;
    } else if (node.target != null) {
      await _clickTarget(await _resolveTarget(node.target));
      await _delayInterruptibly(const Duration(milliseconds: 150));
    }

    await _dispatchInput(
      DesktopAction(
        type: 'type',
        text: resolvedText,
        replace: node.replaceText,
        requiredFocusId: requiredFocusId,
      ),
    );

    // Post-action: send a key press after typing (e.g. Enter to submit)
    final postAction = node.postAction;
    if (postAction != null && postAction != 'none' && postAction.isNotEmpty) {
      await _delayInterruptibly(const Duration(milliseconds: 100));
      _log.info('FlowExec', 'TypeText: post-action "$postAction"');
      await _dispatchInput(
        DesktopAction(
          type: 'hotkey',
          keys: [postAction],
          requiredFocusId: requiredFocusId,
        ),
      );
    }
  }

  /// Replace `{{key}}` placeholders in [text] with values from
  /// the current execution context.
  String _substituteContextVariables(String text) {
    return text.replaceAllMapped(RegExp(r'\{\{\s*([^{}]+?)\s*\}\}'), (match) {
      final key = match[1]!.trim();
      if (!_executionContext.containsKey(key)) {
        throw FlowExecutionException(
          'Unknown flow variable {{$key}}. Preview the iterator fields and check the body connection.',
        );
      }
      return _executionContext[key]!;
    });
  }

  Future<void> _clickTarget(Map<String, dynamic> targetParams) {
    return _dispatchInput(
      DesktopAction(
        type: 'click',
        x: targetParams['x'] as double?,
        y: targetParams['y'] as double?,
        targetStableId: targetParams['targetStableId'] as String?,
        coordinateSpace: 'screen',
      ),
    );
  }

  Future<void> _executeKeyboard(DesktopFlowNode node) async {
    final config = node.keyboardConfig;
    if (config == null || config.keys.isEmpty) {
      throw FlowExecutionException('No keys configured for keyboard node');
    }

    if (config.repeatCount < 1 ||
        config.delayBetweenMs < 0 ||
        config.keys.any((key) => key.trim().isEmpty)) {
      throw const FlowExecutionException(
        'Enter valid keys, a positive repeat count and a non-negative delay.',
      );
    }
    final hold = config.holdDurationMs ?? 500;
    if (config.action == KeyboardActionType.hold && hold < 1) {
      throw const FlowExecutionException('Hold duration must be positive.');
    }
    for (int i = 0; i < config.repeatCount; i++) {
      if (_stopRequested) break;

      switch (config.action) {
        case KeyboardActionType.press:
          await _dispatchInput(
            DesktopAction(type: 'hotkey', keys: config.keys),
          );
          break;

        case KeyboardActionType.hold:
          await _dispatchInput(
            DesktopAction(type: 'key_down', keys: config.keys),
          );
          try {
            await _delayInterruptibly(Duration(milliseconds: hold));
          } finally {
            // Stop blocks new input, but must never suppress cleanup.
            await _input.execute(
              DesktopAction(type: 'key_up', keys: config.keys),
            );
          }
          break;

        case KeyboardActionType.release:
          await _dispatchInput(
            DesktopAction(type: 'key_up', keys: config.keys),
          );
          break;

        case KeyboardActionType.typeSequence:
          // Type each key as an individual keystroke
          for (final key in config.keys) {
            if (_stopRequested) break;
            await _dispatchInput(DesktopAction(type: 'hotkey', keys: [key]));
            await _delayInterruptibly(const Duration(milliseconds: 50));
          }
          break;
      }

      // Delay between repetitions
      if (i < config.repeatCount - 1) {
        await _delayInterruptibly(
          Duration(milliseconds: config.delayBetweenMs),
        );
      }
    }
  }

  Future<void> _executeLaunchApp(DesktopFlowNode node) async {
    final app = node.appName ?? '';
    final appPath = node.appPath;
    if (app.isEmpty && (appPath == null || appPath.isEmpty)) {
      throw FlowExecutionException('No app specified');
    }

    try {
      await _dispatchInput(
        DesktopAction(type: 'launch_app', appName: app, appPath: appPath),
      );
    } catch (e) {
      if (appPath == null || appPath.isEmpty || app.isEmpty) rethrow;
      _log.warn(
        'FlowExec',
        'Direct app launch failed, falling back to search: $e',
      );
      await _dispatchInput(DesktopAction(type: 'launch_app', appName: app));
    }

    _preferLastLaunchedApp = true;
    _activeLaunchedAppName = app.isNotEmpty ? app : null;
    _activeLaunchedAppPath = appPath;
    _log.info(
      'FlowExec',
      'Launch App: UIA scan scope set to ${app.isNotEmpty ? app : appPath}',
    );

    await _delayInterruptibly(const Duration(milliseconds: 500));
  }

  Future<void> _executeDelay(DesktopFlowNode node) async {
    final ms = node.delayMs ?? 1000;
    _log.info('FlowExec', 'Waiting ${ms}ms...');
    await _delayInterruptibly(Duration(milliseconds: ms));
  }

  Future<void> _executeScreenshot() async {
    await _dispatchInput(const DesktopAction(type: 'take_screenshot'));
    _log.info('FlowExec', 'Screenshot captured via Python bridge');
  }

  Future<void> _executeScroll(DesktopFlowNode node) async {
    if (!{'wheel', 'distance'}.contains(node.scrollMode)) {
      throw FlowExecutionException(
        'Unsupported Scroll mode: ${node.scrollMode}',
      );
    }
    final distanceMode = node.scrollMode == 'distance';
    final isBrowser = node.target?.mode == UITargetMode.browserDom;
    // A browser target is explicitly bound to a tab/frame. Stale desktop points
    // cannot identify its CSS coordinates or its browser zoom level.
    final path = isBrowser ? null : node.scrollPath;
    if (path != null && !path.isValid) {
      throw FlowExecutionException(
        'Scroll Start and End must be different, finite points.',
      );
    }
    final distance = node.effectiveScrollDistance;
    if (distanceMode &&
        (!distance.isFinite || distance < 1 || distance > 100000)) {
      throw FlowExecutionException('Scroll distance must be 1–100000 pixels.');
    }
    final amount = node.scrollAmount ?? 3;
    if (!distanceMode && (amount < 1 || amount > 20)) {
      throw FlowExecutionException('Scroll amount must be 1–20 wheel clicks.');
    }
    final direction = path?.direction ?? node.scrollDirection ?? 'down';
    if (!{'up', 'down', 'left', 'right'}.contains(direction)) {
      throw FlowExecutionException('Unsupported Scroll direction: $direction');
    }
    if (isBrowser) {
      final result = await _browserRequest('scroll', node.target!, {
        'direction': direction,
        if (distanceMode) 'distancePx': distance else 'amount': amount,
      });
      _recordDistanceScroll(
        result,
        requested: distanceMode ? distance : amount * 120.0,
        direction: direction,
        browser: true,
      );
      return;
    }
    if (path == null && node.target == null) {
      throw FlowExecutionException(
        'Select Scroll Start and End points, or a browser element, before running Scroll.',
      );
    }
    if (path != null &&
        !{'screen', 'recordedApp'}.contains(node.scrollTargetScope)) {
      throw FlowExecutionException(
        'Choose where to run Scroll before running it.',
      );
    }
    if (path != null &&
        node.scrollTargetScope == 'recordedApp' &&
        path.targetBinding == null) {
      throw FlowExecutionException(
        'Pick Scroll Start and End again to remember the target app, or choose Any app at screen position.',
      );
    }
    final target = path != null
        ? <String, dynamic>{'x': path.centerX, 'y': path.centerY}
        : await _resolveScrollTarget(node.target!);
    late final Map<String, dynamic> result;
    _nativeScrollActive = true;
    try {
      if (_stopRequested) throw FlowExecutionException('Stopped by user');
      result = await _dispatchInput(
        DesktopAction(
          type: 'scroll',
          targetIndex: target['targetIndex'] as int?,
          targetStableId: target['targetStableId'] as String?,
          x: target['x'] as double?,
          y: target['y'] as double?,
          coordinateSpace: 'screen',
          direction: direction,
          // The desktop bridge consumes wheel units, not click counts.
          amount: distanceMode ? null : amount * 120,
          scrollDistancePx: distanceMode ? distance : null,
          scrollTarget: node.scrollTargetScope == 'recordedApp'
              ? path?.targetBinding
              : null,
        ),
      );
    } finally {
      _nativeScrollActive = false;
    }
    if (_stopRequested) throw FlowExecutionException('Stopped by user');
    _logScrollDiagnostics(result);
    if (distanceMode) {
      _recordDistanceScroll(
        result,
        requested: distance,
        direction: direction,
        browser: false,
      );
      return;
    }
    final status = result['status'];
    final units = result['wheelUnits'];
    final details =
        '$amount wheel steps $direction at (${target['x']}, ${target['y']})'
        '${units is num ? '; native delta $units' : ''}';
    if ({
      'boundary',
      'partial',
      'no_movement',
      'wrong_direction',
      'target_lost',
      'blocked_input',
      'cancelled',
      'timeout',
    }.contains(status)) {
      throw FlowExecutionException(
        '${result['reason'] ?? 'Scroll did not move the selected app.'} ($details)',
      );
    }
    if (!{'verified', 'executed', 'unverified'}.contains(status)) {
      throw FlowExecutionException(
        'Scroll returned an unsupported outcome: $status. $details',
      );
    }
    if (status == 'verified' && result['verified'] == true) {
      final before = (result['before'] as num?)?.toStringAsFixed(2) ?? '?';
      final after = (result['after'] as num?)?.toStringAsFixed(2) ?? '?';
      _lastActionDetail =
          'Scroll verified: $before% → $after% in '
          '${result['container'] ?? 'selected app'}'
          '${result['backend'] == 'windows_uia' ? ' (accessibility fallback)' : ''}';
      _log.info('FlowExec', '$_lastActionDetail. $details');
    } else {
      _lastActionDetail =
          'Wheel input complete (movement unverified): sent $details. '
          '${result['reason'] ?? 'Movement could not be measured.'}';
      _log.info('FlowExec', _lastActionDetail!);
    }
  }

  void _recordDistanceScroll(
    Map<String, dynamic> result, {
    required double requested,
    required String direction,
    required bool browser,
  }) {
    final moved = (result[browser ? 'moved' : 'movedPx'] as num?)?.toDouble();
    final sign = {'down', 'right'}.contains(direction) ? 1 : -1;
    final tolerance = min(max(2.0, requested * 0.03), requested * 0.1);
    final calibratedStep = (result['calibratedStepPx'] as num?)?.toDouble();
    final nativeTolerance =
        !browser &&
            calibratedStep != null &&
            calibratedStep.isFinite &&
            calibratedStep > 0
        ? max(tolerance, min(calibratedStep / 2, requested * 0.1))
        : tolerance;
    final unit = browser ? 'CSS px' : 'screen px';
    final observed = moved != null && moved.isFinite
        ? '${browser ? '' : 'approximately '}${moved.abs().toStringAsFixed(1)} $unit'
        : 'unavailable';
    final details =
        'Requested ${requested.toStringAsFixed(1)} $unit $direction; '
        'observed $observed';
    final beforePosition = result['before'];
    final afterPosition = result['after'];
    final hasAccessibilityMovement =
        !browser &&
        result['positionUnit'] == 'percent' &&
        beforePosition is num &&
        afterPosition is num &&
        beforePosition.isFinite &&
        afterPosition.isFinite &&
        (afterPosition - beforePosition).abs() >= 0.01;
    final accessibilityEvidence = hasAccessibilityMovement
        ? ' Windows accessibility reports ${beforePosition.toStringAsFixed(1)}% '
              'to ${afterPosition.toStringAsFixed(1)}%, but this does not '
              'confirm pixel travel.'
        : '';
    final reason =
        result['reason']?.toString() ?? 'Requested distance was not verified';
    final guidance =
        !browser &&
            result['status'] == 'unverified' &&
            !reason.toLowerCase().contains('wheel notches')
        ? ' Choose Wheel notches for input-only scrolling.'
        : '';
    // UIA percentages can represent logical items. Even a self-consistent
    // percent-to-pixel estimate cannot prove physical content travel.
    if (result['status'] != 'verified' ||
        result['verified'] != true ||
        (!browser && result['measurement'] != 'visual_translation') ||
        moved == null ||
        !moved.isFinite ||
        moved * sign <= 0 ||
        (moved * sign - requested).abs() > nativeTolerance) {
      throw FlowExecutionException(
        '$details.$accessibilityEvidence $reason$guidance '
        '(${result['status'] ?? 'unverified'}).',
      );
    }
    _lastActionDetail =
        '$details — complete'
        '${browser ? ' (Browser DOM)' : ' (visible content measurement)'}'
        '${nativeTolerance > tolerance ? '; allowed wheel rounding ±${nativeTolerance.toStringAsFixed(1)} screen px' : ''}.';
    _log.info('FlowExec', _lastActionDetail!);
  }

  Future<Map<String, dynamic>> _resolveScrollTarget(
    UITargetSelector target,
  ) async {
    if (target.mode == UITargetMode.coordinate) return _resolveTarget(target);
    final element = await _waitForTargetElement(target);
    return {
      ..._targetParamsForElement(element),
      if (element.stableId != null) 'targetStableId': element.stableId,
      'targetIndex': int.tryParse(element.id.replaceAll(RegExp(r'[^0-9]'), '')),
    };
  }

  void _logScrollDiagnostics(Map<String, dynamic> result) {
    final diagnostics = <String, dynamic>{
      for (final key in [
        'status',
        'backend',
        'container',
        'targetBinding',
        'driverAttempts',
        'wheelSteps',
        'wheelUnits',
        'before',
        'after',
        'positionUnit',
        'measurement',
        'measurementConfidence',
        'reason',
        'calibratedStepPx',
        'tolerancePx',
      ])
        if (result[key] != null) key: result[key],
    };
    if (diagnostics.isNotEmpty) {
      String message;
      try {
        message = jsonEncode(diagnostics);
      } on JsonUnsupportedObjectError {
        // Diagnostics must not bypass result validation for malformed or
        // non-finite values from an outdated worker.
        message = diagnostics.toString();
      }
      _log.info('FlowExec', 'Scroll diagnostics: $message');
    }
  }

  /// Runs only this Scroll node, with the same execution and verification path.
  Future<String> testScroll(DesktopFlowNode node) async {
    if (_isRunning) throw StateError('Another flow or scroll test is running.');
    if (node.nodeType != DesktopFlowNodeType.scroll) {
      throw ArgumentError('Select a Scroll node to test.');
    }
    _isRunning = true;
    _stopRequested = false;
    _currentFlowId = null;
    _preferLastLaunchedApp = false;
    _lastActionDetail = null;
    final windowLifecycle = _windowLifecycle;
    notifyListeners();
    try {
      await windowLifecycle?.prepare();
      if (_stopRequested) throw StateError('Scroll test stopped.');
      try {
        await _executeScroll(node);
      } catch (_) {
        if (_stopRequested) throw StateError('Scroll test stopped.');
        rethrow;
      }
      if (_stopRequested) throw StateError('Scroll test stopped.');
      return _lastActionDetail ?? 'Scroll input sent.';
    } finally {
      await _restoreExecutionWindow(windowLifecycle);
      _isRunning = false;
      _stopRequested = false;
      notifyListeners();
    }
  }

  Future<void> _executeSwipe(DesktopFlowNode node) async {
    final duration = node.swipeDuration ?? 350;
    if (duration < 100 || duration > 5000) {
      throw FlowExecutionException('Swipe duration must be 100–5000 ms.');
    }
    if (!{'drag', 'touch', 'wheel'}.contains(node.swipeMode)) {
      throw FlowExecutionException('Invalid swipe mode.');
    }
    if (!{'auto', 'native', 'browser'}.contains(node.swipeExecution)) {
      throw FlowExecutionException('Invalid Swipe execution mode.');
    }
    final browser = node.usesBrowserSwipe;
    final x = browser ? null : node.swipeStartX,
        y = browser ? null : node.swipeStartY;
    var endX = browser ? null : node.swipeEndX,
        endY = browser ? null : node.swipeEndY;
    if ((x == null) != (y == null) ||
        (endX == null) != (endY == null) ||
        (endX != null && x == null)) {
      throw FlowExecutionException('Pick complete Start and End points.');
    }
    final direction = node.swipeDirection ?? 'down';
    final distance = node.swipeDistance ?? 300;
    final manual = endX == null;
    if (manual) {
      if (distance <= 0 ||
          !{'left', 'right', 'up', 'down'}.contains(direction)) {
        throw FlowExecutionException(
          'Choose a direction and a positive swipe distance.',
        );
      }
      if (x != null && y != null) {
        endX =
            x +
            (direction == 'left'
                ? -distance
                : direction == 'right'
                ? distance
                : 0);
        endY =
            y +
            (direction == 'up'
                ? -distance
                : direction == 'down'
                ? distance
                : 0);
      }
    }
    final path = !browser && node.swipeMode == 'drag' ? node.swipePath : null;
    if (path != null &&
        (path.length < 2 ||
            path.first['x']?.round() != x ||
            path.first['y']?.round() != y ||
            path.last['x']?.round() != endX ||
            path.last['y']?.round() != endY)) {
      throw const FlowExecutionException(
        'Recorded drag path does not match the selected points.',
      );
    }
    if (x != null &&
        x == endX &&
        y == endY &&
        (path == null ||
            path.every((p) => p['x']?.round() == x && p['y']?.round() == y))) {
      throw FlowExecutionException('Swipe Start and End must be different.');
    }
    if (_stopRequested) throw FlowExecutionException('Stopped by user');
    if (browser) {
      final target = node.target;
      if (target == null ||
          target.mode != UITargetMode.browserDom ||
          target.browser?['selector']?.toString().trim().isNotEmpty != true) {
        throw FlowExecutionException('Pick a browser element for Swipe.');
      }
      final id = const Uuid().v4();
      _browserSwipe = (id: id, target: target);
      try {
        final response = await _browserRequest('swipe', target, {
          'id': id,
          'mode': node.swipeMode,
          'direction': direction,
          'distancePx': distance,
          'durationMs': duration,
        });
        if (_stopRequested) throw FlowExecutionException('Stopped by user');
        if (response['status'] != 'dispatched' || response['id'] != id) {
          throw FlowExecutionException(
            'Browser did not acknowledge Swipe. Reload Autonion Extension.',
          );
        }
        _lastActionDetail = 'Browser Extension · ${node.swipeMode} $direction';
      } finally {
        _browserSwipe = null;
      }
      return;
    }
    // The worker reads stdin serially. Revocation must be observable mid-gesture,
    // without killing the worker while a mouse button or contact is held.
    final permit = Directory.systemTemp.createTempSync('autonion_swipe_');
    _swipePermit = permit;
    try {
      await _dispatchInput(
        DesktopAction(
          type: switch (node.swipeMode) {
            'touch' => 'touch_swipe',
            'wheel' => 'wheel_swipe',
            _ => 'drag',
          },
          x: x?.toDouble(),
          y: y?.toDouble(),
          endX: endX?.toDouble(),
          endY: endY?.toDouble(),
          direction: x == null ? direction : null,
          amount: x == null ? distance : null,
          durationMs: duration,
          coordinateSpace: 'screen',
          path: path,
          button: node.swipeMode == 'drag' ? node.swipeButton : null,
          swipePermit: permit.path,
        ),
      );
      if (_stopRequested) throw FlowExecutionException('Stopped by user');
    } finally {
      _revokeSwipe();
    }
  }

  /// For conditional nodes, evaluate the configured condition and return
  /// the branch target connected to true/false.
  Future<DesktopFlowNode> _resolveConditionalBranch(
    DesktopFlowNode condNode,
    DesktopFlow flow,
  ) async {
    final outEdges = flow.outgoingEdges(condNode.id);
    if (outEdges.isEmpty) {
      throw FlowExecutionException(
        'Conditional "${condNode.label}" has no branches.',
      );
    }
    final conditionMet = await _evaluateCondition(condNode);

    DesktopFlowEdge? trueEdge;
    DesktopFlowEdge? falseEdge;
    for (final edge in outEdges) {
      final label = edge.label?.toLowerCase();
      if (label == 'true' || label == 'success') trueEdge = edge;
      if (label == 'false' || label == 'failure') falseEdge = edge;
    }

    final legacy = outEdges
        .where(
          (e) => (e.label ?? '').isEmpty && e.id != condNode.onFailureEdgeId,
        )
        .iterator;
    if (trueEdge == null && legacy.moveNext()) trueEdge = legacy.current;
    if (falseEdge == null && legacy.moveNext()) falseEdge = legacy.current;

    final targetEdge = conditionMet ? trueEdge : falseEdge;
    if (targetEdge == null) {
      throw FlowExecutionException(
        'Conditional node "${condNode.label}" has no ${conditionMet ? "true" : "false"} branch',
      );
    }

    final targetNode = flow.findNode(targetEdge.toNodeId);
    if (targetNode == null) {
      throw FlowExecutionException(
        'Conditional branch target node not found: ${targetEdge.toNodeId}',
      );
    }

    _log.info(
      'FlowExec',
      'Conditional "${condNode.label}": ${conditionMet ? "TRUE" : "FALSE"} -> ${targetNode.label}',
    );

    return targetNode;
  }

  UIElement? visibleTarget(List<UIElement> elements, UITargetSelector? target) {
    if (target == null || !target.isDesktopSelector) {
      throw const FlowExecutionException('Choose a desktop target first.');
    }
    return _findElementInList(elements, target, requireEnabled: false);
  }

  Future<bool> _evaluateCondition(DesktopFlowNode node) async {
    final operator = node.effectiveCondition;
    final screen = await _getFlowScreenState(AutomationTier.accessibilityOnly);
    final element = visibleTarget(screen.elements, node.target);

    switch (operator) {
      case 'element_exists':
        return element != null;
      case 'element_missing':
        return element == null;
      case 'name_contains':
        return element != null &&
            element.name.toLowerCase().contains(_conditionNeedle(node));
      case 'name_equals':
        return element != null &&
            element.name.toLowerCase() == _conditionNeedle(node);
      case 'value_contains':
        return element != null &&
            (element.value ?? '').toLowerCase().contains(
              _conditionNeedle(node),
            );
      case 'value_equals':
        return element != null &&
            (element.value ?? '').toLowerCase() == _conditionNeedle(node);
      case 'role_equals':
        return element != null &&
            element.role.toLowerCase() == _conditionNeedle(node);
      case 'class_contains':
        return element != null &&
            (element.className ?? '').toLowerCase().contains(
              _conditionNeedle(node),
            );
      case 'enabled':
        return element?.isEnabled ?? false;
      case 'focused':
        return element?.isFocused ?? false;
      default:
        throw FlowExecutionException(
          'Unsupported condition operator "$operator".',
        );
    }
  }

  String _conditionNeedle(DesktopFlowNode node) {
    return (node.conditionValue ?? '').trim().toLowerCase();
  }

  // ═══════════════════════════════════════════════════════
  //  VISUAL TRIGGER EXECUTION
  // ═══════════════════════════════════════════════════════

  /// Execute a visual trigger node by waiting for the template to appear.
  Future<void> _executeVisualTrigger(DesktopFlowNode node) async {
    final templatePath = node.templateImagePath;
    if (templatePath == null || templatePath.isEmpty) {
      throw FlowExecutionException(
        'Visual Trigger: No template image configured',
      );
    }

    final threshold = node.matchThreshold ?? 0.8;
    final action = node.visualAction ?? 'click';
    final searchRegion = _visualSearchRegion(node);

    _log.info(
      'FlowExec',
      'Visual Trigger: waiting for "$templatePath" @ ${(threshold * 100).toInt()}%',
    );

    const timeout = Duration(seconds: 30);
    const pollInterval = Duration(milliseconds: 500);
    final started = DateTime.now();
    Map<String, dynamic>? match;
    var bestConfidence = 0.0;

    while (!_stopRequested && DateTime.now().difference(started) < timeout) {
      final rawResult = await _bridge.sendCommand('template_match', {
        'templatePath': templatePath,
        'threshold': threshold,
        if (searchRegion != null) 'searchRegion': searchRegion,
      });

      final result = rawResult is Map
          ? rawResult.map((key, value) => MapEntry(key.toString(), value))
          : <String, dynamic>{};
      final confidence = (result['confidence'] as num?)?.toDouble() ?? 0.0;
      if (confidence > bestConfidence) bestConfidence = confidence;

      if (result['found'] as bool? ?? false) {
        match = result;
        break;
      }

      await _delayInterruptibly(pollInterval);
    }

    if (_stopRequested) {
      throw const FlowExecutionException('Visual Trigger: stopped');
    }
    if (match == null) {
      throw FlowExecutionException(
        'Visual Trigger: Template not found within ${timeout.inSeconds}s (best ${(bestConfidence * 100).toInt()}%)',
      );
    }

    final matchX = (match['x'] as num?)?.toDouble();
    final matchY = (match['y'] as num?)?.toDouble();
    final confidence = (match['confidence'] as num?)?.toDouble() ?? 0.0;

    _log.info(
      'FlowExec',
      'Visual Trigger: Found at ($matchX, $matchY) confidence=${(confidence * 100).toInt()}%',
    );

    switch (action) {
      case 'click':
      case 'double_click':
      case 'right_click':
        if (matchX == null || matchY == null) {
          throw FlowExecutionException(
            'Visual Trigger: Match coordinates unavailable',
          );
        }
        await _dispatchInput(
          DesktopAction(
            type: action,
            x: matchX,
            y: matchY,
            button: action == 'right_click' ? 'right' : 'left',
            coordinateSpace: 'screen',
          ),
        );
        break;
      case 'wait':
        _log.info('FlowExec', 'Visual Trigger: Wait satisfied');
        break;
      case 'assert_exists':
        _log.info('FlowExec', 'Visual Trigger: Assert passed');
        break;
      default:
        throw FlowExecutionException(
          'Visual Trigger: Unsupported action "$action"',
        );
    }
  }

  Map<String, dynamic>? _visualSearchRegion(DesktopFlowNode node) {
    if (node.searchRegionX == null ||
        node.searchRegionY == null ||
        node.searchRegionWidth == null ||
        node.searchRegionHeight == null) {
      return null;
    }
    return {
      'x': node.searchRegionX,
      'y': node.searchRegionY,
      'width': node.searchRegionWidth,
      'height': node.searchRegionHeight,
    };
  }

  // ═══════════════════════════════════════════════════════
  //  UI DETECT EXECUTION
  // ═══════════════════════════════════════════════════════

  /// Execute a UI detect node — find elements by accessibility attributes.
  Future<void> _executeUIDetect(DesktopFlowNode node) async {
    final action = node.detectAction ?? 'click_first';

    _log.info(
      'FlowExec',
      'UI Detect: action=$action target=${node.target?.summary ?? "none"}',
    );

    // Guard: fail early if no attributes are configured
    if (node.target == null ||
        (node.target!.mode == UITargetMode.uiaAttribute &&
            !node.target!.hasAnyAttribute)) {
      throw FlowExecutionException(
        'UI Detect: No target attributes configured. '
        'Please pick an element or set attributes (name, role, automationId, className) first.',
      );
    }

    final output = (node.detectOutputKey ?? 'detected_element').trim();
    if ((action == 'count' || action == 'extract_text') &&
        (output.isEmpty ||
            output.contains(RegExp(r'[{}]')) ||
            const {'current_index', 'total_items'}.contains(output))) {
      throw const FlowExecutionException(
        'Choose a valid UI Detect output key.',
      );
    }
    // For actions that need a match (click_first, extract_text), poll
    // until the element appears — just like _waitForTargetElement does
    // for regular click nodes. This handles timing issues where the
    // previous node's action hasn't settled in the accessibility tree yet.
    final needsMatch = action == 'click_first' || action == 'extract_text';
    final deadline = DateTime.now().add(
      needsMatch ? _targetResolveTimeout : Duration.zero,
    );
    var loggedWaiting = false;
    List<UIElement> matches = [];

    do {
      final screenState = await _getFlowScreenState(
        AutomationTier.accessibilityOnly,
      );

      // Find matching elements
      matches = <UIElement>[];
      if (node.target != null) {
        for (final element in screenState.elements) {
          if (element.isOffscreen || !element.isEnabled) continue;
          if (_isSystemSurfaceElement(element)) continue;
          if (_elementMatchesTarget(element, node.target!)) {
            matches.add(element);
          }
        }
      }

      if (matches.isNotEmpty || !needsMatch) break;

      // Still no match — log once and retry
      if (!loggedWaiting) {
        _log.info('FlowExec', 'UI Detect: Waiting for ${node.target?.summary}');
        loggedWaiting = true;
      }
      if (DateTime.now().isAfter(deadline) || _stopRequested) break;
      await _delayInterruptibly(_targetResolvePollInterval);
    } while (true);

    _log.info(
      'FlowExec',
      'UI Detect: Found ${matches.length} matching elements',
    );

    switch (action) {
      case 'click_first':
        if (matches.isEmpty) {
          throw FlowExecutionException(
            'UI Detect: No matching element found for ${node.target?.summary}',
          );
        }
        final element = _pickBestMatch(matches, node.target!);
        final params = _targetParamsForElement(element);
        _log.info(
          'FlowExec',
          'UI Detect: Clicking best match at '
              '(${params['x']?.toStringAsFixed(0) ?? params['targetStableId']}'
              '${params['y'] != null ? ', ${params['y']!.toStringAsFixed(0)}' : ''})'
              ' from ${matches.length} candidates',
        );
        await _dispatchInput(
          DesktopAction(
            type: 'click',
            x: params['x'] as double?,
            y: params['y'] as double?,
            targetStableId: params['targetStableId'] as String?,
            coordinateSpace: 'screen',
          ),
        );
        break;

      case 'count':
        _log.info('FlowExec', 'UI Detect: Count = ${matches.length}');
        _executionContext[output] = matches.length.toString();
        break;

      case 'extract_text':
        if (matches.isEmpty) {
          throw FlowExecutionException(
            'UI Detect: No matching element found for text extraction',
          );
        }
        final textElement = _pickBestMatch(matches, node.target!);
        _executionContext[output] = (textElement.value ?? '').isNotEmpty
            ? textElement.value!
            : textElement.name;
        break;

      case 'wait_until_visible':
        // Poll for the element to appear (up to 10 seconds)
        const maxWait = Duration(seconds: 10);
        final start = DateTime.now();
        while (DateTime.now().difference(start) < maxWait && !_stopRequested) {
          final state = await _getFlowScreenState(
            AutomationTier.accessibilityOnly,
          );
          final found = state.elements.any(
            (e) =>
                !e.isOffscreen &&
                e.isEnabled &&
                _elementMatchesTarget(e, node.target!),
          );
          if (found) {
            _log.info('FlowExec', 'UI Detect: Element became visible');
            return;
          }
          await _delayInterruptibly(const Duration(milliseconds: 500));
        }
        throw FlowExecutionException(
          'UI Detect: Element did not appear within timeout',
        );

      default:
        throw FlowExecutionException('Unsupported UI Detect action "$action".');
    }
  }

  /// Pick the best match from attribute-matched elements using
  /// spatial proximity, size similarity, and text matching.
  UIElement _pickBestMatch(List<UIElement> matches, UITargetSelector target) {
    if (matches.length == 1 || !target.hasHint) return matches.first;

    UIElement? best;
    double bestScore = double.infinity; // lower = better

    for (final el in matches) {
      double score = 0;
      final bb = el.boundingBox;
      final elW = _asDouble(bb['width']);
      final elH = _asDouble(bb['height']);
      final cx = _asDouble(bb['x']) + elW / 2;
      final cy = _asDouble(bb['y']) + elH / 2;

      // 1. Spatial proximity (primary signal — Euclidean distance)
      if (target.hintX != null && target.hintY != null) {
        final dx = cx - target.hintX!;
        final dy = cy - target.hintY!;
        score += sqrt(dx * dx + dy * dy);
      }

      // 2. Size similarity penalty (amplified to differentiate same-area elements)
      if (target.hintWidth != null && target.hintHeight != null) {
        final wRatio =
            (elW - target.hintWidth!).abs() / max(target.hintWidth!, 1.0);
        final hRatio =
            (elH - target.hintHeight!).abs() / max(target.hintHeight!, 1.0);
        score += (wRatio + hRatio) * 50;
      }

      // 3. Text/value match bonus (subtract to reward matches)
      if (target.hintValue != null && target.hintValue!.isNotEmpty) {
        if ((el.value != null && el.value == target.hintValue) ||
            el.name == target.hintValue) {
          score -= 100; // strong bonus for exact text match
        }
      }

      if (best == null || score < bestScore) {
        best = el;
        bestScore = score;
      }
    }

    _log.info(
      'FlowExec',
      'UI Detect: Best match score=${bestScore.toStringAsFixed(1)} at (${_asDouble(best!.boundingBox['x']).toStringAsFixed(0)}, ${_asDouble(best.boundingBox['y']).toStringAsFixed(0)}) hint=(${target.hintX?.toStringAsFixed(0) ?? '?'}, ${target.hintY?.toStringAsFixed(0) ?? '?'})',
    );

    return best;
  }

  /// Check if a UI element matches a target selector.
  bool _elementMatchesTarget(UIElement element, UITargetSelector target) {
    switch (target.mode) {
      case UITargetMode.browserDom:
        return false;
      case UITargetMode.coordinate:
        return _matchesCoordinateTarget(element, target);
      case UITargetMode.stableId:
        return target.stableId != null && element.stableId == target.stableId;
      case UITargetMode.uiaAttribute:
        return _matchesAttributes(element, target);
    }
  }

  // ═══════════════════════════════════════════════════════════════
  //  UNLOCK NODE
  // ═══════════════════════════════════════════════════════════════

  Future<void> _executeUnlock(DesktopFlowNode node, String flowId) async {
    final password = await _credentials.getUnlockPassword(
      node.id,
      flowId: flowId,
    );
    if (password == null || password.isEmpty) {
      throw FlowExecutionException(
        'No unlock password configured for node "${node.label}"',
      );
    }

    _log.info('FlowExec', 'Sending unlock command to desktop agent');

    // sendCommand returns response['data'] on success, throws
    // PythonBridgeException on failure — no need to check 'success' key.
    _checkStopped();
    await _bridge.sendCommand('unlock_desktop', {'password': password});

    _log.info('FlowExec', 'Unlock command completed');
  }

  // ═══════════════════════════════════════════════════════════════
  //  DATA ITERATOR NODE
  // ═══════════════════════════════════════════════════════════════

  Future<Map<String, dynamic>> _browserRequest(
    String operation,
    UITargetSelector target, [
    Map<String, dynamic> options = const {},
  ]) async {
    if (_browser == null || target.browser == null) {
      throw FlowExecutionException(
        'Pick a browser DOM target with the updated extension connected.',
      );
    }
    if (_stopRequested) throw FlowExecutionException('Flow stopped');
    return _browser.request(operation, target.browser!, options);
  }

  /// The preview and the runner use exactly the same extraction settings.
  Future<Map<String, dynamic>> previewIterator(DesktopFlowNode node) async {
    final target = node.containerTarget;
    final config = node.dataIteratorConfig ?? const DataIteratorConfig();
    if (target == null) {
      throw FlowExecutionException('Pick a Data Iterator container first.');
    }
    _validateSelector(target);
    if (target.mode == UITargetMode.browserDom) {
      if (_browser == null || target.browser == null) {
        throw FlowExecutionException('Browser DOM target is not configured.');
      }
      return _browser.request('extract', target.browser!, config.toJson());
    }
    final result = await _bridge.sendCommand('enumerate_children', {
      ...target.toJson(),
      'sortBy': config.direction.name,
      ...config.toJson(),
    });
    return Map<String, dynamic>.from(result as Map);
  }

  Future<void> executeDataIterator(
    DesktopFlowNode node,
    DesktopFlow flow, {
    void Function(FlowStepProgress)? onProgress,
  }) async {
    if (!_activeIterators.add(node.id)) {
      throw FlowExecutionException(
        'Recursive iterator cycle at ${node.label}.',
      );
    }
    try {
      await _executeDataIterator(node, flow, onProgress: onProgress);
    } finally {
      _activeIterators.remove(node.id);
    }
  }

  Future<void> _executeDataIterator(
    DesktopFlowNode node,
    DesktopFlow flow, {
    void Function(FlowStepProgress)? onProgress,
  }) async {
    final config = node.dataIteratorConfig ?? const DataIteratorConfig();
    final variable = config.contextVariableName.trim();
    if (!RegExp(r'^[a-zA-Z_][a-zA-Z0-9_]*$').hasMatch(variable) ||
        {'current_index', 'total_items'}.contains(variable)) {
      throw FlowExecutionException(
        'Iterator variable must be a unique identifier, for example current_item.',
      );
    }
    if (config.delayBetweenMs < 0) {
      throw FlowExecutionException('Iterator delay cannot be negative.');
    }
    final body = _loopBody(node, flow);
    final done = _resolveLabeledBranch(node, flow, const ['done']);
    if (body == null || body.id == node.id || body.id == done?.id) {
      throw FlowExecutionException(
        'Connect the Data Iterator Body output to the per-record actions.',
      );
    }
    final data = await previewIterator(node);
    final children = (data['children'] as List?) ?? [];
    if (children.isEmpty) {
      throw FlowExecutionException(
        'Data Iterator found no items. Preview the selected container and filters.',
      );
    }
    final savedContext = Map<String, String>.from(_executionContext);
    var failures = 0;
    var completed = 0;
    try {
      for (var i = 0; i < children.length && !_stopRequested; i++) {
        final child = Map<String, dynamic>.from(children[i] as Map);
        _executionContext
          ..clear()
          ..addAll(savedContext)
          ..removeWhere(
            (key, _) => key == variable || key.startsWith('$variable.'),
          );
        final value = child['value']?.toString() ?? '';
        _executionContext[variable] = value.isNotEmpty
            ? value
            : child['name']?.toString() ?? '';
        _executionContext['current_index'] = '$i';
        _executionContext['total_items'] = '${children.length}';
        final fields = child['fields'] as Map? ?? {};
        for (final entry in fields.entries) {
          _executionContext['$variable.${entry.key}'] = entry.value.toString();
        }
        final progress = FlowStepProgress(
          flowId: flow.id,
          status: 'iterator_step',
          message: 'Record ${i + 1}/${children.length}',
          currentStep: i + 1,
          totalSteps: children.length,
          nodeLabel: node.label,
          nodeId: node.id,
        );
        _currentProgress = progress;
        onProgress?.call(progress);
        notifyListeners();
        try {
          if (config.clickEachItem) {
            if (node.containerTarget!.mode == UITargetMode.browserDom) {
              await _browserRequest(
                'click',
                UITargetSelector(
                  mode: UITargetMode.browserDom,
                  browser: {
                    ...node.containerTarget!.browser!,
                    'selector': child['selector'],
                  },
                ),
              );
            } else {
              final x = (child['centerX'] as num?)?.toDouble();
              final y = (child['centerY'] as num?)?.toDouble();
              if (x == null || y == null) {
                throw FlowExecutionException(
                  'Iterator item has no click position.',
                );
              }
              await _dispatchInput(
                DesktopAction(
                  type: 'click',
                  x: x,
                  y: y,
                  coordinateSpace: 'screen',
                ),
              );
            }
            await _delayInterruptibly(const Duration(milliseconds: 200));
          }
          await _executeIteratorBody(body, node, done, flow, onProgress);
          if (!_stopRequested) completed++;
        } catch (error) {
          if (_stopRequested) break;
          if (!config.continueOnError) rethrow;
          failures++;
          _log.warn('FlowExec', 'Data Iterator record ${i + 1} failed: $error');
          final failureProgress = FlowStepProgress(
            flowId: flow.id,
            status: 'iterator_item_failed',
            message: 'Record ${i + 1}/${children.length} failed: $error',
            currentStep: i + 1,
            totalSteps: children.length,
            nodeLabel: node.label,
            nodeId: node.id,
          );
          _currentProgress = failureProgress;
          onProgress?.call(failureProgress);
          notifyListeners();
        }
        if (i < children.length - 1) {
          await _delayInterruptibly(
            Duration(milliseconds: config.delayBetweenMs),
          );
        }
      }
    } finally {
      _executionContext
        ..clear()
        ..addAll(savedContext);
    }
    _log.info(
      'FlowExec',
      'Data Iterator: $completed completed, $failures failed, ${children.length} total',
    );
    if (failures > 0) {
      throw FlowExecutionException(
        'Data Iterator completed $completed records with $failures failures. See the execution log.',
      );
    }
  }

  DesktopFlowNode? _loopBody(DesktopFlowNode loop, DesktopFlow flow) =>
      _resolveLabeledBranch(loop, flow, const ['body']) ??
      _resolveSuccessBranch(loop, flow);

  DesktopFlowNode? _loopDone(DesktopFlowNode loop, DesktopFlow flow) {
    final done = _resolveLabeledBranch(loop, flow, const ['done']);
    if (done != null || loop.nodeType != DesktopFlowNodeType.repeat) {
      return done;
    }
    // Legacy Repeat graphs could use two unlabeled edges, body then exit.
    final edges = flow
        .outgoingEdges(loop.id)
        .where((e) => (e.label ?? '').isEmpty && e.id != loop.onFailureEdgeId)
        .toList();
    return edges.length > 1 ? flow.findNode(edges[1].toNodeId) : null;
  }

  final _activeLoops = <String, String?>{};
  Future<DesktopFlowNode?> _runLoop(
    DesktopFlowNode loop,
    DesktopFlow flow,
    void Function(FlowStepProgress)? onProgress,
  ) async {
    if (_activeLoops.containsKey(loop.id)) {
      final kind = loop.nodeType == DesktopFlowNodeType.dataIterator
          ? 'iterator'
          : 'Repeat';
      throw FlowExecutionException('Recursive $kind cycle at ${loop.label}');
    }
    final done = _loopDone(loop, flow);
    _activeLoops[loop.id] = done?.id;
    try {
      if (loop.nodeType == DesktopFlowNodeType.dataIterator) {
        await executeDataIterator(loop, flow, onProgress: onProgress);
      } else {
        final count = loop.repeatCount ?? 1;
        final body = _loopBody(loop, flow);
        if (body == null || (!loop.repeatUntilStopped && count < 1)) {
          throw const FlowExecutionException(
            'Repeat requires a Body and a positive count.',
          );
        }
        for (var n = 0; loop.repeatUntilStopped || n < count; n++) {
          _checkStopped();
          await _executeIteratorBody(body, loop, done, flow, onProgress);
          // Even a zero-delay body must give the overlay and remote Stop
          // an event-loop turn. Never route cancellation to Done or Failure.
          if (loop.repeatUntilStopped) {
            _checkStopped();
            await Future<void>.delayed(const Duration(milliseconds: 16));
          }
        }
      }
      _checkStopped();
      return done;
    } finally {
      _activeLoops.remove(loop.id);
    }
  }

  Future<void> _executeIteratorBody(
    DesktopFlowNode first,
    DesktopFlowNode iterator,
    DesktopFlowNode? done,
    DesktopFlow flow,
    void Function(FlowStepProgress)? onProgress,
  ) async {
    DesktopFlowNode? current = first;
    final visited = <String>{};

    void emitBodyProgress(DesktopFlowNode step, String status, String message) {
      final progress = FlowStepProgress(
        flowId: flow.id,
        status: status,
        message: message,
        currentStep: _actionCount,
        totalSteps: _plannedActions,
        nodeId: step.id,
        nodeLabel: step.label,
      );
      _currentProgress = progress;
      onProgress?.call(progress);
      notifyListeners();
    }

    while (current != null && !_stopRequested) {
      if (current.id == iterator.id ||
          current.id == done?.id ||
          _activeLoops.containsValue(current.id) ||
          current.nodeType == DesktopFlowNodeType.done) {
        break;
      }
      if (!visited.add(current.id)) {
        throw FlowExecutionException(
          'Cycle inside ${iterator.nodeType == DesktopFlowNodeType.repeat ? "Repeat" : "iterator"} body at ${current.label}. Connect the body back to its loop.',
        );
      }
      final step = current;
      if (!_isControl(step)) _actionCount++;
      emitBodyProgress(step, 'step_executing', step.label);
      _checkStopped();
      try {
        if (step.nodeType == DesktopFlowNodeType.conditional) {
          current = await _resolveConditionalBranch(step, flow);
        } else if (step.nodeType == DesktopFlowNodeType.dataIterator ||
            step.nodeType == DesktopFlowNodeType.repeat) {
          current = await _runLoop(step, flow, onProgress);
        } else {
          await _executeNode(step, flow);
          emitBodyProgress(
            step,
            'step_completed',
            _lastActionDetail ?? '${step.label} completed',
          );
          current = _resolveSuccessBranch(step, flow);
        }
      } catch (error) {
        _checkStopped();
        if (step.nodeType == DesktopFlowNodeType.conditional) rethrow;
        final failure = _resolveFailureBranch(step, flow);
        if (failure == null) rethrow;
        current = failure;
      }
      await _delayInterruptibly(
        Duration(milliseconds: step.settleDelayMs ?? 200),
      );
    }
  }
}

/// Thrown when a flow execution step fails.
class FlowExecutionException implements Exception {
  final String message;
  const FlowExecutionException(this.message);
  @override
  String toString() => 'FlowExecutionException: $message';
}
