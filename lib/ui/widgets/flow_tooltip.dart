import 'package:flutter/material.dart';

/// Keep each tooltip's overlay traversal anchor in its own semantics node.
/// Flutter on Windows can otherwise merge sibling anchors and leave an
/// orphaned overlay node (flutter/flutter#182444).
class FlowTooltip extends StatelessWidget {
  const FlowTooltip({super.key, required this.message, required this.child});

  final String message;
  final Widget child;

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    explicitChildNodes: true,
    child: Tooltip(message: message, child: child),
  );
}
