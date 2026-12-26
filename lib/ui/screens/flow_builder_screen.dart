import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:provider/provider.dart';
import 'package:window_manager/window_manager.dart';

import '../../core/di/service_locator.dart';
import '../../features/desktop_automation/models/desktop_flow_models.dart';
import '../../features/desktop_automation/providers/flow_builder_provider.dart';
import '../theme/app_colors.dart';
import '../widgets/browser_target_editor.dart';
import '../widgets/flow_tooltip.dart';
import '../../features/desktop_automation/services/flow_execution_service.dart';
import '../../features/desktop_automation/services/flow_trigger_service.dart';

/// Production-grade visual flow builder with infinite canvas, draggable nodes,
/// edge drawing, node palette, and configuration panel.
class FlowBuilderScreen extends StatefulWidget {
  const FlowBuilderScreen({super.key});

  @override
  State<FlowBuilderScreen> createState() => _FlowBuilderScreenState();
}

class _FlowBuilderScreenState extends State<FlowBuilderScreen> {
  final TransformationController _transformCtrl = TransformationController();
  String? _draggingNodeId;
  final Map<String, String> _scrollTestResults = {};
  bool _testingScroll = false;

  static const double _canvasSize = 20000.0;

  // ── Edge connection drag state ──
  Offset? _pendingEdgeStart; // Canvas-space start of rubber-band
  Offset? _pendingEdgeEnd; // Canvas-space end of rubber-band (follows cursor)
  String? _pendingEdgeLabel; // "success" or "failure"

  @override
  void initState() {
    super.initState();
    // Center the camera on the middle of the canvas so the initial
    // Start/Done nodes are visible and users have room in every direction.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _centerCameraOnNodes();
    });
  }

  @override
  void dispose() {
    _transformCtrl.dispose();
    super.dispose();
  }

  /// Centers the camera viewport on the Start node (or canvas center).
  void _centerCameraOnNodes() {
    final provider = context.read<FlowBuilderProvider>();
    final flow = provider.currentFlow;
    if (flow == null) return;

    // Find the Start node or fall back to canvas center
    double targetX = _canvasSize / 2;
    double targetY = _canvasSize / 2;
    for (final node in flow.nodes) {
      if (node.nodeType == DesktopFlowNodeType.start) {
        targetX = node.x + _nodeWidth / 2;
        targetY = node.y + _nodeHeight / 2;
        break;
      }
    }

    // Compute offset to center the target in the viewport
    final viewSize = context.size;
    if (viewSize == null) return;
    // Account for the palette sidebar (180px)
    final viewportW = viewSize.width - 180;
    final viewportH = viewSize.height;

    final dx = -(targetX - viewportW / 2);
    final dy = -(targetY - viewportH / 2);

    _transformCtrl.value = Matrix4.translationValues(dx, dy, 0);
  }

  @override
  Widget build(BuildContext context) {
    return Consumer<FlowBuilderProvider>(
      builder: (context, provider, _) {
        final flow = provider.currentFlow;
        if (flow == null) return const SizedBox.shrink();

        return Focus(
          autofocus: true,
          onKeyEvent: (node, event) {
            if (event is KeyDownEvent &&
                (event.logicalKey == LogicalKeyboardKey.delete ||
                    event.logicalKey == LogicalKeyboardKey.backspace)) {
              // Don't delete nodes when a text field has focus —
              // let the key event propagate to the text input instead.
              final primaryFocus = FocusManager.instance.primaryFocus;
              if (primaryFocus?.context != null &&
                  primaryFocus!.context!
                          .findAncestorWidgetOfExactType<EditableText>() !=
                      null) {
                return KeyEventResult.ignored;
              }
              final selectedId = provider.selectedNodeId;
              if (selectedId != null) {
                final selectedNode = provider.selectedNode;
                if (selectedNode != null &&
                    selectedNode.nodeType != DesktopFlowNodeType.start &&
                    selectedNode.nodeType != DesktopFlowNodeType.done) {
                  provider.removeNode(selectedId);
                  return KeyEventResult.handled;
                }
              }
            }
            return KeyEventResult.ignored;
          },
          child: LayoutBuilder(
            builder: (context, constraints) {
              // Keep the canvas and settings usable while a split window is
              // resized. Scroll the workspace when its controls cannot fit.
              final width = math.max(constraints.maxWidth, 800.0);
              final height = math.max(constraints.maxHeight, 360.0);
              return SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SizedBox(
                  width: width,
                  child: SingleChildScrollView(
                    child: SizedBox(
                      height: height,
                      child: Column(
                        children: [
                          _buildToolbar(provider, flow),
                          Expanded(
                            child: Row(
                              children: [
                                _buildNodePalette(provider),
                                Expanded(child: _buildCanvas(provider, flow)),
                                if (provider.selectedNode != null)
                                  _buildConfigPanel(provider),
                              ],
                            ),
                          ),
                          if (provider.progressLog.isNotEmpty ||
                              provider.isExecuting)
                            _buildExecutionLog(provider),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }

  // ═══════════════════════════════════════════════════════
  //  TOOLBAR
  // ═══════════════════════════════════════════════════════

  Future<bool> _saveDraft(FlowBuilderProvider provider) async {
    try {
      await provider.saveFlow();
      return !provider.isDirty;
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Could not save flow: $error')));
      }
      return false;
    }
  }

  Future<void> _leaveBuilder(
    FlowBuilderProvider provider,
    DesktopFlow draft,
  ) async {
    if (provider.isDirty) {
      final choice = await showDialog<String>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Save changes?'),
          content: Text('You have unsaved changes in “${draft.name}”.'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'cancel'),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, 'discard'),
              child: const Text('Discard'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, 'save'),
              child: const Text('Save'),
            ),
          ],
        ),
      );
      if (!mounted || !identical(provider.currentFlow, draft)) return;
      if (choice == 'save') {
        if (!await _saveDraft(provider)) return;
      } else if (choice != 'discard') {
        return;
      }
    }
    if (mounted && identical(provider.currentFlow, draft)) {
      provider.closeBuilder();
    }
  }

  Widget _buildToolbar(FlowBuilderProvider provider, DesktopFlow flow) {
    return Container(
      height: 52,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: const BoxDecoration(
        color: AppColors.surface,
        border: Border(bottom: BorderSide(color: AppColors.border)),
      ),
      child: Row(
        children: [
          // Back button
          IconButton(
            onPressed: () => _leaveBuilder(provider, flow),
            icon: const Icon(Icons.arrow_back, color: AppColors.textSecondary),
            tooltip: 'Back to list',
          ),
          const SizedBox(width: 8),
          // Flow name
          Expanded(
            child: Row(
              children: [
                const Icon(
                  Icons.account_tree_rounded,
                  color: AppColors.accent,
                  size: 18,
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    flow.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: AppColors.textPrimary,
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (provider.isDirty)
                  const Padding(
                    padding: EdgeInsets.only(left: 6),
                    child: Text(
                      '●',
                      style: TextStyle(color: AppColors.warning, fontSize: 10),
                    ),
                  ),
              ],
            ),
          ),
          // Trigger indicator
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 180),
            child: _buildTriggerChip(flow.trigger),
          ),
          const SizedBox(width: 12),
          // Save button
          _toolbarButton(
            icon: Icons.save_outlined,
            label: 'Save',
            onPressed: provider.isDirty ? () => _saveDraft(provider) : null,
          ),
          const SizedBox(width: 8),
          // Export button
          _toolbarButton(
            icon: Icons.file_upload_outlined,
            label: 'Export',
            onPressed: () async {
              if (provider.isDirty && !await _saveDraft(provider)) return;
              if (mounted && identical(provider.currentFlow, flow)) {
                await provider.exportCurrentFlow();
              }
            },
          ),
          const SizedBox(width: 8),
          // Run / Stop button
          provider.isExecuting
              ? _toolbarButton(
                  icon: Icons.stop,
                  label: 'Stop',
                  color: AppColors.error,
                  onPressed: provider.stopFlow,
                )
              : _toolbarButton(
                  icon: Icons.play_arrow,
                  label: 'Run',
                  color: AppColors.success,
                  onPressed: () => provider.runFlow(),
                ),
        ],
      ),
    );
  }

  Widget _buildTriggerChip(FlowTrigger trigger) {
    if (!getIt.isRegistered<FlowTriggerService>()) {
      return _triggerButton(trigger);
    }
    final runtime = getIt<FlowTriggerService>();
    final id = context.read<FlowBuilderProvider>().currentFlow!.id;
    return ListenableBuilder(
      listenable: runtime,
      builder: (context, _) {
        final issue = runtime.issue(id);
        if (issue == null) return _triggerButton(trigger);
        return Tooltip(
          message: issue,
          child: _triggerButton(trigger, warning: true),
        );
      },
    );
  }

  Widget _triggerButton(FlowTrigger trigger, {bool warning = false}) {
    return InkWell(
      onTap: () => _showTriggerDialog(context),
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: AppColors.surfaceVariant,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: AppColors.border),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              warning ? Icons.warning_amber : _triggerIcon(trigger.type),
              size: 14,
              color: warning ? AppColors.warning : AppColors.secondary,
            ),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                trigger.summary,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: AppColors.textSecondary,
                  fontSize: 12,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  IconData _triggerIcon(FlowTriggerType type) {
    switch (type) {
      case FlowTriggerType.manual:
        return Icons.touch_app;
      case FlowTriggerType.hotkey:
        return Icons.keyboard;
      case FlowTriggerType.elementAppear:
        return Icons.visibility;
      case FlowTriggerType.scheduled:
        return Icons.schedule;
    }
  }

  Widget _toolbarButton({
    required IconData icon,
    required String label,
    Color? color,
    VoidCallback? onPressed,
  }) {
    return TextButton.icon(
      onPressed: onPressed,
      icon: Icon(icon, size: 16),
      label: Text(label, style: const TextStyle(fontSize: 13)),
      style: TextButton.styleFrom(
        foregroundColor: onPressed == null
            ? AppColors.textMuted
            : (color ?? AppColors.textSecondary),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      ),
    );
  }

  // ═══════════════════════════════════════════════════════
  //  NODE PALETTE (left sidebar)
  // ═══════════════════════════════════════════════════════

  Widget _buildNodePalette(FlowBuilderProvider provider) {
    // Exclude start and done — they are auto-placed
    final types = DesktopFlowNodeType.values
        .where(
          (t) =>
              t != DesktopFlowNodeType.start &&
              t != DesktopFlowNodeType.done &&
              t != DesktopFlowNodeType.hotkey,
        )
        .toList();

    return Container(
      width: 180,
      decoration: const BoxDecoration(
        color: AppColors.surface,
        border: Border(right: BorderSide(color: AppColors.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(14, 14, 14, 8),
            child: Text(
              'NODES',
              style: TextStyle(
                color: AppColors.textMuted,
                fontSize: 11,
                fontWeight: FontWeight.w600,
                letterSpacing: 1.2,
              ),
            ),
          ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              itemCount: types.length,
              itemBuilder: (context, index) {
                final type = types[index];
                return _PaletteItem(
                  type: type,
                  onTap: () async {
                    // Unlock node — requires Administrator permission once for background service & firewall setup
                    if (type == DesktopFlowNodeType.unlock) {
                      await _handleUnlockNodeAdd(provider);
                      return;
                    }
                    _addNodeToCanvas(provider, type);
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  // ═══════════════════════════════════════════════════════
  //  CANVAS
  // ═══════════════════════════════════════════════════════

  Widget _buildCanvas(FlowBuilderProvider provider, DesktopFlow flow) {
    return GestureDetector(
      onTap: () {
        // Deselect when tapping canvas
        provider.selectNode(null);
        provider.cancelConnection();
      },
      child: ClipRect(
        child: Container(
          color: AppColors.background,
          child: InteractiveViewer(
            transformationController: _transformCtrl,
            boundaryMargin: const EdgeInsets.all(100000),
            constrained: false,
            clipBehavior: Clip.hardEdge,
            minScale: 0.3,
            maxScale: 3.0,
            child: SizedBox(
              width: _canvasSize,
              height: _canvasSize,
              child: CustomPaint(
                painter: _GridPainter(),
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    // ── Edges (drawn behind nodes) ──
                    CustomPaint(
                      painter: _EdgePainter(
                        nodes: flow.nodes,
                        edges: flow.edges,
                        executingNodeId: provider.executingNodeId,
                        pendingEdgeStart: _pendingEdgeStart,
                        pendingEdgeEnd: _pendingEdgeEnd,
                        pendingEdgeLabel: _pendingEdgeLabel,
                      ),
                      size: const Size(_canvasSize, _canvasSize),
                    ),
                    // ── Edge cut targets (between edges and nodes) ──
                    ...flow.edges.map(
                      (edge) => _buildEdgeCutTarget(provider, flow, edge),
                    ),
                    // ── Nodes ──
                    ...flow.nodes.map(
                      (node) => _buildNodeWidget(provider, node),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  // Node dimensions (must match _NodeCard / _EdgePainter)
  static const double _nodeWidth = 170.0;
  static const double _nodeHeight = 80.0; // approximate min height

  Widget _buildNodeWidget(FlowBuilderProvider provider, DesktopFlowNode node) {
    final isSelected = provider.selectedNodeId == node.id;
    final isExecuting = provider.executingNodeId == node.id;
    final isConnecting = provider.connectingFromNodeId != null;
    final isConnectionSource = provider.connectingFromNodeId == node.id;

    return Positioned(
      left: node.x,
      top: node.y,
      child: SizedBox(
        width: _nodeWidth,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // ── Input port (top-center) ──
            if (node.nodeType != DesktopFlowNodeType.start)
              GestureDetector(
                onTap: () {
                  if (isConnecting) {
                    provider.completeConnection(node.id);
                    setState(() {
                      _pendingEdgeStart = null;
                      _pendingEdgeEnd = null;
                      _pendingEdgeLabel = null;
                    });
                  }
                },
                child: _PortDot(
                  color: isConnecting && !isConnectionSource
                      ? AppColors.secondary
                      : AppColors.textMuted,
                  isInput: true,
                  pulsing: isConnecting && !isConnectionSource,
                ),
              )
            else
              const SizedBox(height: 12),

            // ── The node card body (draggable) ──
            GestureDetector(
              onTap: () {
                if (isConnecting) {
                  provider.completeConnection(node.id);
                  setState(() {
                    _pendingEdgeStart = null;
                    _pendingEdgeEnd = null;
                    _pendingEdgeLabel = null;
                  });
                } else {
                  provider.selectNode(node.id);
                }
              },
              onPanStart: (details) {
                _draggingNodeId = node.id;
              },
              onPanUpdate: (details) {
                if (_draggingNodeId == node.id) {
                  final scale = _transformCtrl.value.getMaxScaleOnAxis();
                  provider.moveNode(
                    node.id,
                    node.x + details.delta.dx / scale,
                    node.y + details.delta.dy / scale,
                  );
                }
              },
              onPanEnd: (_) => _draggingNodeId = null,
              child: _NodeCard(
                node: node,
                isSelected: isSelected,
                isExecuting: isExecuting,
                isConnecting: isConnecting,
                onDelete:
                    node.nodeType != DesktopFlowNodeType.start &&
                        node.nodeType != DesktopFlowNodeType.done
                    ? () => provider.removeNode(node.id)
                    : null,
              ),
            ),

            if (node.nodeType != DesktopFlowNodeType.done)
              node.nodeType == DesktopFlowNodeType.dataIterator ||
                      node.nodeType == DesktopFlowNodeType.repeat
                  ? Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        _buildOutputPort(
                          provider: provider,
                          node: node,
                          label: 'body',
                          color: const Color(0xFF06b6d4),
                          isConnectionSource: isConnectionSource,
                          portOffsetX: _nodeWidth / 2 - 32,
                        ),
                        const SizedBox(width: 4),
                        _buildOutputPort(
                          provider: provider,
                          node: node,
                          label: 'done',
                          color: AppColors.success,
                          isConnectionSource: isConnectionSource,
                          portOffsetX: _nodeWidth / 2,
                        ),
                        const SizedBox(width: 4),
                        _buildOutputPort(
                          provider: provider,
                          node: node,
                          label: 'failure',
                          color: AppColors.error,
                          isConnectionSource: isConnectionSource,
                          portOffsetX: _nodeWidth / 2 + 32,
                        ),
                      ],
                    )
                  : Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        _buildOutputPort(
                          provider: provider,
                          node: node,
                          label:
                              node.nodeType == DesktopFlowNodeType.conditional
                              ? 'true'
                              : 'success',
                          color: AppColors.success,
                          isConnectionSource: isConnectionSource,
                          portOffsetX: _nodeWidth / 2 - 16,
                        ),
                        if (node.nodeType == DesktopFlowNodeType.start)
                          const SizedBox(width: 32)
                        else ...[
                          const SizedBox(width: 8),
                          _buildOutputPort(
                            provider: provider,
                            node: node,
                            label:
                                node.nodeType == DesktopFlowNodeType.conditional
                                ? 'false'
                                : 'failure',
                            color: AppColors.error,
                            isConnectionSource: isConnectionSource,
                            portOffsetX: _nodeWidth / 2 + 16,
                          ),
                        ],
                      ],
                    )
            else
              const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }

  /// Build a single output port with drag-to-connect behavior.
  Widget _buildOutputPort({
    required FlowBuilderProvider provider,
    required DesktopFlowNode node,
    required String label,
    required Color color,
    required bool isConnectionSource,
    required double portOffsetX,
  }) {
    return GestureDetector(
      onPanStart: (_) {
        provider.startConnecting(node.id, label: label);
        setState(() {
          _pendingEdgeStart = Offset(
            node.x + portOffsetX,
            node.y + _nodeHeight + 14,
          );
          _pendingEdgeEnd = _pendingEdgeStart;
          _pendingEdgeLabel = label;
        });
      },
      onPanUpdate: (details) {
        if (_pendingEdgeEnd != null) {
          final scale = _transformCtrl.value.getMaxScaleOnAxis();
          setState(() {
            _pendingEdgeEnd = Offset(
              _pendingEdgeEnd!.dx + details.delta.dx / scale,
              _pendingEdgeEnd!.dy + details.delta.dy / scale,
            );
          });
        }
      },
      onPanEnd: (_) {
        if (_pendingEdgeEnd != null && provider.connectingFromNodeId != null) {
          final flow = provider.currentFlow;
          if (flow != null) {
            for (final target in flow.nodes) {
              if (target.id == node.id) continue;
              final targetRect = Rect.fromLTWH(
                target.x - 20,
                target.y - 20,
                _nodeWidth + 40,
                _nodeHeight + 40,
              );
              if (targetRect.contains(_pendingEdgeEnd!)) {
                provider.completeConnection(target.id);
                break;
              }
            }
          }
        }
        provider.cancelConnection();
        setState(() {
          _pendingEdgeStart = null;
          _pendingEdgeEnd = null;
          _pendingEdgeLabel = null;
        });
      },
      child: FlowTooltip(
        message: '$label — drag to connect',
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _PortDot(
              color: isConnectionSource && provider.connectingEdgeLabel == label
                  ? color
                  : color.withValues(alpha: 0.5),
              isInput: false,
              pulsing: false,
            ),
            Text(
              _portSymbol(label),
              style: TextStyle(
                fontSize: 8,
                color: color.withValues(alpha: 0.7),
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ═══════════════════════════════════════════════════════
  bool _isFailureLabel(String? label) {
    return label == 'failure' || label == 'false';
  }

  String _portSymbol(String label) {
    switch (label) {
      case 'body':
        return 'B';
      case 'done':
        return 'D';
      case 'success':
      case 'true':
        return String.fromCharCode(0x2713);
      case 'failure':
      case 'false':
        return String.fromCharCode(0x2717);
      default:
        return '-';
    }
  }

  //  EDGE CUT TARGETS
  // ═══════════════════════════════════════════════════════

  Widget _buildEdgeCutTarget(
    FlowBuilderProvider provider,
    DesktopFlow flow,
    DesktopFlowEdge edge,
  ) {
    final fromNode = flow.findNode(edge.fromNodeId);
    final toNode = flow.findNode(edge.toNodeId);
    if (fromNode == null || toNode == null) return const SizedBox.shrink();

    // Calculate midpoint (same logic as EdgePainter)
    const nodeWidth = 170.0;
    const nodeHeight = 80.0;
    final loop =
        fromNode.nodeType == DesktopFlowNodeType.dataIterator ||
        fromNode.nodeType == DesktopFlowNodeType.repeat;
    final portOffsetX = loop
        ? nodeWidth / 2 +
              (_isFailureLabel(edge.label)
                  ? 32
                  : edge.label == 'done'
                  ? 0
                  : -32)
        : _isFailureLabel(edge.label)
        ? nodeWidth / 2 + 16
        : nodeWidth / 2 - 16;

    final fromX = fromNode.x + portOffsetX;
    final fromY = fromNode.y + nodeHeight + 14;
    final toX = toNode.x + nodeWidth / 2;
    final toY = toNode.y;

    final midX = (fromX + toX) / 2;
    final midY = (fromY + toY) / 2;

    final edgeColor = _isFailureLabel(edge.label)
        ? AppColors.error
        : AppColors.success;

    return Positioned(
      left: midX - 14,
      top: midY - 14,
      child: _EdgeCutButton(
        color: edgeColor,
        onCut: () => provider.removeEdge(edge.id),
      ),
    );
  }

  // ═══════════════════════════════════════════════════════
  //  CONFIG PANEL (right sidebar)
  // ═══════════════════════════════════════════════════════

  Widget _buildConfigPanel(FlowBuilderProvider provider) {
    final node = provider.selectedNode!;

    return SizedBox(
      width: 300,
      height: double.infinity,
      child: Material(
        color: AppColors.surface,
        shape: const Border(left: BorderSide(color: AppColors.border)),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Header
              Row(
                children: [
                  Icon(
                    _nodeIcon(node.nodeType),
                    color: AppColors.accent,
                    size: 20,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      node.nodeType.displayName,
                      style: const TextStyle(
                        color: AppColors.textPrimary,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              const Divider(color: AppColors.divider),
              const SizedBox(height: 12),

              // Label
              _configField('Label', node.label, (val) {
                node.label = val;
                provider.updateNode(node);
              }),

              // Type-specific fields
              if (node.configurationError case final error?)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text(
                    error,
                    style: const TextStyle(color: AppColors.error),
                  ),
                ),
              ..._buildTypeSpecificFields(provider, node),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _buildTypeSpecificFields(
    FlowBuilderProvider provider,
    DesktopFlowNode node,
  ) {
    final widgets = <Widget>[];

    switch (node.nodeType) {
      case DesktopFlowNodeType.click:
      case DesktopFlowNodeType.doubleClick:
      case DesktopFlowNodeType.rightClick:
        if (node.nodeType != DesktopFlowNodeType.rightClick &&
            (node.target?.mode != UITargetMode.browserDom ||
                node.clickButton != 'left')) {
          widgets.add(
            _buildDropdown<String>(
              label: 'Mouse button',
              value: node.clickButton,
              items: [
                const DropdownMenuItem(value: 'left', child: Text('Left')),
                if (node.target?.mode != UITargetMode.browserDom) ...const [
                  DropdownMenuItem(value: 'middle', child: Text('Middle')),
                  DropdownMenuItem(value: 'right', child: Text('Right')),
                ],
              ],
              onChanged: (value) {
                if (value == null) return;
                node.clickButton = value;
                provider.updateNode(node);
              },
            ),
          );
        }
        widgets.add(_buildTargetSection(provider, node));
        break;

      case DesktopFlowNodeType.typeText:
        widgets.add(_buildTypeTextSection(provider, node));
        break;

      case DesktopFlowNodeType.keyboard:
      case DesktopFlowNodeType.hotkey:
        widgets.add(_buildKeyboardSection(provider, node));
        break;

      case DesktopFlowNodeType.launchApp:
        widgets.add(_buildLaunchAppSection(provider, node));
        break;

      case DesktopFlowNodeType.delay:
        widgets.add(
          _configField(
            'Delay (milliseconds)',
            (node.delayMs ?? 1000).toString(),
            (val) {
              node.delayMs = int.tryParse(val.trim()) ?? -1;
              provider.updateNode(node);
            },
            isNumber: true,
          ),
        );
        break;

      case DesktopFlowNodeType.scroll:
        widgets.add(_buildScrollSection(provider, node));
        break;

      case DesktopFlowNodeType.swipe:
        widgets.add(_buildSwipeSection(provider, node));
        break;

      case DesktopFlowNodeType.repeat:
        widgets.add(
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text(
              'Repeat until stopped',
              style: TextStyle(color: AppColors.textPrimary, fontSize: 13),
            ),
            subtitle: Text(
              node.repeatUntilStopped
                  ? 'Body keeps running until you press Stop. Stop ends the flow without running Done. Failure handles errors.'
                  : 'Body runs the selected number of times. Done runs once afterwards. Failure handles errors.',
              style: const TextStyle(
                color: AppColors.textSecondary,
                fontSize: 12,
              ),
            ),
            value: node.repeatUntilStopped,
            onChanged: (value) {
              node.repeatUntilStopped = value;
              provider.updateNode(node);
            },
          ),
        );
        if (!node.repeatUntilStopped) {
          widgets.add(
            _configField('Repeat count', (node.repeatCount ?? 1).toString(), (
              val,
            ) {
              node.repeatCount = int.tryParse(val) ?? 0;
              provider.updateNode(node);
            }, isNumber: true),
          );
        }
        break;

      case DesktopFlowNodeType.conditional:
        widgets.add(_buildConditionalSection(provider, node));
        break;

      case DesktopFlowNodeType.visualTrigger:
        widgets.add(_buildVisualTriggerSection(provider, node));
        break;

      case DesktopFlowNodeType.uiDetect:
        widgets.add(_buildUIDetectSection(provider, node));
        break;

      case DesktopFlowNodeType.unlock:
        widgets.add(_buildUnlockSection(provider, node));
        break;

      case DesktopFlowNodeType.dataIterator:
        widgets.add(_buildDataIteratorSection(provider, node));
        break;

      default:
        break;
    }

    return widgets;
  }

  Widget _buildTypeTextSection(
    FlowBuilderProvider provider,
    DesktopFlowNode node,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (node.target?.mode != UITargetMode.browserDom)
          SwitchListTile(
            value: node.autoDetectInput,
            contentPadding: EdgeInsets.zero,
            activeThumbColor: AppColors.primary,
            title: const Text(
              'Auto detect input field',
              style: TextStyle(color: AppColors.textPrimary, fontSize: 13),
            ),
            onChanged: (value) {
              node.autoDetectInput = value;
              provider.updateNode(node);
            },
          ),
        _buildTargetSection(
          provider,
          node,
          title: node.autoDetectInput ? 'LIMIT TO FIELD OR AREA' : 'TARGET',
        ),
        const SizedBox(height: 12),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text(
            'Replace existing text',
            style: TextStyle(color: AppColors.textPrimary, fontSize: 13),
          ),
          subtitle: Text(
            node.replaceText
                ? 'Select all before typing'
                : node.target?.mode == UITargetMode.browserDom
                ? 'Append to the field'
                : 'Insert at the cursor',
            style: const TextStyle(
              color: AppColors.textSecondary,
              fontSize: 12,
            ),
          ),
          value: node.replaceText,
          onChanged: (value) {
            node.replaceText = value;
            provider.updateNode(node);
          },
        ),
        _configField('Text to type', node.text ?? '', (val) {
          node.text = val;
          provider.updateNode(node);
        }, maxLines: 3),
        const SizedBox(height: 4),
        if (node.target?.mode != UITargetMode.browserDom)
          _buildDropdown<String>(
            label: 'Post action',
            value: node.effectivePostAction,
            items: [
              for (final option in DesktopFlowNode.postActionOptions.entries)
                DropdownMenuItem(value: option.key, child: Text(option.value)),
            ],
            onChanged: (val) {
              node.postAction = val;
              provider.updateNode(node);
            },
          ),
      ],
    );
  }

  Widget _buildLaunchAppSection(
    FlowBuilderProvider provider,
    DesktopFlowNode node,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: _configField(
                'Application name',
                node.appName ?? '',
                (val) {
                  node.appName = val;
                  node.appPath = null;
                  provider.updateNode(node);
                },
                hintText: 'e.g. notepad, calculator, chrome',
              ),
            ),
            const SizedBox(width: 8),
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: IconButton.filledTonal(
                onPressed: () => _showAppPicker(provider, node),
                icon: const Icon(Icons.apps, size: 18),
                tooltip: 'Select installed app',
              ),
            ),
          ],
        ),
        if ((node.appPath ?? '').isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: Text(
              node.appPath!,
              style: const TextStyle(color: AppColors.textMuted, fontSize: 11),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
    );
  }

  Widget _buildConditionalSection(
    FlowBuilderProvider provider,
    DesktopFlowNode node,
  ) {
    final operator = node.effectiveCondition;
    final needsValue = <String>{
      'name_contains',
      'name_equals',
      'value_contains',
      'value_equals',
      'role_equals',
      'class_contains',
    }.contains(operator);

    // Resolve edge routing
    final flow = provider.currentFlow;
    String? trueTarget;
    String? falseTarget;
    if (flow != null) {
      for (final edge in flow.outgoingEdges(node.id)) {
        final label = edge.label?.toLowerCase();
        final targetNode = flow.findNode(edge.toNodeId);
        final targetName = targetNode?.label ?? 'Unknown';
        if (label == 'true' || label == 'success') {
          trueTarget = targetName;
        } else if (label == 'false' || label == 'failure') {
          falseTarget = targetName;
        }
      }
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildDropdown<String>(
          label: 'Condition',
          value: operator,
          items: [
            for (final option in DesktopFlowNode.conditionOptions.entries)
              DropdownMenuItem(value: option.key, child: Text(option.value)),
          ],
          onChanged: (value) {
            if (value == null) return;
            node.conditionOperator = value;
            node.conditionAttribute = value;
            provider.updateNode(node);
          },
        ),
        if (needsValue)
          _configField('Compare value', node.conditionValue ?? '', (val) {
            node.conditionValue = val;
            provider.updateNode(node);
          }),
        _buildTargetSection(provider, node),

        // Edge routing summary
        const SizedBox(height: 16),
        const Divider(color: AppColors.divider),
        const SizedBox(height: 8),
        const Text(
          'EDGE ROUTING',
          style: TextStyle(
            color: AppColors.textMuted,
            fontSize: 11,
            fontWeight: FontWeight.w600,
            letterSpacing: 1.2,
          ),
        ),
        const SizedBox(height: 8),
        _buildEdgeRoutingRow(
          icon: Icons.check_circle_outline,
          label: 'True',
          target: trueTarget,
          color: AppColors.success,
        ),
        const SizedBox(height: 4),
        _buildEdgeRoutingRow(
          icon: Icons.cancel_outlined,
          label: 'False',
          target: falseTarget,
          color: AppColors.error,
        ),
        const SizedBox(height: 4),
        Text(
          'Connect edges from the True/False output ports below the node.',
          style: TextStyle(
            color: AppColors.textMuted.withValues(alpha: 0.7),
            fontSize: 10,
            fontStyle: FontStyle.italic,
          ),
        ),
      ],
    );
  }

  Widget _buildEdgeRoutingRow({
    required IconData icon,
    required String label,
    required String? target,
    required Color color,
  }) {
    return Row(
      children: [
        Icon(icon, size: 14, color: color),
        const SizedBox(width: 6),
        Text(
          '$label → ',
          style: TextStyle(
            color: color,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
        Expanded(
          child: Text(
            target ?? '(not connected)',
            style: TextStyle(
              color: target != null
                  ? AppColors.textPrimary
                  : AppColors.textMuted,
              fontSize: 12,
              fontStyle: target == null ? FontStyle.italic : FontStyle.normal,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }

  // ═══════════════════════════════════════════════════════
  //  VISUAL TRIGGER CONFIG
  // ═══════════════════════════════════════════════════════

  Widget _buildVisualTriggerSection(
    FlowBuilderProvider provider,
    DesktopFlowNode node,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Capture template button
        SizedBox(
          width: double.infinity,
          child: OutlinedButton.icon(
            onPressed: () => _captureTemplateRegion(provider, node),
            icon: const Icon(Icons.crop, size: 16),
            label: const Text('Capture Template Region'),
          ),
        ),
        const SizedBox(height: 8),

        // Template preview
        if (node.templateImagePath != null &&
            node.templateImagePath!.isNotEmpty)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: AppColors.background,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: AppColors.border),
            ),
            child: Column(
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: SizedBox(
                    height: 88,
                    width: double.infinity,
                    child: Image.file(
                      File(node.templateImagePath!),
                      fit: BoxFit.contain,
                      errorBuilder: (context, error, stackTrace) => const Icon(
                        Icons.broken_image_outlined,
                        size: 32,
                        color: AppColors.textMuted,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                Text(
                  node.templateImagePath!.split('/').last.split('\\').last,
                  style: const TextStyle(
                    color: AppColors.textMuted,
                    fontSize: 10,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          )
        else
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: AppColors.background,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: AppColors.border,
                style: BorderStyle.solid,
              ),
            ),
            child: const Text(
              'No template captured yet.\nClick "Capture Template Region" to take a screenshot and select a region.',
              style: TextStyle(
                color: AppColors.textMuted,
                fontSize: 11,
                fontStyle: FontStyle.italic,
              ),
              textAlign: TextAlign.center,
            ),
          ),

        const SizedBox(height: 12),

        // Threshold slider
        const Text(
          'Match Threshold',
          style: TextStyle(
            color: AppColors.textMuted,
            fontSize: 11,
            fontWeight: FontWeight.w600,
          ),
        ),
        Row(
          children: [
            Expanded(
              child: Slider(
                value: (node.matchThreshold ?? 0.8).clamp(0.5, 1.0).toDouble(),
                min: 0.5,
                max: 1.0,
                divisions: 10,
                activeColor: AppColors.primary,
                onChanged: (val) {
                  node.matchThreshold = val;
                  provider.updateNode(node);
                },
              ),
            ),
            Text(
              '${((node.matchThreshold ?? 0.8).clamp(0.5, 1.0) * 100).toInt()}%',
              style: const TextStyle(
                color: AppColors.textPrimary,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),

        const SizedBox(height: 8),

        // Action on match
        _buildDropdown<String>(
          label: 'On Match',
          value: node.visualAction ?? 'click',
          items: const [
            DropdownMenuItem(value: 'click', child: Text('Click at match')),
            DropdownMenuItem(
              value: 'double_click',
              child: Text('Double-click at match'),
            ),
            DropdownMenuItem(
              value: 'right_click',
              child: Text('Right-click at match'),
            ),
            DropdownMenuItem(value: 'wait', child: Text('Wait for match')),
            DropdownMenuItem(
              value: 'assert_exists',
              child: Text('Assert exists'),
            ),
          ],
          onChanged: (value) {
            if (value == null) return;
            node.visualAction = value;
            provider.updateNode(node);
          },
        ),
      ],
    );
  }

  Future<void> _captureTemplateRegion(
    FlowBuilderProvider provider,
    DesktopFlowNode node,
  ) async {
    try {
      final selection = await _selectScreenRegionOverlay(
        provider,
        requireArea: true,
      );
      if (selection == null || !mounted) return;
      if (!selection.target.hasArea) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Draw a region for the visual template'),
          ),
        );
        return;
      }

      final templateBytes = await _cropTemplatePng(
        selection.capture.imageBytes,
        selection.target,
      );
      final templatePath = await provider.saveVisualTemplate(
        node.id,
        templateBytes,
      );

      node.templateImagePath = templatePath;
      node.matchThreshold ??= 0.8;
      node.visualAction ??= 'click';
      node.searchRegionX = null;
      node.searchRegionY = null;
      node.searchRegionWidth = null;
      node.searchRegionHeight = null;
      provider.updateNode(node);

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Visual trigger template captured')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Template capture failed: $e')));
    }
  }

  Future<_OverlayRegionSelection?> _selectScreenRegionOverlay(
    FlowBuilderProvider provider, {
    required bool requireArea,
  }) async {
    try {
      await windowManager.hide();
    } catch (_) {}

    try {
      final result = await provider.selectScreenRegion(
        requireArea: requireArea,
      );
      if (result == null) return null;

      final encoded = result['screenshotBase64'] as String?;
      if (encoded == null || encoded.isEmpty) {
        throw StateError('Screenshot unavailable');
      }

      final capture = _ScreenCapture(
        imageBytes: base64Decode(encoded),
        imageWidth:
            _asInt(result['imageWidthFull']) ??
            _asInt(result['screenWidth']) ??
            0,
        imageHeight:
            _asInt(result['imageHeightFull']) ??
            _asInt(result['screenHeight']) ??
            0,
        screenLeft: _asInt(result['screenLeft']) ?? 0,
        screenTop: _asInt(result['screenTop']) ?? 0,
        screenWidth: _asInt(result['screenWidth']) ?? 0,
        screenHeight: _asInt(result['screenHeight']) ?? 0,
      );
      final target = _ScreenTargetSelection(
        x: _asDouble(result['x']) ?? 0,
        y: _asDouble(result['y']) ?? 0,
        width: _asDouble(result['width']) ?? 0,
        height: _asDouble(result['height']) ?? 0,
        imageX: _asDouble(result['imageX']) ?? 0,
        imageY: _asDouble(result['imageY']) ?? 0,
        imageWidth: _asDouble(result['imageWidth']) ?? 0,
        imageHeight: _asDouble(result['imageHeight']) ?? 0,
      );
      return _OverlayRegionSelection(capture: capture, target: target);
    } finally {
      try {
        await windowManager.show();
        await windowManager.focus();
      } catch (_) {}
    }
  }

  int? _asInt(dynamic value) {
    if (value is int) return value;
    if (value is num) return value.round();
    return int.tryParse(value?.toString() ?? '');
  }

  double? _asDouble(dynamic value) {
    if (value is num) return value.toDouble();
    return double.tryParse(value?.toString() ?? '');
  }

  Future<Uint8List> _cropTemplatePng(
    Uint8List imageBytes,
    _ScreenTargetSelection selection,
  ) async {
    final codec = await ui.instantiateImageCodec(imageBytes);
    final frame = await codec.getNextFrame();
    final image = frame.image;

    final left = selection.imageX.floor().clamp(0, image.width - 1).toInt();
    final top = selection.imageY.floor().clamp(0, image.height - 1).toInt();
    final right = (selection.imageX + selection.imageWidth)
        .ceil()
        .clamp(left + 1, image.width)
        .toInt();
    final bottom = (selection.imageY + selection.imageHeight)
        .ceil()
        .clamp(top + 1, image.height)
        .toInt();
    final width = math.max(1, right - left);
    final height = math.max(1, bottom - top);

    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final src = Rect.fromLTWH(
      left.toDouble(),
      top.toDouble(),
      width.toDouble(),
      height.toDouble(),
    );
    final dst = Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble());
    canvas.drawImageRect(image, src, dst, Paint());

    final picture = recorder.endRecording();
    final cropped = await picture.toImage(width, height);
    final bytes = await cropped.toByteData(format: ui.ImageByteFormat.png);
    if (bytes == null) {
      throw StateError('Failed to encode template image');
    }
    return bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes);
  }

  // ═══════════════════════════════════════════════════════
  //  UI ATTRIBUTE CONFIG
  // ═══════════════════════════════════════════════════════

  Widget _buildUIDetectSection(
    FlowBuilderProvider provider,
    DesktopFlowNode node,
  ) {
    final target = node.target;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // ── Pick Element button ─────────────────────────
        const SizedBox(height: 4),
        SizedBox(
          width: double.infinity,
          child: ElevatedButton.icon(
            onPressed: () => _selectUIElement(provider, node),
            icon: const Icon(Icons.ads_click, size: 18),
            label: const Text('Pick Element from Screen'),
            style: ElevatedButton.styleFrom(
              backgroundColor: AppColors.accent,
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(vertical: 12),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
          ),
        ),

        const SizedBox(height: 10),

        // ── Selected element summary card ───────────────
        if (target != null &&
            target.mode == UITargetMode.uiaAttribute &&
            ((target.name ?? '').isNotEmpty ||
                (target.role ?? '').isNotEmpty ||
                (target.automationId ?? '').isNotEmpty))
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: AppColors.background,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: AppColors.accent.withValues(alpha: 0.4),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.check_circle,
                      size: 14,
                      color: AppColors.success,
                    ),
                    const SizedBox(width: 6),
                    const Text(
                      'SELECTED ELEMENT',
                      style: TextStyle(
                        color: AppColors.textMuted,
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 1.2,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                if ((target.name ?? '').isNotEmpty)
                  _attributeRow('Name', target.name!),
                if ((target.role ?? '').isNotEmpty)
                  _attributeRow('Role', target.role!),
                if ((target.automationId ?? '').isNotEmpty)
                  _attributeRow('AutomationId', target.automationId!),
                if ((target.className ?? '').isNotEmpty)
                  _attributeRow('ClassName', target.className!),
              ],
            ),
          )
        else
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: AppColors.background,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: AppColors.border),
            ),
            child: const Text(
              'No element selected yet.\nClick "Pick Element from Screen" to choose a UI element.',
              style: TextStyle(
                color: AppColors.textMuted,
                fontSize: 11,
                fontStyle: FontStyle.italic,
              ),
              textAlign: TextAlign.center,
            ),
          ),

        const SizedBox(height: 12),

        // ── Manual attribute editing ────────────────────
        const Text(
          'ATTRIBUTES (EDITABLE)',
          style: TextStyle(
            color: AppColors.textMuted,
            fontSize: 11,
            fontWeight: FontWeight.w600,
            letterSpacing: 1.2,
          ),
        ),
        const SizedBox(height: 8),

        _configField('Name (contains)', target?.name ?? '', (val) {
          node.target = UITargetSelector.fromAttributes(
            name: val.isNotEmpty ? val : null,
            role: target?.role,
            automationId: target?.automationId,
            className: target?.className,
            controlType: target?.controlType,
            hintX: target?.hintX,
            hintY: target?.hintY,
            hintWidth: target?.hintWidth,
            hintHeight: target?.hintHeight,
            hintValue: target?.hintValue,
          );
          provider.updateNode(node);
        }, hintText: 'e.g. Save, OK, File'),

        _configField('Role', target?.role ?? '', (val) {
          node.target = UITargetSelector.fromAttributes(
            name: target?.name,
            role: val.isNotEmpty ? val : null,
            automationId: target?.automationId,
            className: target?.className,
            controlType: target?.controlType,
            hintX: target?.hintX,
            hintY: target?.hintY,
            hintWidth: target?.hintWidth,
            hintHeight: target?.hintHeight,
            hintValue: target?.hintValue,
          );
          provider.updateNode(node);
        }, hintText: 'e.g. Button, TextBox, MenuItem'),

        _configField('Automation ID', target?.automationId ?? '', (val) {
          node.target = UITargetSelector.fromAttributes(
            name: target?.name,
            role: target?.role,
            automationId: val.isNotEmpty ? val : null,
            className: target?.className,
            controlType: target?.controlType,
            hintX: target?.hintX,
            hintY: target?.hintY,
            hintWidth: target?.hintWidth,
            hintHeight: target?.hintHeight,
            hintValue: target?.hintValue,
          );
          provider.updateNode(node);
        }),

        _configField('Class Name', target?.className ?? '', (val) {
          node.target = UITargetSelector.fromAttributes(
            name: target?.name,
            role: target?.role,
            automationId: target?.automationId,
            className: val.isNotEmpty ? val : null,
            controlType: target?.controlType,
            hintX: target?.hintX,
            hintY: target?.hintY,
            hintWidth: target?.hintWidth,
            hintHeight: target?.hintHeight,
            hintValue: target?.hintValue,
          );
          provider.updateNode(node);
        }),

        const SizedBox(height: 12),

        // ── Action dropdown ─────────────────────────────
        _buildDropdown<String>(
          label: 'Action',
          value: node.detectAction ?? 'click_first',
          items: [
            for (final option in DesktopFlowNode.detectOptions.entries)
              DropdownMenuItem(value: option.key, child: Text(option.value)),
          ],
          onChanged: (value) {
            if (value == null) return;
            node.detectAction = value;
            provider.updateNode(node);
          },
        ),

        const SizedBox(height: 8),

        // ── Output key ──────────────────────────────────
        _configField(
          'Output context key',
          node.detectOutputKey ?? 'detected_element',
          (val) {
            node.detectOutputKey = val;
            provider.updateNode(node);
          },
        ),
      ],
    );
  }

  /// Helper to display a label/value row in the selected element summary.
  Widget _attributeRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 90,
            child: Text(
              label,
              style: const TextStyle(
                color: AppColors.textMuted,
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(
                color: AppColors.textPrimary,
                fontSize: 11,
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  // ═══════════════════════════════════════════════════════
  //  UNLOCK NODE CONFIG
  // ═══════════════════════════════════════════════════════

  Widget _buildUnlockSection(
    FlowBuilderProvider provider,
    DesktopFlowNode node,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 4),

        // Security indicator
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: node.hasUnlockPassword
                ? const Color(0xFF8b5cf6).withValues(alpha: 0.08)
                : AppColors.warning.withValues(alpha: 0.08),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: node.hasUnlockPassword
                  ? const Color(0xFF8b5cf6).withValues(alpha: 0.4)
                  : AppColors.warning.withValues(alpha: 0.4),
            ),
          ),
          child: Row(
            children: [
              Icon(
                node.hasUnlockPassword ? Icons.lock : Icons.warning_amber,
                size: 16,
                color: node.hasUnlockPassword
                    ? const Color(0xFF8b5cf6)
                    : AppColors.warning,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  provider.hasPendingPassword(node.id)
                      ? 'Password change pending. Save flow to apply.'
                      : node.hasUnlockPassword
                      ? 'Password saved securely (DPAPI)'
                      : 'No password saved yet',
                  style: TextStyle(
                    color: node.hasUnlockPassword
                        ? const Color(0xFF8b5cf6)
                        : AppColors.warning,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),

        const SizedBox(height: 12),

        // Password input
        _UnlockPasswordField(
          key: ValueKey(node.id),
          hasPassword: node.hasUnlockPassword,
          onSave: (password) => provider.saveUnlockPassword(node.id, password),
          onClear: () async {
            await provider.deleteUnlockPassword(node.id);
          },
        ),

        const SizedBox(height: 10),

        // Security note
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: AppColors.surfaceVariant,
            borderRadius: BorderRadius.circular(6),
          ),
          child: const Text(
            '\u{1f512} Your password is stored using Windows DPAPI '
            'encryption and never saved in the flow file.',
            style: TextStyle(
              color: AppColors.textMuted,
              fontSize: 10,
              fontStyle: FontStyle.italic,
            ),
          ),
        ),
      ],
    );
  }

  // ═══════════════════════════════════════════════════════
  //  NODE CREATION & UNLOCK ADMIN SETUP
  // ═══════════════════════════════════════════════════════

  void _addNodeToCanvas(
    FlowBuilderProvider provider,
    DesktopFlowNodeType type,
  ) {
    final sceneCenter = _transformCtrl.toScene(const Offset(520, 280));
    final r = math.Random();
    provider.addNode(
      type,
      sceneCenter.dx + r.nextDouble() * 80,
      sceneCenter.dy + r.nextDouble() * 80,
    );
  }

  /// Handles adding an Unlock node. Checks if the one-time administrator
  /// setup is complete. If not, prompts the user to restart as Administrator.
  Future<void> _handleUnlockNodeAdd(FlowBuilderProvider provider) async {
    final isConfigured = await provider.isUnlockServiceReady();
    if (isConfigured) {
      // Service is already set up and running, proceed immediately
      _addNodeToCanvas(provider, DesktopFlowNodeType.unlock);
      return;
    }

    if (!mounted) return;

    if (provider.isRunningAsAdmin()) {
      // Running elevated: auto-configure the unlock service directly
      _showAdminServiceProgressDialog();
      final success = await provider.setupUnlockService();
      if (mounted) {
        Navigator.of(
          context,
          rootNavigator: true,
        ).pop(); // dismiss loading dialog
      }
      if (success) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text(
                'Autonion Unlock Helper service configured successfully.',
              ),
              backgroundColor: AppColors.success,
            ),
          );
          _addNodeToCanvas(provider, DesktopFlowNodeType.unlock);
        }
      } else {
        if (mounted) {
          _showUnlockSetupFailedDialog();
        }
      }
      return;
    }

    // Not running as admin and not configured yet: prompt the user to restart as Administrator
    _showUnlockAdminRequiredDialog(provider);
  }

  /// Dialog explaining that Administrator privileges are needed once for Unlock setup.
  void _showUnlockAdminRequiredDialog(FlowBuilderProvider provider) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(
            color: const Color(0xFF8b5cf6).withValues(alpha: 0.3),
          ),
        ),
        contentPadding: const EdgeInsets.fromLTRB(24, 20, 24, 16),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: const Color(0xFF8b5cf6).withValues(alpha: 0.12),
              ),
              child: const Icon(
                Icons.admin_panel_settings_rounded,
                color: Color(0xFF8b5cf6),
                size: 40,
              ),
            ),
            const SizedBox(height: 16),
            const Text(
              'Administrator Setup Required',
              style: TextStyle(
                color: AppColors.textPrimary,
                fontSize: 18,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 10),
            const Text(
              'The Unlock node requires a one-time Administrator setup to install the background unlock helper service and configure Windows Firewall rules.',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: AppColors.textSecondary,
                fontSize: 13,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 14),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFF8b5cf6).withValues(alpha: 0.08),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: const Color(0xFF8b5cf6).withValues(alpha: 0.25),
                ),
              ),
              child: Row(
                children: const [
                  Icon(
                    Icons.check_circle_outline,
                    color: Color(0xFF8b5cf6),
                    size: 18,
                  ),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Once configured, you will not need Administrator mode again.',
                      style: TextStyle(
                        color: Color(0xFFc4b5fd),
                        fontSize: 11.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 20),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    onPressed: () => Navigator.of(ctx).pop(),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: AppColors.textSecondary,
                      side: const BorderSide(color: AppColors.border),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                    child: const Text('Cancel'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: ElevatedButton.icon(
                    onPressed: () async {
                      final messenger = ScaffoldMessenger.of(context);
                      Navigator.of(ctx).pop();
                      if (provider.isDirty) {
                        await provider.saveFlow();
                      }
                      final elevated = await provider.restartAsAdmin();
                      if (!elevated && mounted) {
                        messenger.showSnackBar(
                          const SnackBar(
                            content: Text(
                              'Administrator elevation was cancelled or declined.',
                            ),
                            backgroundColor: AppColors.warning,
                          ),
                        );
                      }
                    },
                    icon: const Icon(Icons.restart_alt, size: 18),
                    label: const Text('Restart as Admin'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF8b5cf6),
                      foregroundColor: Colors.white,
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(8),
                      ),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  void _showAdminServiceProgressDialog() {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        backgroundColor: AppColors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(
            color: const Color(0xFF8b5cf6).withValues(alpha: 0.3),
          ),
        ),
        content: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(
            children: const [
              SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(
                  strokeWidth: 2.5,
                  valueColor: AlwaysStoppedAnimation<Color>(Color(0xFF8b5cf6)),
                ),
              ),
              SizedBox(width: 16),
              Expanded(
                child: Text(
                  'Configuring Autonion Unlock service...',
                  style: TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showUnlockSetupFailedDialog() {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: const BorderSide(color: AppColors.error),
        ),
        title: const Row(
          children: [
            Icon(Icons.error_outline, color: AppColors.error, size: 22),
            SizedBox(width: 8),
            Text(
              'Unlock Setup Failed',
              style: TextStyle(color: AppColors.textPrimary, fontSize: 16),
            ),
          ],
        ),
        content: const Text(
          'Failed to install or start the Autonion Unlock Helper service. Please check application logs or ensure autonion_unlock_helper.exe is available.',
          style: TextStyle(color: AppColors.textSecondary, fontSize: 13),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  // ═══════════════════════════════════════════════════════
  //  DATA ITERATOR
  // ═══════════════════════════════════════════════════════

  /// Configure the source, preview records, and map fields into body nodes.
  Widget _buildDataIteratorSection(
    FlowBuilderProvider provider,
    DesktopFlowNode node,
  ) {
    final config = node.dataIteratorConfig ?? const DataIteratorConfig();
    final dom = node.containerTarget?.mode == UITargetMode.browserDom;
    void update(Map<String, dynamic> values) {
      node.dataIteratorConfig = config.copyWith(values);
      provider.updateNode(node);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 8),
        _buildDropdown<String>(
          label: 'Data source',
          value: dom ? 'dom' : 'desktop',
          items: const [
            DropdownMenuItem(value: 'dom', child: Text('Browser DOM')),
            DropdownMenuItem(
              value: 'desktop',
              child: Text('Desktop accessibility'),
            ),
          ],
          onChanged: (value) {
            node.containerTarget = value == 'dom'
                ? const UITargetSelector(mode: UITargetMode.browserDom)
                : null;
            node.dataIteratorConfig = config.copyWith({
              'clickEachItem': false,
              'continueOnError': false,
            });
            provider.updateNode(node);
          },
        ),
        if (dom)
          BrowserTargetEditor(
            key: ValueKey('container-${node.id}'),
            target: node.containerTarget,
            onChanged: (target) {
              node.containerTarget = target;
              provider.updateNode(node);
            },
          )
        else ...[
          OutlinedButton.icon(
            onPressed: () => _selectContainerElement(provider, node),
            icon: const Icon(Icons.ads_click),
            label: const Text('Pick desktop container'),
          ),
          Text(
            node.containerTarget?.summary ?? 'Select a list, grid, or table.',
          ),
        ],
        if (dom) ...[
          _configField(
            'Row selector (optional)',
            config.rowSelector,
            (v) => update({'rowSelector': v}),
            hintText: 'Auto-detect, or e.g. .record',
          ),
          _configField(
            'Column selector (optional)',
            config.columnSelector,
            (v) => update({'columnSelector': v}),
            hintText: 'Relative to each row, e.g. .value',
          ),
          _configField(
            'Field names (comma separated)',
            config.fieldNames,
            (v) => update({'fieldNames': v}),
            hintText: 'first_name, last_name, email',
          ),
          _configField(
            'Items per record',
            '${config.groupSize}',
            (v) => update({'groupSize': int.tryParse(v) ?? 1}),
            isNumber: true,
          ),
          const Text(
            'Use 1 for a table row or card. Use 3 if first name, last name and email are three consecutive flat items. Preview to check the mapping.',
            style: TextStyle(fontSize: 11),
          ),
        ] else
          _buildDropdown<String>(
            label: 'Item detection',
            value: config.itemMode.name,
            items: DataIteratorItemMode.values
                .map(
                  (mode) => DropdownMenuItem(
                    value: mode.name,
                    child: Text(mode.displayName),
                  ),
                )
                .toList(),
            onChanged: (v) => update({'itemMode': v}),
          ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: node.containerTarget == null
              ? null
              : () => _previewIteratorRecords(node),
          icon: const Icon(Icons.table_chart_outlined),
          label: const Text('Preview rows and variables'),
        ),
        _buildDropdown<String>(
          label: 'Iteration direction',
          value: config.direction.name,
          items: IterationDirection.values
              .map(
                (d) =>
                    DropdownMenuItem(value: d.name, child: Text(d.displayName)),
              )
              .toList(),
          onChanged: (v) => update({'direction': v}),
        ),
        _configField(
          'Delay between records (ms)',
          '${config.delayBetweenMs}',
          (v) => update({'delayBetweenMs': int.tryParse(v) ?? 500}),
          isNumber: true,
        ),
        _configField(
          'Variable name',
          config.contextVariableName,
          (v) => update({'contextVariableName': v}),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          value: config.clickEachItem,
          title: const Text(
            'Click each record before body',
            style: TextStyle(fontSize: 13),
          ),
          onChanged: (v) => update({'clickEachItem': v}),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          value: config.continueOnError,
          title: const Text(
            'Continue through failed records',
            style: TextStyle(fontSize: 13),
          ),
          subtitle: const Text(
            'Failures remain visible in the final result.',
            style: TextStyle(fontSize: 11),
          ),
          onChanged: (v) => update({'continueOnError': v}),
        ),
        const SizedBox(height: 8),
        _variableRow('{{${config.contextVariableName}}}', 'Whole record'),
        _variableRow(
          '{{${config.contextVariableName}.column_1}}',
          'First DOM column',
        ),
        _variableRow('{{current_index}}', 'Record index (0-based)'),
        _variableRow('{{total_items}}', 'Record count'),
        const SizedBox(height: 8),
        const Text(
          'Connect Body → Type Text nodes → back to this iterator. Connect Done → the next step. Each Type Text node can target a different browser and use a named field, e.g. {{current_item.first_name}}.\n\nDOM extraction snapshots loaded records. Load further pages or virtualized rows before extracting.',
          style: TextStyle(fontSize: 11),
        ),
      ],
    );
  }

  Future<void> _previewIteratorRecords(DesktopFlowNode node) async {
    try {
      final result = await getIt<FlowExecutionService>().previewIterator(node);
      if (!mounted) return;
      final rows = (result['children'] as List?) ?? [];
      final variable =
          node.dataIteratorConfig?.contextVariableName ?? 'current_item';
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(
            '${rows.length} records · ${result['mode'] ?? 'Desktop'}',
          ),
          content: SizedBox(
            width: 680,
            height: 420,
            child: ListView(
              children: [
                if (result['note'] != null) Text(result['note'].toString()),
                for (var i = 0; i < rows.length; i++)
                  ListTile(
                    title: Text(
                      'Record ${i + 1}: ${rows[i]['name'] ?? rows[i]['value'] ?? ''}',
                    ),
                    subtitle: SelectableText(
                      (rows[i]['fields'] as Map? ?? {}).entries
                          .map((e) => '{{$variable.${e.key}}} = ${e.value}')
                          .join('\n'),
                    ),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Close'),
            ),
          ],
        ),
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Preview failed: $error')));
      }
    }
  }

  Widget _variableRow(String variable, String description) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
            decoration: BoxDecoration(
              color: const Color(0xFF06b6d4).withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(3),
            ),
            child: Text(
              variable,
              style: const TextStyle(
                color: Color(0xFF06b6d4),
                fontSize: 10,
                fontFamily: 'monospace',
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              description,
              style: const TextStyle(color: AppColors.textMuted, fontSize: 10),
            ),
          ),
        ],
      ),
    );
  }

  /// Pick a container element for the Data Iterator node.
  /// Reuses the existing UI element picker mechanism.
  Future<void> _selectContainerElement(
    FlowBuilderProvider provider,
    DesktopFlowNode node,
  ) async {
    try {
      await windowManager.hide();
    } catch (_) {}

    try {
      final result = await provider.selectUIElement();
      if (result == null || !mounted) return;

      final element = result['element'];
      if (element is! Map) return;

      final el = element.map((k, v) => MapEntry(k.toString(), v));

      node.containerTarget = UITargetSelector(
        mode: UITargetMode.uiaAttribute,
        name: el['name'] as String?,
        role: el['role'] as String?,
        automationId: el['automationId'] as String?,
        className: el['className'] as String?,
        stableId: el['stableId'] as String?,
      );
      provider.updateNode(node);

      if (!mounted) return;
      final elName =
          el['name'] as String? ?? el['role'] as String? ?? 'container';
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Container selected: $elName')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Container selection failed: $e')));
    } finally {
      try {
        await windowManager.show();
      } catch (_) {}
    }
  }

  Widget _buildTargetSection(
    FlowBuilderProvider provider,
    DesktopFlowNode node, {
    String title = 'TARGET',
  }) {
    final target = node.target;
    final mode = target?.mode ?? UITargetMode.coordinate;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 8),
        Text(
          title,
          style: const TextStyle(
            color: AppColors.textMuted,
            fontSize: 11,
            fontWeight: FontWeight.w600,
            letterSpacing: 1.2,
          ),
        ),
        const SizedBox(height: 8),
        SizedBox(
          width: double.infinity,
          child: OutlinedButton.icon(
            onPressed: () => _selectTargetOnScreen(provider, node),
            icon: const Icon(Icons.control_camera, size: 16),
            label: const Text('Select on screen'),
          ),
        ),
        const SizedBox(height: 10),

        // Target mode selector
        _buildDropdown<UITargetMode>(
          label: 'Target method',
          value: mode,
          items: UITargetMode.values
              .where(
                (m) =>
                    m != UITargetMode.browserDom ||
                    {
                      DesktopFlowNodeType.click,
                      DesktopFlowNodeType.doubleClick,
                      DesktopFlowNodeType.rightClick,
                      DesktopFlowNodeType.typeText,
                      DesktopFlowNodeType.scroll,
                    }.contains(node.nodeType),
              )
              .map(
                (m) => DropdownMenuItem(value: m, child: Text(m.displayName)),
              )
              .toList(),
          onChanged: (value) {
            if (value == null) return;
            node.target = UITargetSelector(mode: value);
            provider.updateNode(node);
          },
        ),
        if (mode == UITargetMode.browserDom)
          BrowserTargetEditor(
            key: ValueKey('target-${node.id}'),
            target: target,
            onChanged: (target) {
              node.target = target;
              node.autoDetectInput = false;
              node.postAction = 'none';
              provider.updateNode(node);
            },
          ),
        const SizedBox(height: 12),

        // Mode-specific fields
        if (mode == UITargetMode.coordinate) ...[
          Row(
            children: [
              Expanded(
                child: _configField('X', (target?.x ?? 0).toInt().toString(), (
                  val,
                ) {
                  node.target = UITargetSelector.region(
                    double.tryParse(val) ?? 0,
                    target?.y ?? 0,
                    target?.width ?? 0,
                    target?.height ?? 0,
                  );
                  provider.updateNode(node);
                }, isNumber: true),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _configField('Y', (target?.y ?? 0).toInt().toString(), (
                  val,
                ) {
                  node.target = UITargetSelector.region(
                    target?.x ?? 0,
                    double.tryParse(val) ?? 0,
                    target?.width ?? 0,
                    target?.height ?? 0,
                  );
                  provider.updateNode(node);
                }, isNumber: true),
              ),
            ],
          ),
          Row(
            children: [
              Expanded(
                child: _configField(
                  'W',
                  (target?.width ?? 0).toInt().toString(),
                  (val) {
                    node.target = UITargetSelector.region(
                      target?.x ?? 0,
                      target?.y ?? 0,
                      double.tryParse(val) ?? 0,
                      target?.height ?? 0,
                    );
                    provider.updateNode(node);
                  },
                  isNumber: true,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _configField(
                  'H',
                  (target?.height ?? 0).toInt().toString(),
                  (val) {
                    node.target = UITargetSelector.region(
                      target?.x ?? 0,
                      target?.y ?? 0,
                      target?.width ?? 0,
                      double.tryParse(val) ?? 0,
                    );
                    provider.updateNode(node);
                  },
                  isNumber: true,
                ),
              ),
            ],
          ),
        ] else if (mode == UITargetMode.stableId) ...[
          _configField(
            'Stable Element ID',
            target?.stableId ?? '',
            (val) {
              node.target = UITargetSelector.fromStableId(val);
              provider.updateNode(node);
            },
            hintText: 'e.g. btn_save_document',
          ),
        ] else if (mode == UITargetMode.uiaAttribute) ...[
          if (target?.hasAnyAttribute != true)
            const Text(
              'Pick an element or enter at least one attribute.',
              style: TextStyle(color: AppColors.warning, fontSize: 12),
            ),
          _configField('Name (contains)', target?.name ?? '', (val) {
            node.target = UITargetSelector.fromAttributes(
              name: val.isNotEmpty ? val : null,
              role: target?.role,
              automationId: target?.automationId,
              className: target?.className,
              controlType: target?.controlType,
              hintX: target?.hintX,
              hintY: target?.hintY,
              hintWidth: target?.hintWidth,
              hintHeight: target?.hintHeight,
              hintValue: target?.hintValue,
            );
            provider.updateNode(node);
          }, hintText: 'e.g. Save, OK, File'),
          _configField('Role', target?.role ?? '', (val) {
            node.target = UITargetSelector.fromAttributes(
              name: target?.name,
              role: val.isNotEmpty ? val : null,
              automationId: target?.automationId,
              className: target?.className,
              controlType: target?.controlType,
              hintX: target?.hintX,
              hintY: target?.hintY,
              hintWidth: target?.hintWidth,
              hintHeight: target?.hintHeight,
              hintValue: target?.hintValue,
            );
            provider.updateNode(node);
          }, hintText: 'e.g. Button, TextBox, MenuItem'),
          _configField('Automation ID', target?.automationId ?? '', (val) {
            node.target = UITargetSelector.fromAttributes(
              name: target?.name,
              role: target?.role,
              automationId: val.isNotEmpty ? val : null,
              className: target?.className,
              controlType: target?.controlType,
              hintX: target?.hintX,
              hintY: target?.hintY,
              hintWidth: target?.hintWidth,
              hintHeight: target?.hintHeight,
              hintValue: target?.hintValue,
            );
            provider.updateNode(node);
          }),
          _configField('Class Name', target?.className ?? '', (val) {
            node.target = UITargetSelector.fromAttributes(
              name: target?.name,
              role: target?.role,
              automationId: target?.automationId,
              className: val.isNotEmpty ? val : null,
              controlType: target?.controlType,
              hintX: target?.hintX,
              hintY: target?.hintY,
              hintWidth: target?.hintWidth,
              hintHeight: target?.hintHeight,
              hintValue: target?.hintValue,
            );
            provider.updateNode(node);
          }),
        ],
      ],
    );
  }

  Widget _buildKeyboardSection(
    FlowBuilderProvider provider,
    DesktopFlowNode node,
  ) {
    final config = node.keyboardConfig ?? const KeyboardNodeConfig(keys: []);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 8),
        const Text(
          'KEYBOARD',
          style: TextStyle(
            color: AppColors.textMuted,
            fontSize: 11,
            fontWeight: FontWeight.w600,
            letterSpacing: 1.2,
          ),
        ),
        const SizedBox(height: 8),

        // Key combo input
        _configField(
          'Keys (comma separated)',
          config.keys.join(', '),
          (val) {
            final keys = val
                .split(',')
                .map((k) => k.trim().toLowerCase())
                .where((k) => k.isNotEmpty)
                .toList();
            node.keyboardConfig = KeyboardNodeConfig(
              keys: keys,
              action: config.action,
              holdDurationMs: config.holdDurationMs,
              repeatCount: config.repeatCount,
              delayBetweenMs: config.delayBetweenMs,
            );
            provider.updateNode(node);
          },
          hintText: 'e.g. ctrl, s  or  f5  or  alt, tab',
        ),

        const SizedBox(height: 8),

        // Quick key buttons
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            _quickKeyButton('Ctrl+C', ['ctrl', 'c'], provider, node, config),
            _quickKeyButton('Ctrl+V', ['ctrl', 'v'], provider, node, config),
            _quickKeyButton('Ctrl+S', ['ctrl', 's'], provider, node, config),
            _quickKeyButton('Ctrl+Z', ['ctrl', 'z'], provider, node, config),
            _quickKeyButton('Ctrl+A', ['ctrl', 'a'], provider, node, config),
            _quickKeyButton('Enter', ['enter'], provider, node, config),
            _quickKeyButton('Esc', ['escape'], provider, node, config),
            _quickKeyButton('Tab', ['tab'], provider, node, config),
            _quickKeyButton('F5', ['f5'], provider, node, config),
            _quickKeyButton('Alt+Tab', ['alt', 'tab'], provider, node, config),
            _quickKeyButton('Alt+F4', ['alt', 'f4'], provider, node, config),
            _quickKeyButton('Win+D', ['win', 'd'], provider, node, config),
          ],
        ),

        const SizedBox(height: 12),

        // Action type
        DropdownButtonFormField<KeyboardActionType>(
          initialValue: config.action,
          dropdownColor: AppColors.surfaceElevated,
          style: const TextStyle(color: AppColors.textPrimary, fontSize: 13),
          decoration: InputDecoration(
            labelText: 'Action',
            labelStyle: const TextStyle(color: AppColors.textSecondary),
            filled: true,
            fillColor: AppColors.surfaceVariant,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 10,
            ),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: AppColors.border),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: AppColors.border),
            ),
          ),
          items: KeyboardActionType.values.map((a) {
            return DropdownMenuItem(value: a, child: Text(a.displayName));
          }).toList(),
          onChanged: (val) {
            if (val == null) return;
            node.keyboardConfig = KeyboardNodeConfig(
              keys: config.keys,
              action: val,
              holdDurationMs: config.holdDurationMs,
              repeatCount: config.repeatCount,
              delayBetweenMs: config.delayBetweenMs,
            );
            provider.updateNode(node);
          },
        ),

        const SizedBox(height: 8),

        if (config.action == KeyboardActionType.hold) ...[
          _configField(
            'Hold duration (ms)',
            (config.holdDurationMs ?? 500).toString(),
            (val) {
              node.keyboardConfig = KeyboardNodeConfig(
                keys: config.keys,
                action: config.action,
                holdDurationMs: int.tryParse(val) ?? 0,
                repeatCount: config.repeatCount,
                delayBetweenMs: config.delayBetweenMs,
              );
              provider.updateNode(node);
            },
            isNumber: true,
          ),
          if ((config.holdDurationMs ?? 500) < 1)
            const Text(
              'Duration must be at least 1 ms.',
              style: TextStyle(color: AppColors.error),
            ),
        ],
        if (config.repeatCount < 1)
          const Text(
            'Repeat count must be at least 1.',
            style: TextStyle(color: AppColors.error),
          ),
        _configField('Repeat count', config.repeatCount.toString(), (val) {
          node.keyboardConfig = KeyboardNodeConfig(
            keys: config.keys,
            action: config.action,
            holdDurationMs: config.holdDurationMs,
            repeatCount: int.tryParse(val) ?? 0,
            delayBetweenMs: config.delayBetweenMs,
          );
          provider.updateNode(node);
        }, isNumber: true),
      ],
    );
  }

  Widget _quickKeyButton(
    String label,
    List<String> keys,
    FlowBuilderProvider provider,
    DesktopFlowNode node,
    KeyboardNodeConfig config,
  ) {
    final isActive = _listsEqual(config.keys, keys);
    return InkWell(
      onTap: () {
        node.keyboardConfig = KeyboardNodeConfig(
          keys: keys,
          action: config.action,
          holdDurationMs: config.holdDurationMs,
          repeatCount: config.repeatCount,
          delayBetweenMs: config.delayBetweenMs,
        );
        provider.updateNode(node);
      },
      borderRadius: BorderRadius.circular(6),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: isActive
              ? AppColors.primary.withValues(alpha: 0.2)
              : AppColors.surfaceVariant,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(
            color: isActive ? AppColors.primary : AppColors.border,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: isActive ? AppColors.primary : AppColors.textSecondary,
            fontSize: 11,
            fontWeight: FontWeight.w500,
          ),
        ),
      ),
    );
  }

  bool _listsEqual(List<String> a, List<String> b) {
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  Widget _buildScrollSection(
    FlowBuilderProvider provider,
    DesktopFlowNode node,
  ) {
    final path = node.scrollPath;
    final distanceMode = node.scrollMode == 'distance';
    final boundWindow =
        path?.targetBinding?['processName'] ??
        path?.targetBinding?['windowClass'] ??
        'selected window';
    final mode = node.target?.mode == UITargetMode.browserDom
        ? 'browser'
        : path != null || node.target == null
        ? 'points'
        : 'saved';

    Widget buildTargetScope() => _buildDropdown<String>(
      label: 'Run scroll in',
      value: node.scrollTargetScope,
      items: const [
        DropdownMenuItem(
          value: 'screen',
          child: Text('App under the marked point'),
        ),
        DropdownMenuItem(value: 'recordedApp', child: Text('Recorded window')),
      ],
      onChanged: (value) {
        if (value == null) return;
        node.scrollTargetScope = value;
        provider.updateNode(node);
      },
    );

    Widget buildDistanceSource() => _buildDropdown<String>(
      label: 'Distance source',
      value: node.scrollDistanceSource,
      items: [
        const DropdownMenuItem(
          value: 'custom',
          child: Text('Enter a distance'),
        ),
        if (mode == 'points')
          DropdownMenuItem(
            value: 'arrow',
            child: Text(
              path == null
                  ? 'Use marker length'
                  : 'Use marker length (${path.distance.toStringAsFixed(0)} px)',
            ),
          ),
      ],
      onChanged: (value) {
        if (value == null || value == node.scrollDistanceSource) return;
        if (value == 'custom' && node.scrollDistanceSource != 'custom') {
          node.scrollDistance = node.effectiveScrollDistance;
        }
        node.scrollDistanceSource = value;
        provider.updateNode(node);
      },
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildDropdown<String>(
          label: 'Scroll target',
          value: mode,
          items: [
            const DropdownMenuItem(
              value: 'points',
              child: Text('Start & End on screen'),
            ),
            const DropdownMenuItem(
              value: 'browser',
              child: Text('Browser DOM'),
            ),
            if (mode == 'saved')
              const DropdownMenuItem(
                value: 'saved',
                child: Text('Previously saved target'),
              ),
          ],
          onChanged: (value) {
            if (value == null || value == mode) return;
            node.scrollPath = null;
            node.target = value == 'browser'
                ? UITargetSelector(mode: UITargetMode.browserDom)
                : null;
            provider.updateNode(node);
          },
        ),
        if (mode == 'browser') ...[
          BrowserTargetEditor(
            key: ValueKey('scroll-target-${node.id}'),
            target: node.target,
            onChanged: (target) {
              node.scrollPath = null;
              node.target = target;
              provider.updateNode(node);
            },
          ),
        ] else ...[
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              icon: const Icon(Icons.open_with, size: 16),
              label: Text(
                path == null
                    ? 'Choose scroll point and direction'
                    : 'Adjust scroll point and direction',
              ),
              onPressed: () => _pickScrollOnScreen(provider, node),
            ),
          ),
          if (path != null) ...[
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      path.isValid
                          ? 'Scroll ${path.direction} at the marked point.'
                          : 'Move the markers apart to set direction.',
                      style: const TextStyle(
                        color: AppColors.textSecondary,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Reverse direction',
                    icon: const Icon(Icons.swap_vert, size: 18),
                    onPressed: !path.isValid
                        ? null
                        : () {
                            node.scrollPath = path.reversed;
                            node.scrollDirection = node.scrollPath!.direction;
                            provider.updateNode(node);
                          },
                  ),
                  IconButton(
                    tooltip: 'Clear scroll point',
                    icon: const Icon(Icons.close, size: 18),
                    onPressed: () {
                      node.scrollPath = null;
                      node.target = null;
                      provider.updateNode(node);
                    },
                  ),
                ],
              ),
            ),
          ],
        ],
        const SizedBox(height: 10),
        _buildDropdown<String>(
          label: 'Scroll amount',
          value: node.scrollMode,
          items: [
            DropdownMenuItem(
              value: 'distance',
              child: Text(
                mode == 'browser'
                    ? 'Distance (CSS pixels)'
                    : 'Approximate distance',
              ),
            ),
            DropdownMenuItem(
              value: 'wheel',
              child: Text(
                mode == 'browser' ? 'Steps (120 CSS px)' : 'Wheel notches',
              ),
            ),
          ],
          onChanged: (value) {
            if (value == null) return;
            node.scrollMode = value;
            provider.updateNode(node);
          },
        ),
        if (mode != 'points')
          _buildDropdown<String>(
            label: 'Direction',
            value: node.scrollDirection ?? 'down',
            items: const [
              DropdownMenuItem(value: 'up', child: Text('Up')),
              DropdownMenuItem(value: 'down', child: Text('Down')),
              DropdownMenuItem(value: 'left', child: Text('Left')),
              DropdownMenuItem(value: 'right', child: Text('Right')),
            ],
            onChanged: (value) {
              node.scrollDirection = value ?? 'down';
              provider.updateNode(node);
            },
          ),
        if (!distanceMode) ...[
          _configField(
            mode == 'browser'
                ? 'Amount (1–20 steps)'
                : 'Amount (1–20 wheel notches)',
            (node.scrollAmount ?? 3).toString(),
            (value) {
              node.scrollAmount = int.tryParse(value) ?? 0;
              provider.updateNode(node);
            },
            isNumber: true,
          ),
          if ((node.scrollAmount ?? 3) < 1 || (node.scrollAmount ?? 3) > 20)
            const Text(
              'Enter a whole number from 1 to 20.',
              style: TextStyle(color: AppColors.error, fontSize: 11),
            ),
        ] else ...[
          _configField(
            mode == 'browser'
                ? 'Distance (CSS px)'
                : 'Approx. screen distance (px)',
            node.effectiveScrollDistance.toStringAsFixed(0),
            (value) {
              node.scrollDistance = double.tryParse(value) ?? 0;
              node.scrollDistanceSource = 'custom';
              provider.updateNode(node);
            },
            isNumber: true,
          ),
          if (!node.effectiveScrollDistance.isFinite ||
              node.effectiveScrollDistance < 1 ||
              node.effectiveScrollDistance > 100000)
            const Text(
              'Enter a distance from 1 to 100000 pixels.',
              style: TextStyle(color: AppColors.error, fontSize: 11),
            ),
        ],
        const SizedBox(height: 10),
        SizedBox(
          width: double.infinity,
          child: OutlinedButton.icon(
            icon: const Icon(Icons.play_arrow, size: 16),
            label: const Text('Test Scroll once'),
            onPressed: provider.isExecuting || _testingScroll
                ? null
                : () => _testScrollOnScreen(provider, node),
          ),
        ),
        if (_scrollTestResults[node.id] != null) ...[
          const SizedBox(height: 8),
          SelectableText(
            'Last test: ${_scrollTestResults[node.id]}',
            style: const TextStyle(
              color: AppColors.textSecondary,
              fontSize: 12,
            ),
          ),
        ],
        Theme(
          data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
            tilePadding: EdgeInsets.zero,
            childrenPadding: const EdgeInsets.only(
              left: 8,
              right: 8,
              bottom: 8,
            ),
            title: const Text('Advanced'),
            children: [
              if (mode == 'points') buildTargetScope(),
              if (distanceMode && mode == 'points') buildDistanceSource(),
              if (distanceMode)
                Text(
                  mode == 'browser'
                      ? 'Browser travel is measured in CSS pixels.'
                      : 'Native distance must be measured to pass. Use Wheel notches for input-only scrolling.',
                  style: const TextStyle(
                    color: AppColors.textMuted,
                    fontSize: 11,
                  ),
                ),
              if (mode == 'saved')
                Text(
                  'Saved target: ${node.target!.summary}',
                  style: const TextStyle(
                    color: AppColors.textSecondary,
                    fontSize: 12,
                  ),
                ),
              if (mode == 'points' && node.scrollTargetScope == 'recordedApp')
                Text(
                  path?.targetBinding != null
                      ? 'Recorded window: $boundWindow'
                      : 'Choose the points again to save a window.',
                  style: const TextStyle(
                    color: AppColors.textMuted,
                    fontSize: 11,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  Future<void> _testScrollOnScreen(
    FlowBuilderProvider provider,
    DesktopFlowNode node,
  ) async {
    if (_testingScroll || provider.isExecuting) return;
    setState(() => _testingScroll = true);
    try {
      final message = await provider.testScroll(node);
      if (mounted) setState(() => _scrollTestResults[node.id] = message);
    } catch (error) {
      if (mounted) {
        setState(() => _scrollTestResults[node.id] = 'Failed: $error');
      }
    } finally {
      if (mounted) setState(() => _testingScroll = false);
    }
  }

  Future<void> _pickScrollOnScreen(
    FlowBuilderProvider provider,
    DesktopFlowNode node,
  ) async {
    try {
      await windowManager.hide();
    } catch (_) {}
    try {
      final path = await provider.selectScrollPoints(
        initialPath: node.scrollPath,
        bindTarget: node.scrollTargetScope == 'recordedApp',
      );
      if (path == null || !mounted) return;
      node.scrollPath = path;
      node.scrollDirection = path.direction;
      node.target = null;
      provider.updateNode(node);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Scroll pick failed: $e')));
    } finally {
      try {
        await windowManager.show();
        await windowManager.focus();
      } catch (_) {}
    }
  }

  // ═══════════════════════════════════════════════════════
  //  SWIPE CONFIG SECTION
  // ═══════════════════════════════════════════════════════

  Widget _buildSwipeSection(
    FlowBuilderProvider provider,
    DesktopFlowNode node,
  ) {
    final browser = node.usesBrowserSwipe;
    final hasEndpoints =
        !browser &&
        node.swipeStartX != null &&
        node.swipeStartY != null &&
        node.swipeEndX != null &&
        node.swipeEndY != null;

    return Column(
      children: [
        _buildDropdown<String>(
          label: 'Execution mode',
          value: node.swipeExecution,
          items: [
            const DropdownMenuItem(value: 'auto', child: Text('Auto')),
            const DropdownMenuItem(
              value: 'native',
              child: Text('Desktop Native'),
            ),
            const DropdownMenuItem(
              value: 'browser',
              child: Text('Browser Extension'),
            ),
            if (!{'auto', 'native', 'browser'}.contains(node.swipeExecution))
              DropdownMenuItem(
                value: node.swipeExecution,
                child: const Text('Choose execution mode'),
              ),
          ],
          onChanged: (value) {
            if (value == null) return;
            node.swipeExecution = value;
            provider.updateNode(node);
          },
        ),
        if (node.swipeExecution == 'auto')
          _buildDropdown<String>(
            label: 'Swipe target',
            value: browser ? 'browser' : 'screen',
            items: const [
              DropdownMenuItem(value: 'screen', child: Text('Desktop screen')),
              DropdownMenuItem(
                value: 'browser',
                child: Text('Browser element'),
              ),
            ],
            onChanged: (value) {
              if (value == null) return;
              node.target = value == 'browser'
                  ? const UITargetSelector(mode: UITargetMode.browserDom)
                  : null;
              provider.updateNode(node);
            },
          ),
        _buildDropdown<String>(
          label: 'Gesture',
          value: node.swipeMode,
          items: [
            const DropdownMenuItem(value: 'touch', child: Text('Touch swipe')),
            const DropdownMenuItem(value: 'drag', child: Text('Mouse drag')),
            const DropdownMenuItem(
              value: 'wheel',
              child: Text('Trackpad-style scroll'),
            ),
            if (!{'touch', 'drag', 'wheel'}.contains(node.swipeMode))
              DropdownMenuItem(
                value: node.swipeMode,
                child: const Text('Choose a gesture'),
              ),
          ],
          onChanged: (mode) {
            if (mode == null) return;
            if (node.swipeMode != mode) {
              node.swipePath = null;
              node.swipeButton = null;
            }
            node.swipeMode = mode;
            provider.updateNode(node);
          },
        ),
        Text(
          node.swipeMode == 'touch'
              ? 'Move one finger across the screen. Swipe up to read further down a page.'
              : node.swipeMode == 'wheel'
              ? browser
                    ? 'Swipe up to scroll down. Wheel input is sent at the element center.'
                    : 'Scroll at Start. Swipe up to scroll down. Every 120 px of travel sends one wheel notch.'
              : !browser &&
                    node.swipeButton != null &&
                    node.swipeButton != 'left'
              ? 'Recorded drag with the ${node.swipeButton} mouse button.'
              : 'Hold the left mouse button to select text or drag an item.',
          style: const TextStyle(color: AppColors.textMuted, fontSize: 11),
        ),
        const SizedBox(height: 10),
        if (browser) ...[
          BrowserTargetEditor(
            key: ValueKey('swipe-target-${node.id}'),
            target: node.target,
            onChanged: (target) {
              node.target = target;
              provider.updateNode(node);
            },
          ),
          const Text(
            'Swipe within the selected element on the main page. Use a shorter distance for small targets.',
            style: TextStyle(color: AppColors.textMuted, fontSize: 11),
          ),
        ] else
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              icon: const Icon(Icons.my_location, size: 16),
              label: Text(
                hasEndpoints
                    ? 'Re-pick Swipe on Screen'
                    : 'Pick Swipe on Screen',
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.primary,
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 10),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              onPressed: () => _pickSwipeOnScreen(provider, node),
            ),
          ),

        // ── Picked coordinates summary ──
        if (hasEndpoints) ...[
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: AppColors.surfaceVariant,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: AppColors.border),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 10,
                      height: 10,
                      decoration: const BoxDecoration(
                        color: Color(0xFF22c55e),
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      'Start: (${node.swipeStartX}, ${node.swipeStartY})',
                      style: const TextStyle(
                        color: AppColors.textPrimary,
                        fontSize: 12,
                        fontFamily: 'monospace',
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Row(
                  children: [
                    Container(
                      width: 10,
                      height: 10,
                      decoration: const BoxDecoration(
                        color: Color(0xFFef4444),
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      'End: (${node.swipeEndX}, ${node.swipeEndY})',
                      style: const TextStyle(
                        color: AppColors.textPrimary,
                        fontSize: 12,
                        fontFamily: 'monospace',
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                InkWell(
                  onTap: () {
                    node.swipePath = null;
                    node.swipeStartX = null;
                    node.swipeStartY = null;
                    node.swipeEndX = null;
                    node.swipeEndY = null;
                    provider.updateNode(node);
                  },
                  child: const Text(
                    'Clear \u2715',
                    style: TextStyle(
                      color: AppColors.textMuted,
                      fontSize: 11,
                      decoration: TextDecoration.underline,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],

        // ── Fallback: manual direction/distance (when no endpoints) ──
        if (!hasEndpoints) ...[
          const SizedBox(height: 10),
          Text(
            browser ? 'Element-relative gesture' : 'Or configure manually:',
            style: TextStyle(color: AppColors.textMuted, fontSize: 11),
          ),
          const SizedBox(height: 8),
          DropdownButtonFormField<String>(
            initialValue:
                {
                  'up',
                  'down',
                  'left',
                  'right',
                }.contains(node.swipeDirection ?? 'down')
                ? node.swipeDirection ?? 'down'
                : null,
            dropdownColor: AppColors.surfaceElevated,
            style: const TextStyle(color: AppColors.textPrimary, fontSize: 13),
            decoration: InputDecoration(
              labelText: 'Direction',
              labelStyle: const TextStyle(color: AppColors.textSecondary),
              filled: true,
              fillColor: AppColors.surfaceVariant,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 10,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: const BorderSide(color: AppColors.border),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
                borderSide: const BorderSide(color: AppColors.border),
              ),
            ),
            items: const [
              DropdownMenuItem(value: 'up', child: Text('Up')),
              DropdownMenuItem(value: 'down', child: Text('Down')),
              DropdownMenuItem(value: 'left', child: Text('Left')),
              DropdownMenuItem(value: 'right', child: Text('Right')),
            ],
            onChanged: (val) {
              node.swipeDirection = val ?? 'down';
              provider.updateNode(node);
            },
          ),
          const SizedBox(height: 8),
          _configField(
            browser ? 'Distance (CSS pixels)' : 'Distance (pixels)',
            (node.swipeDistance ?? 300).toString(),
            (val) {
              node.swipeDistance = int.tryParse(val) ?? 0;
              provider.updateNode(node);
            },
            isNumber: true,
          ),
        ],

        // ── Duration (always shown) ──
        const SizedBox(height: 8),
        _configField(
          'Duration (100–5000 ms)',
          (node.swipeDuration ?? 350).toString(),
          (val) {
            node.swipeDuration = int.tryParse(val) ?? 0;
            provider.updateNode(node);
          },
          isNumber: true,
        ),
      ],
    );
  }

  /// Opens the swipe point picker overlay and saves coordinates to the node.
  Future<void> _pickSwipeOnScreen(
    FlowBuilderProvider provider,
    DesktopFlowNode node,
  ) async {
    try {
      await windowManager.hide();
    } catch (_) {}

    try {
      final result = await provider.selectSwipePoints();
      if (result == null || !mounted) return;

      node.swipePath = null;
      node.swipeStartX = (result['startX'] as num?)?.toInt();
      node.swipeStartY = (result['startY'] as num?)?.toInt();
      node.swipeEndX = (result['endX'] as num?)?.toInt();
      node.swipeEndY = (result['endY'] as num?)?.toInt();
      provider.updateNode(node);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Swipe pick failed: $e')));
    } finally {
      try {
        await windowManager.show();
        await windowManager.focus();
      } catch (_) {}
    }
  }

  // ═══════════════════════════════════════════════════════
  Future<void> _selectTargetOnScreen(
    FlowBuilderProvider provider,
    DesktopFlowNode node,
  ) async {
    try {
      await windowManager.hide();
    } catch (_) {}

    try {
      final result = await provider.selectClickPoint();
      if (result == null || !mounted) return;

      final x = _asDouble(result['x']);
      final y = _asDouble(result['y']);
      if (x == null || y == null) return;

      node.target = UITargetSelector.coordinate(x, y);
      provider.updateNode(node);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Target capture failed: $e')));
    } finally {
      try {
        await windowManager.show();
        await windowManager.focus();
      } catch (_) {}
    }
  }

  /// Opens the interactive UI element picker (bounding-box overlay or list
  /// fallback) and populates the node's [UITargetSelector] with the
  /// selected element's UIA attributes.
  Future<void> _selectUIElement(
    FlowBuilderProvider provider,
    DesktopFlowNode node,
  ) async {
    try {
      await windowManager.hide();
    } catch (_) {}

    try {
      final result = await provider.selectUIElement();
      if (result == null || !mounted) return;

      final element = result['element'];
      if (element is! Map) return;

      final el = element.map((k, v) => MapEntry(k.toString(), v));

      // Extract bounding box for spatial disambiguation hints
      final bb = el['boundingBox'] as Map?;
      final bbX = (bb?['x'] as num?)?.toDouble() ?? 0;
      final bbY = (bb?['y'] as num?)?.toDouble() ?? 0;
      final bbW = (bb?['width'] as num?)?.toDouble() ?? 0;
      final bbH = (bb?['height'] as num?)?.toDouble() ?? 0;

      node.target = UITargetSelector.fromAttributes(
        name: el['name'] as String?,
        role: el['role'] as String?,
        automationId: el['automationId'] as String?,
        className: el['className'] as String?,
        hintX: bbX + bbW / 2, // center X
        hintY: bbY + bbH / 2, // center Y
        hintWidth: bbW,
        hintHeight: bbH,
        hintValue: el['value'] as String?,
      );
      provider.updateNode(node);

      if (!mounted) return;
      final elName =
          el['name'] as String? ?? el['role'] as String? ?? 'element';
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Selected: $elName')));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Element selection failed: $e')));
    } finally {
      try {
        await windowManager.show();
        await windowManager.focus();
      } catch (_) {}
    }
  }

  Future<void> _showAppPicker(
    FlowBuilderProvider provider,
    DesktopFlowNode node,
  ) async {
    await provider.loadAvailableApps();
    if (!mounted) return;

    final searchCtrl = TextEditingController();
    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          final query = searchCtrl.text.trim().toLowerCase();
          final apps = provider.availableApps
              .where((app) {
                if (query.isEmpty) return true;
                return app.name.toLowerCase().contains(query) ||
                    app.path.toLowerCase().contains(query);
              })
              .take(250)
              .toList();

          return AlertDialog(
            backgroundColor: AppColors.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: const BorderSide(color: AppColors.border),
            ),
            title: const Text(
              'Select App',
              style: TextStyle(color: AppColors.textPrimary),
            ),
            content: SizedBox(
              width: 520,
              height: 520,
              child: Column(
                children: [
                  TextField(
                    controller: searchCtrl,
                    autofocus: true,
                    style: const TextStyle(color: AppColors.textPrimary),
                    decoration: _inputDecoration(
                      label: 'Search apps',
                      hintText: 'Type app name',
                    ),
                    onChanged: (_) => setDialogState(() {}),
                  ),
                  const SizedBox(height: 12),
                  if (provider.appLoadError != null)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(
                        provider.appLoadError!,
                        style: const TextStyle(
                          color: AppColors.error,
                          fontSize: 12,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  Expanded(
                    child: apps.isEmpty
                        ? const Center(
                            child: Text(
                              'No apps found',
                              style: TextStyle(color: AppColors.textMuted),
                            ),
                          )
                        : ListView.separated(
                            itemCount: apps.length,
                            separatorBuilder: (_, __) => const Divider(
                              color: AppColors.divider,
                              height: 1,
                            ),
                            itemBuilder: (context, index) {
                              final app = apps[index];
                              return ListTile(
                                dense: true,
                                leading: const Icon(
                                  Icons.apps,
                                  color: AppColors.success,
                                ),
                                title: Text(
                                  app.name,
                                  style: const TextStyle(
                                    color: AppColors.textPrimary,
                                    fontSize: 13,
                                  ),
                                ),
                                subtitle: Text(
                                  app.path,
                                  style: const TextStyle(
                                    color: AppColors.textMuted,
                                    fontSize: 11,
                                  ),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                onTap: () {
                                  node.appName = app.name;
                                  node.appPath = app.path;
                                  provider.updateNode(node);
                                  Navigator.pop(ctx);
                                },
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () async {
                  await provider.loadAvailableApps(force: true);
                  setDialogState(() {});
                },
                child: const Text('Refresh'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Close'),
              ),
            ],
          );
        },
      ),
    );
    searchCtrl.dispose();
  }

  //  EXECUTION LOG
  // ═══════════════════════════════════════════════════════

  Widget _buildExecutionLog(FlowBuilderProvider provider) {
    return Container(
      height: 120,
      decoration: const BoxDecoration(
        color: AppColors.surface,
        border: Border(top: BorderSide(color: AppColors.border)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Row(
              children: [
                const Text(
                  'EXECUTION LOG',
                  style: TextStyle(
                    color: AppColors.textMuted,
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 1.2,
                  ),
                ),
                const SizedBox(width: 12),
                if (provider.lastResult != null)
                  Flexible(
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: provider.lastResult!.success
                            ? AppColors.success.withValues(alpha: 0.15)
                            : AppColors.error.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        provider.lastResult!.success
                            ? '✓ Completed (${provider.lastResult!.elapsed.inMilliseconds}ms)'
                            : '✗ Failed: ${provider.lastResult!.errorMessage}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: provider.lastResult!.success
                              ? AppColors.success
                              : AppColors.error,
                          fontSize: 11,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              itemCount: provider.progressLog.length,
              itemBuilder: (context, index) {
                final prog = provider.progressLog[index];
                return Padding(
                  padding: const EdgeInsets.only(bottom: 2),
                  child: Text(
                    prog.totalSteps == 0
                        ? '${prog.currentStep} actions  ${prog.message}'
                        : '${prog.currentStep}/${prog.totalSteps}  ${prog.message}',
                    style: TextStyle(
                      color: prog.status == 'failed'
                          ? AppColors.error
                          : prog.status == 'completed'
                          ? AppColors.success
                          : AppColors.textSecondary,
                      fontSize: 12,
                      fontFamily: 'monospace',
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  // ═══════════════════════════════════════════════════════
  //  TRIGGER DIALOG
  // ═══════════════════════════════════════════════════════

  Future<void> _showTriggerDialog(BuildContext context) async {
    final provider = context.read<FlowBuilderProvider>();
    final flow = provider.currentFlow;
    if (flow == null) return;
    final original = flow.trigger;
    var type = original.type;
    var enabled = original.automatic;
    var match = original.elementMatch;
    String? error;
    var combo = original.hotkeyCombo ?? '';
    var interval = (original.scheduleIntervalMs ?? 60000).toString();
    final issue = getIt.isRegistered<FlowTriggerService>()
        ? getIt<FlowTriggerService>().issue(flow.id)
        : null;
    final updated = await showDialog<FlowTrigger>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, refresh) {
          return AlertDialog(
            backgroundColor: AppColors.surface,
            title: const Text('Flow Trigger'),
            scrollable: true,
            content: SizedBox(
              width: 410,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final option in FlowTriggerType.values)
                    ListTile(
                      leading: Icon(
                        type == option
                            ? Icons.radio_button_checked
                            : Icons.radio_button_off,
                        color: AppColors.primary,
                      ),
                      title: Text(option.displayName),
                      dense: true,
                      onTap: () => refresh(() {
                        type = option;
                        error = null;
                      }),
                    ),
                  if (type == FlowTriggerType.hotkey)
                    TextFormField(
                      key: const ValueKey('combo'),
                      initialValue: combo,
                      decoration: _inputDecoration(
                        label: 'Hotkey combo (e.g. ctrl+shift+f8)',
                      ),
                      onChanged: (s) => combo = s,
                    ),
                  if (type == FlowTriggerType.scheduled)
                    TextFormField(
                      key: const ValueKey('interval'),
                      initialValue: interval,
                      keyboardType: TextInputType.number,
                      decoration: _inputDecoration(
                        label: 'Interval (milliseconds)',
                      ),
                      onChanged: (s) => interval = s,
                    ),
                  if (type == FlowTriggerType.elementAppear) ...[
                    if (match != null)
                      Text('Current target: ${match!.summary}'),
                    TextFormField(
                      key: const ValueKey('element'),
                      initialValue: match?.name ?? '',
                      decoration: _inputDecoration(
                        label: 'Element name contains',
                      ),
                      onChanged: (s) {
                        match = UITargetSelector.fromAttributes(name: s.trim());
                      },
                    ),
                    const Text(
                      'Entering a name replaces the current selector. The active window is checked once a second. A visible match runs once until it disappears.',
                    ),
                  ],
                  if (type != FlowTriggerType.manual) ...[
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('Enable automatic runs'),
                      value: enabled,
                      onChanged: (value) => refresh(() {
                        enabled = value;
                        error = null;
                      }),
                    ),
                    const Text(
                      'Save the flow to apply. Runs while the Agent is open and can send input to the foreground app. Stop or a failed run pauses this trigger until you save it again or restart.',
                    ),
                  ],
                  if (error != null || issue != null)
                    Text(
                      error ?? issue!,
                      style: const TextStyle(color: AppColors.warning),
                    ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () {
                  final trigger = FlowTrigger(
                    type: type,
                    elementMatch: match,
                    enabled: type == FlowTriggerType.manual || enabled,
                    armed: type != FlowTriggerType.manual && enabled,
                    hotkeyCombo: combo.trim().isEmpty ? null : combo.trim(),
                    scheduleIntervalMs:
                        interval ==
                                (original.scheduleIntervalMs ?? 60000)
                                    .toString() &&
                            type != FlowTriggerType.scheduled
                        ? original.scheduleIntervalMs
                        : int.tryParse(interval),
                  );
                  final validation = FlowTriggerService.validate(trigger);
                  if (validation != null) {
                    refresh(() => error = validation);
                    return;
                  }
                  Navigator.pop(ctx, trigger);
                },
                child: const Text('Apply'),
              ),
            ],
          );
        },
      ),
    );
    if (mounted && identical(flow, provider.currentFlow) && updated != null) {
      provider.updateFlowTrigger(updated);
    }
  }

  // ═══════════════════════════════════════════════════════
  //  HELPERS
  // ═══════════════════════════════════════════════════════

  Widget _configField(
    String label,
    String initialValue,
    void Function(String) onChanged, {
    String? hintText,
    bool isNumber = false,
    int maxLines = 1,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: _ConfigTextField(
        label: label,
        initialValue: initialValue,
        onChanged: onChanged,
        hintText: hintText,
        isNumber: isNumber,
        maxLines: maxLines,
      ),
    );
  }

  Widget _buildDropdown<T>({
    required String label,
    required T value,
    required List<DropdownMenuItem<T>> items,
    required ValueChanged<T?> onChanged,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: DropdownButtonFormField<T>(
        key: ValueKey((label, value)),
        initialValue: value,
        isExpanded: true,
        dropdownColor: AppColors.surfaceElevated,
        style: const TextStyle(color: AppColors.textPrimary, fontSize: 13),
        decoration: _inputDecoration(label: label),
        items: [
          if (!items.any((item) => item.value == value))
            DropdownMenuItem<T>(
              value: value,
              enabled: false,
              child: Text('Unsupported ($value)'),
            ),
          ...items,
        ],
        onChanged: onChanged,
      ),
    );
  }

  InputDecoration _inputDecoration({required String label, String? hintText}) {
    return InputDecoration(
      labelText: label,
      labelStyle: const TextStyle(color: AppColors.textSecondary),
      hintText: hintText,
      hintStyle: const TextStyle(color: AppColors.textMuted),
      filled: true,
      fillColor: AppColors.surfaceVariant,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: const BorderSide(color: AppColors.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: const BorderSide(color: AppColors.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: const BorderSide(color: AppColors.primary),
      ),
    );
  }

  IconData _nodeIcon(DesktopFlowNodeType type) {
    switch (type) {
      case DesktopFlowNodeType.start:
        return Icons.play_circle;
      case DesktopFlowNodeType.click:
        return Icons.mouse;
      case DesktopFlowNodeType.doubleClick:
        return Icons.ads_click;
      case DesktopFlowNodeType.rightClick:
        return Icons.touch_app;
      case DesktopFlowNodeType.typeText:
        return Icons.text_fields;
      case DesktopFlowNodeType.keyboard:
        return Icons.keyboard;
      case DesktopFlowNodeType.hotkey:
        return Icons.keyboard_alt;
      case DesktopFlowNodeType.launchApp:
        return Icons.launch;
      case DesktopFlowNodeType.delay:
        return Icons.timer;
      case DesktopFlowNodeType.screenshot:
        return Icons.screenshot_monitor;
      case DesktopFlowNodeType.scroll:
        return Icons.swap_vert;
      case DesktopFlowNodeType.swipe:
        return Icons.swipe;
      case DesktopFlowNodeType.repeat:
        return Icons.loop;
      case DesktopFlowNodeType.conditional:
        return Icons.call_split;
      case DesktopFlowNodeType.visualTrigger:
        return Icons.image_search;
      case DesktopFlowNodeType.uiDetect:
        return Icons.find_in_page;
      case DesktopFlowNodeType.unlock:
        return Icons.lock_open;
      case DesktopFlowNodeType.dataIterator:
        return Icons.playlist_play;
      case DesktopFlowNodeType.done:
        return Icons.check_circle;
    }
  }
}

class _ConfigTextField extends StatefulWidget {
  final String label;
  final String initialValue;
  final ValueChanged<String> onChanged;
  final String? hintText;
  final bool isNumber;
  final int maxLines;

  const _ConfigTextField({
    required this.label,
    required this.initialValue,
    required this.onChanged,
    this.hintText,
    this.isNumber = false,
    this.maxLines = 1,
  });

  @override
  State<_ConfigTextField> createState() => _ConfigTextFieldState();
}

class _ConfigTextFieldState extends State<_ConfigTextField> {
  late final TextEditingController _controller;
  late final FocusNode _focusNode;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialValue);
    _focusNode = FocusNode();
  }

  @override
  void didUpdateWidget(covariant _ConfigTextField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialValue != _controller.text && !_focusNode.hasFocus) {
      _controller.text = widget.initialValue;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return TextFormField(
      controller: _controller,
      focusNode: _focusNode,
      style: const TextStyle(color: AppColors.textPrimary, fontSize: 13),
      maxLines: widget.maxLines,
      keyboardType: widget.isNumber ? TextInputType.number : TextInputType.text,
      decoration: InputDecoration(
        labelText: widget.label,
        labelStyle: const TextStyle(color: AppColors.textSecondary),
        hintText: widget.hintText,
        hintStyle: const TextStyle(color: AppColors.textMuted),
        filled: true,
        fillColor: AppColors.surfaceVariant,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 10,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: AppColors.border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: AppColors.border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: const BorderSide(color: AppColors.primary),
        ),
      ),
      onChanged: widget.onChanged,
    );
  }
}

class _ScreenCapture {
  final Uint8List imageBytes;
  final int imageWidth;
  final int imageHeight;
  final int screenLeft;
  final int screenTop;
  final int screenWidth;
  final int screenHeight;

  const _ScreenCapture({
    required this.imageBytes,
    required this.imageWidth,
    required this.imageHeight,
    required this.screenLeft,
    required this.screenTop,
    required this.screenWidth,
    required this.screenHeight,
  });
}

class _OverlayRegionSelection {
  final _ScreenCapture capture;
  final _ScreenTargetSelection target;

  const _OverlayRegionSelection({required this.capture, required this.target});
}

class _ScreenTargetSelection {
  final double x;
  final double y;
  final double width;
  final double height;
  final double imageX;
  final double imageY;
  final double imageWidth;
  final double imageHeight;

  const _ScreenTargetSelection({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    required this.imageX,
    required this.imageY,
    required this.imageWidth,
    required this.imageHeight,
  });

  bool get hasArea => width > 3 && height > 3;
}

// ═══════════════════════════════════════════════════════════════════
//  PALETTE ITEM
// ═══════════════════════════════════════════════════════════════════

class _PaletteItem extends StatelessWidget {
  final DesktopFlowNodeType type;
  final VoidCallback onTap;

  const _PaletteItem({required this.type, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(8),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              children: [
                Icon(_icon, size: 16, color: _color),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    type.displayName,
                    style: const TextStyle(
                      color: AppColors.textSecondary,
                      fontSize: 13,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  IconData get _icon {
    switch (type) {
      case DesktopFlowNodeType.click:
        return Icons.mouse;
      case DesktopFlowNodeType.doubleClick:
        return Icons.ads_click;
      case DesktopFlowNodeType.rightClick:
        return Icons.touch_app;
      case DesktopFlowNodeType.typeText:
        return Icons.text_fields;
      case DesktopFlowNodeType.keyboard:
        return Icons.keyboard;
      case DesktopFlowNodeType.hotkey:
        return Icons.keyboard_alt;
      case DesktopFlowNodeType.launchApp:
        return Icons.launch;
      case DesktopFlowNodeType.delay:
        return Icons.timer;
      case DesktopFlowNodeType.screenshot:
        return Icons.screenshot_monitor;
      case DesktopFlowNodeType.scroll:
        return Icons.swap_vert;
      case DesktopFlowNodeType.repeat:
        return Icons.loop;
      case DesktopFlowNodeType.conditional:
        return Icons.call_split;
      case DesktopFlowNodeType.visualTrigger:
        return Icons.image_search;
      case DesktopFlowNodeType.uiDetect:
        return Icons.find_in_page;
      case DesktopFlowNodeType.swipe:
        return Icons.swipe;
      case DesktopFlowNodeType.unlock:
        return Icons.lock_open;
      case DesktopFlowNodeType.dataIterator:
        return Icons.playlist_play;
      default:
        return Icons.circle;
    }
  }

  Color get _color {
    switch (type) {
      case DesktopFlowNodeType.click:
      case DesktopFlowNodeType.doubleClick:
      case DesktopFlowNodeType.rightClick:
        return AppColors.primary;
      case DesktopFlowNodeType.typeText:
        return AppColors.secondary;
      case DesktopFlowNodeType.keyboard:
      case DesktopFlowNodeType.hotkey:
        return AppColors.accent;
      case DesktopFlowNodeType.launchApp:
        return AppColors.success;
      case DesktopFlowNodeType.delay:
      case DesktopFlowNodeType.screenshot:
        return AppColors.warning;
      case DesktopFlowNodeType.scroll:
        return AppColors.primaryLight;
      case DesktopFlowNodeType.repeat:
      case DesktopFlowNodeType.conditional:
        return AppColors.error;
      case DesktopFlowNodeType.visualTrigger:
        return AppColors.secondary;
      case DesktopFlowNodeType.uiDetect:
        return AppColors.accent;
      case DesktopFlowNodeType.unlock:
        return const Color(0xFF8b5cf6); // Purple — security/lock
      case DesktopFlowNodeType.dataIterator:
        return const Color(0xFF06b6d4); // Cyan — iteration/loop
      default:
        return AppColors.textMuted;
    }
  }
}

// ═══════════════════════════════════════════════════════════════════
//  NODE CARD WIDGET
// ═══════════════════════════════════════════════════════════════════

class _NodeCard extends StatelessWidget {
  final DesktopFlowNode node;
  final bool isSelected;
  final bool isExecuting;
  final bool isConnecting;
  final VoidCallback? onDelete;

  const _NodeCard({
    required this.node,
    required this.isSelected,
    required this.isExecuting,
    required this.isConnecting,
    this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    Color borderColor = AppColors.border;
    if (isExecuting) {
      borderColor = AppColors.warning;
    } else if (isSelected) {
      borderColor = AppColors.primary;
    } else if (isConnecting) {
      borderColor = AppColors.secondary.withValues(alpha: 0.5);
    }

    return Container(
      width: 170,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: isExecuting
            ? AppColors.warning.withValues(alpha: 0.08)
            : AppColors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: borderColor, width: isSelected ? 2 : 1),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.2),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header row
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  color: _nodeColor.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Icon(_nodeIcon, size: 14, color: _nodeColor),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  node.label,
                  style: const TextStyle(
                    color: AppColors.textPrimary,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (onDelete != null)
                InkWell(
                  onTap: onDelete,
                  child: const Icon(
                    Icons.close,
                    size: 14,
                    color: AppColors.textMuted,
                  ),
                ),
            ],
          ),

          // Config summary
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              node.configSummary,
              style: const TextStyle(color: AppColors.textMuted, fontSize: 10),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  IconData get _nodeIcon {
    switch (node.nodeType) {
      case DesktopFlowNodeType.start:
        return Icons.play_circle;
      case DesktopFlowNodeType.click:
        return Icons.mouse;
      case DesktopFlowNodeType.doubleClick:
        return Icons.ads_click;
      case DesktopFlowNodeType.rightClick:
        return Icons.touch_app;
      case DesktopFlowNodeType.typeText:
        return Icons.text_fields;
      case DesktopFlowNodeType.keyboard:
        return Icons.keyboard;
      case DesktopFlowNodeType.hotkey:
        return Icons.keyboard_alt;
      case DesktopFlowNodeType.launchApp:
        return Icons.launch;
      case DesktopFlowNodeType.delay:
        return Icons.timer;
      case DesktopFlowNodeType.screenshot:
        return Icons.screenshot_monitor;
      case DesktopFlowNodeType.scroll:
        return Icons.swap_vert;
      case DesktopFlowNodeType.swipe:
        return Icons.swipe;
      case DesktopFlowNodeType.repeat:
        return Icons.loop;
      case DesktopFlowNodeType.conditional:
        return Icons.call_split;
      case DesktopFlowNodeType.visualTrigger:
        return Icons.image_search;
      case DesktopFlowNodeType.uiDetect:
        return Icons.find_in_page;
      case DesktopFlowNodeType.unlock:
        return Icons.lock_open;
      case DesktopFlowNodeType.dataIterator:
        return Icons.playlist_play;
      case DesktopFlowNodeType.done:
        return Icons.check_circle;
    }
  }

  Color get _nodeColor {
    switch (node.nodeType) {
      case DesktopFlowNodeType.start:
        return AppColors.success;
      case DesktopFlowNodeType.click:
      case DesktopFlowNodeType.doubleClick:
      case DesktopFlowNodeType.rightClick:
        return AppColors.primary;
      case DesktopFlowNodeType.typeText:
        return AppColors.secondary;
      case DesktopFlowNodeType.keyboard:
      case DesktopFlowNodeType.hotkey:
        return AppColors.accent;
      case DesktopFlowNodeType.launchApp:
        return AppColors.success;
      case DesktopFlowNodeType.delay:
      case DesktopFlowNodeType.screenshot:
        return AppColors.warning;
      case DesktopFlowNodeType.scroll:
      case DesktopFlowNodeType.swipe:
        return AppColors.primaryLight;
      case DesktopFlowNodeType.repeat:
      case DesktopFlowNodeType.conditional:
        return AppColors.error;
      case DesktopFlowNodeType.visualTrigger:
        return AppColors.secondary;
      case DesktopFlowNodeType.uiDetect:
        return AppColors.accent;
      case DesktopFlowNodeType.unlock:
        return const Color(0xFF8b5cf6);
      case DesktopFlowNodeType.dataIterator:
        return const Color(0xFF06b6d4);
      case DesktopFlowNodeType.done:
        return AppColors.success;
    }
  }
}

// ═══════════════════════════════════════════════════════════════════
//  GRID PAINTER
// ═══════════════════════════════════════════════════════════════════

class _GridPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = AppColors.border.withValues(alpha: 0.3)
      ..strokeWidth = 0.5;

    const gridSize = 40.0;

    for (double x = 0; x < size.width; x += gridSize) {
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
    for (double y = 0; y < size.height; y += gridSize) {
      canvas.drawLine(Offset(0, y), Offset(size.width, y), paint);
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

// ═══════════════════════════════════════════════════════════════════
//  EDGE PAINTER
// ═══════════════════════════════════════════════════════════════════

class _EdgePainter extends CustomPainter {
  final List<DesktopFlowNode> nodes;
  final List<DesktopFlowEdge> edges;
  final String? executingNodeId;
  final Offset? pendingEdgeStart;
  final Offset? pendingEdgeEnd;
  final String? pendingEdgeLabel;

  _EdgePainter({
    required this.nodes,
    required this.edges,
    this.executingNodeId,
    this.pendingEdgeStart,
    this.pendingEdgeEnd,
    this.pendingEdgeLabel,
  });

  @override
  void paint(Canvas canvas, Size size) {
    const nodeWidth = 170.0;
    const nodeHeight = 80.0;
    // Standard 2-port layout
    const successPortOffsetX = nodeWidth / 2 - 16;
    const failurePortOffsetX = nodeWidth / 2 + 16;
    // Data Iterator 3-port layout
    const bodyPortOffsetX = nodeWidth / 2 - 32;
    const donePortOffsetX = nodeWidth / 2;
    const iterFailurePortOffsetX = nodeWidth / 2 + 32;

    for (final edge in edges) {
      final fromNode = _findNode(edge.fromNodeId);
      final toNode = _findNode(edge.toNodeId);
      if (fromNode == null || toNode == null) continue;

      // Choose start X based on edge label and node type
      double portOffsetX;
      if (fromNode.nodeType == DesktopFlowNodeType.dataIterator ||
          fromNode.nodeType == DesktopFlowNodeType.repeat) {
        final label = edge.label?.toLowerCase();
        if (label == 'body') {
          portOffsetX = bodyPortOffsetX;
        } else if (label == 'done') {
          portOffsetX = donePortOffsetX;
        } else if (_isFailureLabel(label)) {
          portOffsetX = iterFailurePortOffsetX;
        } else {
          portOffsetX = bodyPortOffsetX; // legacy: success → body
        }
      } else {
        portOffsetX = _isFailureLabel(edge.label)
            ? failurePortOffsetX
            : successPortOffsetX;
      }

      final from = Offset(
        fromNode.x + portOffsetX,
        fromNode.y + nodeHeight + 14,
      );
      final to = Offset(toNode.x + nodeWidth / 2, toNode.y);

      // Color by label
      Color edgeColor;
      if (executingNodeId != null && edge.toNodeId == executingNodeId) {
        edgeColor = AppColors.warning;
      } else if (_isFailureLabel(edge.label)) {
        edgeColor = AppColors.error.withValues(alpha: 0.7);
      } else if (edge.label?.toLowerCase() == 'body') {
        edgeColor = const Color(0xFF06b6d4).withValues(alpha: 0.8);
      } else if (edge.label?.toLowerCase() == 'done') {
        edgeColor = AppColors.success.withValues(alpha: 0.8);
      } else {
        edgeColor = AppColors.success.withValues(alpha: 0.7);
      }

      _drawBezierEdge(canvas, from, to, edgeColor);

      // Draw label on the midpoint
      if (edge.label != null && edge.label!.isNotEmpty) {
        final midX = (from.dx + to.dx) / 2;
        final midY = (from.dy + to.dy) / 2;
        final textPainter = TextPainter(
          text: TextSpan(
            text: _edgeSymbol(edge.label),
            style: TextStyle(
              color: edgeColor,
              fontSize: 12,
              fontWeight: FontWeight.bold,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        final bgRect = RRect.fromRectAndRadius(
          Rect.fromCenter(
            center: Offset(midX, midY),
            width: textPainter.width + 8,
            height: textPainter.height + 4,
          ),
          const Radius.circular(4),
        );
        canvas.drawRRect(
          bgRect,
          Paint()..color = AppColors.surface.withValues(alpha: 0.9),
        );
        textPainter.paint(
          canvas,
          Offset(midX - textPainter.width / 2, midY - textPainter.height / 2),
        );
      }
    }

    // Draw rubber-band (pending) edge
    if (pendingEdgeStart != null && pendingEdgeEnd != null) {
      Color rubberColor;
      if (_isFailureLabel(pendingEdgeLabel)) {
        rubberColor = AppColors.error.withValues(alpha: 0.6);
      } else if (pendingEdgeLabel == 'body') {
        rubberColor = const Color(0xFF06b6d4).withValues(alpha: 0.6);
      } else if (pendingEdgeLabel == 'done') {
        rubberColor = AppColors.success.withValues(alpha: 0.6);
      } else {
        rubberColor = AppColors.success.withValues(alpha: 0.6);
      }
      _drawBezierEdge(
        canvas,
        pendingEdgeStart!,
        pendingEdgeEnd!,
        rubberColor,
        isDashed: true,
      );
    }
  }

  void _drawBezierEdge(
    Canvas canvas,
    Offset from,
    Offset to,
    Color color, {
    bool isDashed = false,
  }) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 2
      ..style = PaintingStyle.stroke;

    final dy = (to.dy - from.dy).abs() * 0.5;
    final path = Path()
      ..moveTo(from.dx, from.dy)
      ..cubicTo(from.dx, from.dy + dy, to.dx, to.dy - dy, to.dx, to.dy);

    canvas.drawPath(path, paint);

    final arrowPaint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;

    const arrowSize = 8.0;
    final arrowPath = Path()
      ..moveTo(to.dx, to.dy)
      ..lineTo(to.dx - arrowSize * 0.5, to.dy - arrowSize)
      ..lineTo(to.dx + arrowSize * 0.5, to.dy - arrowSize)
      ..close();

    canvas.drawPath(arrowPath, arrowPaint);
  }

  bool _isFailureLabel(String? label) {
    return label == 'failure' || label == 'false';
  }

  String _edgeSymbol(String? label) {
    if (label == 'success' || label == 'true') {
      return '${String.fromCharCode(0x2713)} True';
    }
    if (label == 'failure' || label == 'false') {
      return '${String.fromCharCode(0x2717)} False';
    }
    if (label == 'body') {
      return '↻ Body';
    }
    if (label == 'done') {
      return '${String.fromCharCode(0x2713)} Done';
    }
    return '';
  }

  DesktopFlowNode? _findNode(String id) {
    try {
      return nodes.firstWhere((n) => n.id == id);
    } catch (_) {
      return null;
    }
  }

  @override
  bool shouldRepaint(covariant _EdgePainter oldDelegate) => true;
}

// ═════════════════════════════════════════════════════════════════
//  PORT DOT (input/output connection point)
// ═════════════════════════════════════════════════════════════════

class _PortDot extends StatelessWidget {
  final Color color;
  final bool isInput;
  final bool pulsing;

  const _PortDot({
    required this.color,
    required this.isInput,
    required this.pulsing,
  });

  @override
  Widget build(BuildContext context) {
    final dot = MouseRegion(
      cursor: SystemMouseCursors.grab,
      child: Container(
        width: 14,
        height: 14,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: color.withValues(alpha: 0.2),
          border: Border.all(color: color, width: 2),
          boxShadow: pulsing
              ? [
                  BoxShadow(
                    color: color.withValues(alpha: 0.4),
                    blurRadius: 8,
                    spreadRadius: 2,
                  ),
                ]
              : null,
        ),
      ),
    );
    // Output ports already have a label-specific tooltip. Nesting another
    // overlay anchor here adds duplicate semantics and duplicate hover text.
    return isInput
        ? FlowTooltip(message: 'Drop here to connect', child: dot)
        : dot;
  }
}

// ═════════════════════════════════════════════════════════════════
//  EDGE CUT BUTTON (hover-reveal scissors at edge midpoint)
// ═════════════════════════════════════════════════════════════════

class _EdgeCutButton extends StatefulWidget {
  final Color color;
  final VoidCallback onCut;

  const _EdgeCutButton({required this.color, required this.onCut});

  @override
  State<_EdgeCutButton> createState() => _EdgeCutButtonState();
}

class _EdgeCutButtonState extends State<_EdgeCutButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: widget.onCut,
        child: AnimatedOpacity(
          opacity: _hovered ? 1.0 : 0.0,
          duration: const Duration(milliseconds: 150),
          child: Container(
            width: 28,
            height: 28,
            decoration: BoxDecoration(
              color: AppColors.surface,
              shape: BoxShape.circle,
              border: Border.all(
                color: widget.color.withValues(alpha: 0.6),
                width: 1.5,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.3),
                  blurRadius: 4,
                ),
              ],
            ),
            child: Icon(Icons.content_cut, size: 14, color: widget.color),
          ),
        ),
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════
//  UNLOCK PASSWORD FIELD WIDGET
// ═══════════════════════════════════════════════════════════════════

/// A self-contained password input widget for the Unlock node config panel.
///
/// Shows an obscured text field with Save / Clear buttons.
/// The password is never displayed after saving — only the indicator changes.
class _UnlockPasswordField extends StatefulWidget {
  final bool hasPassword;
  final Future<bool> Function(String password) onSave;
  final Future<void> Function() onClear;

  const _UnlockPasswordField({
    super.key,
    required this.hasPassword,
    required this.onSave,
    required this.onClear,
  });

  @override
  State<_UnlockPasswordField> createState() => _UnlockPasswordFieldState();
}

class _UnlockPasswordFieldState extends State<_UnlockPasswordField> {
  final _controller = TextEditingController();
  bool _obscure = true;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _controller.addListener(_onTextChanged);
  }

  void _onTextChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_onTextChanged);
    // Clear sensitive text from memory
    _controller.clear();
    _controller.dispose();
    super.dispose();
  }

  Future<void> _handleSave() async {
    if (_saving || _controller.text.isEmpty) return;
    final messenger = ScaffoldMessenger.of(context);
    setState(() => _saving = true);
    try {
      final ok = await widget.onSave(_controller.text);
      if (mounted) {
        _controller.clear();
        messenger.showSnackBar(
          SnackBar(
            content: Text(
              ok
                  ? 'Save the flow to apply the password.'
                  : 'Could not stage this password.',
            ),
            backgroundColor: ok ? null : AppColors.warning,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          'PASSWORD',
          style: TextStyle(
            color: AppColors.textMuted,
            fontSize: 11,
            fontWeight: FontWeight.w600,
            letterSpacing: 1.2,
          ),
        ),
        const SizedBox(height: 6),
        TextField(
          controller: _controller,
          obscureText: _obscure,
          style: const TextStyle(color: AppColors.textPrimary, fontSize: 13),
          onSubmitted: (_) => _handleSave(),
          decoration: InputDecoration(
            hintText: widget.hasPassword
                ? 'Enter new password to update'
                : 'Enter your Windows password',
            hintStyle: TextStyle(
              color: AppColors.textMuted.withValues(alpha: 0.6),
              fontSize: 12,
            ),
            filled: true,
            fillColor: AppColors.background,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 10,
            ),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: AppColors.border),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(color: AppColors.border),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(8),
              borderSide: const BorderSide(
                color: Color(0xFF8b5cf6),
                width: 1.5,
              ),
            ),
            suffixIcon: IconButton(
              icon: Icon(
                _obscure ? Icons.visibility_off : Icons.visibility,
                size: 18,
                color: AppColors.textMuted,
              ),
              onPressed: () => setState(() => _obscure = !_obscure),
            ),
          ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: ElevatedButton(
                onPressed: _saving || _controller.text.isEmpty
                    ? null
                    : _handleSave,
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF8b5cf6),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
                child: _saving
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Text('Apply Password'),
              ),
            ),
            if (widget.hasPassword) ...[
              const SizedBox(width: 8),
              TextButton(
                onPressed: () async {
                  final messenger = ScaffoldMessenger.of(context);
                  await widget.onClear();
                  if (mounted) {
                    messenger.showSnackBar(
                      const SnackBar(
                        content: Text('Save the flow to clear the password.'),
                      ),
                    );
                  }
                },
                style: TextButton.styleFrom(foregroundColor: AppColors.error),
                child: const Text('Clear'),
              ),
            ],
          ],
        ),
      ],
    );
  }
}
