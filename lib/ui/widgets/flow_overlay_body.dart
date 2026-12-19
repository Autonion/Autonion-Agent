import 'package:flutter/material.dart';

/// Preserve the editor while the native window is temporarily a small run bar.
/// The hidden editor keeps normal layout constraints, focus and accessibility
/// expose only the active body, and switching back does not recreate its state.
class FlowOverlayBody extends StatefulWidget {
  const FlowOverlayBody({
    super.key,
    required this.compact,
    required this.child,
    required this.overlay,
  });

  final bool compact;
  final Widget child;
  final Widget overlay;

  @override
  State<FlowOverlayBody> createState() => _FlowOverlayBodyState();
}

class _FlowOverlayBodyState extends State<FlowOverlayBody> {
  Size _editorSize = const Size(1100, 750);

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      if (!widget.compact) _editorSize = constraints.biggest;
      return Stack(
        fit: StackFit.expand,
        children: [
          Offstage(
            offstage: widget.compact,
            child: ExcludeFocus(
              excluding: widget.compact,
              child: TickerMode(
                enabled: !widget.compact,
                child: OverflowBox(
                  alignment: Alignment.topLeft,
                  minWidth: _editorSize.width,
                  maxWidth: _editorSize.width,
                  minHeight: _editorSize.height,
                  maxHeight: _editorSize.height,
                  child: widget.child,
                ),
              ),
            ),
          ),
          if (widget.compact) widget.overlay,
        ],
      );
    },
  );
}
