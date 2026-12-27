import 'package:autonion_cross_device/ui/widgets/flow_overlay_body.dart';
import 'package:autonion_cross_device/ui/widgets/flow_tooltip.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';

List<SemanticsNode> _nodes(WidgetTester tester) {
  final result = <SemanticsNode>[];
  void collect(SemanticsNode node) {
    result.add(node);
    node.visitChildren((child) {
      collect(child);
      return true;
    });
  }

  collect(
    tester.binding.renderViews.first.owner!.semanticsOwner!.rootSemanticsNode!,
  );
  return result;
}

void _expectAttachedTooltipAnchors(WidgetTester tester) {
  final data = _nodes(tester).map((n) => n.getSemanticsData()).toList();
  final parents = data
      .map((d) => d.traversalParentIdentifier)
      .whereType<Object>()
      .toList();
  expect(parents.toSet().length, parents.length);
  for (final child
      in data.map((d) => d.traversalChildIdentifier).whereType<Object>()) {
    expect(
      parents,
      contains(child),
      reason: 'Every overlay must have a reachable traversal parent',
    );
  }
}

void main() {
  testWidgets(
    'sibling flow tooltips keep separate accessible overlay anchors',
    (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView(
              children: [
                Row(
                  children: [
                    for (final label in ['success', 'failure'])
                      FlowTooltip(
                        message: '$label — drag to connect',
                        child: const SizedBox(width: 30, height: 30),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
      // Showing both at once exercises the anchor-merge failure reported by the
      // Windows AXTree bridge, rather than just checking labels are present.
      for (final label in ['success', 'failure']) {
        tester
            .state<TooltipState>(
              find.byWidgetPredicate(
                (w) => w is Tooltip && w.message == '$label — drag to connect',
              ),
            )
            .ensureTooltipVisible();
      }
      await tester.pumpAndSettle();
      _expectAttachedTooltipAnchors(tester);
      final parents = _nodes(
        tester,
      ).where((n) => n.getSemanticsData().traversalParentIdentifier != null);
      expect(parents.length, greaterThanOrEqualTo(2));
      Tooltip.dismissAllToolTips();
      await tester.pumpAndSettle();
      _expectAttachedTooltipAnchors(tester);
      expect(tester.takeException(), isNull);
      semantics.dispose();
    },
  );

  testWidgets(
    'compact run bar keeps editor state and excludes hidden semantics',
    (tester) async {
      final semantics = tester.ensureSemantics();
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final editorKey = GlobalKey<_EditorState>();
      final editor = _Editor(key: editorKey);
      Future<void> show(bool compact, Size size) async {
        await tester.binding.setSurfaceSize(size);
        await tester.pumpWidget(
          MaterialApp(
            home: FlowOverlayBody(
              compact: compact,
              overlay: const Material(child: Text('Stop flow')),
              child: editor,
            ),
          ),
        );
        await tester.pumpAndSettle();
        _expectAttachedTooltipAnchors(tester);
        expect(tester.takeException(), isNull);
      }

      await show(false, const Size(1000, 700));
      final originalState = editorKey.currentState;
      await tester.enterText(find.byType(TextField), 'Keep this edit');
      for (var run = 0; run < 3; run++) {
        await show(true, const Size(240, 56));
        expect(editorKey.currentState, same(originalState));
        expect(find.bySemanticsLabel('Editor field'), findsNothing);
        expect(find.text('Stop flow'), findsOneWidget);
        expect(
          tester.getSize(find.byType(TextField, skipOffstage: false)).width,
          greaterThan(240),
        );
        await show(false, const Size(1000, 700));
        expect(editorKey.currentState, same(originalState));
        expect(find.text('Keep this edit'), findsOneWidget);
        expect(find.bySemanticsLabel('Editor field'), findsOneWidget);
      }
      semantics.dispose();
    },
  );
}

class _Editor extends StatefulWidget {
  const _Editor({super.key});
  @override
  State<_Editor> createState() => _EditorState();
}

class _EditorState extends State<_Editor> {
  @override
  Widget build(BuildContext context) => const Scaffold(
    body: Column(
      children: [
        TextField(decoration: InputDecoration(labelText: 'Editor field')),
        Row(
          children: [
            FlowTooltip(message: 'Connect success', child: Icon(Icons.add)),
            FlowTooltip(message: 'Connect failure', child: Icon(Icons.remove)),
          ],
        ),
      ],
    ),
  );
}
