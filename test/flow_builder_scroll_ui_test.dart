import 'package:autonion_cross_device/features/desktop_automation/models/desktop_flow_models.dart';
import 'package:autonion_cross_device/features/desktop_automation/providers/flow_builder_provider.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/flow_execution_service.dart';
import 'package:autonion_cross_device/ui/screens/flow_builder_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _BuilderState extends ChangeNotifier implements FlowBuilderProvider {
  _BuilderState({DesktopFlowNode? selected})
    : node =
          selected ??
          DesktopFlowNode(
            id: 'scroll-test',
            nodeType: DesktopFlowNodeType.scroll,
            label: 'Scroll',
            scrollPath: const ScrollPath(
              startX: 100,
              startY: 100,
              endX: 100,
              endY: 900,
            ),
          );

  final DesktopFlowNode node;

  @override
  late final currentFlow = DesktopFlow.empty(
    'A long flow name that must fit beside the toolbar controls',
  )..nodes.add(node);

  @override
  DesktopFlowNode get selectedNode => node;
  @override
  String get selectedNodeId => node.id;
  @override
  String? get executingNodeId => null;
  @override
  String? get connectingFromNodeId => null;
  @override
  bool get isExecuting => false;
  bool dirty = true;
  bool closed = false;
  bool failSave = false;
  @override
  bool get isDirty => dirty;
  @override
  void closeBuilder() => closed = true;
  @override
  Future<void> saveFlow() async {
    if (failSave) throw StateError('test write failure');
    dirty = false;
  }

  @override
  List<FlowStepProgress> get progressLog => const [
    FlowStepProgress(
      flowId: 'test',
      status: 'failed',
      message: 'Distance could not be verified for the selected panel.',
      currentStep: 1,
      totalSteps: 1,
    ),
  ];
  @override
  FlowExecutionResult get lastResult => const FlowExecutionResult(
    success: false,
    stepsExecuted: 1,
    errorMessage:
        'A long failure message that must remain readable without overflowing the execution log header.',
    elapsed: Duration.zero,
  );

  @override
  void updateNode(DesktopFlowNode node) => notifyListeners();

  @override
  Future<ScrollPath?> selectScrollPoints({
    ScrollPath? initialPath,
    bool bindTarget = true,
  }) async => ScrollPath(
    startX: 100,
    startY: 100,
    endX: 100,
    endY: 1000,
    targetBinding: bindTarget
        ? {'hwnd': 123, 'processName': 'scroll-fixture.exe'}
        : null,
  );

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _showBuilder(WidgetTester tester, _BuilderState provider) async {
  await tester.pumpWidget(
    ChangeNotifierProvider<FlowBuilderProvider>.value(
      value: provider,
      child: const MaterialApp(home: Scaffold(body: FlowBuilderScreen())),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  for (final choice in ['Cancel', 'Discard', 'Save', 'Failed save']) {
    testWidgets('Back with unsaved changes: $choice', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 1100));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final state = _BuilderState()..failSave = choice == 'Failed save';
      await _showBuilder(tester, state);
      await tester.tap(find.byTooltip('Back to list'));
      await tester.pumpAndSettle();
      expect(find.text('Save changes?'), findsOneWidget);
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text(state.failSave ? 'Save' : choice),
        ),
      );
      await tester.pumpAndSettle();
      expect(state.closed, choice == 'Save' || choice == 'Discard');
      expect(state.dirty, choice != 'Save');
    });
  }

  testWidgets('Swipe gesture selector keeps the picked path', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 1100));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final state = _BuilderState(
      selected: DesktopFlowNode(
        nodeType: DesktopFlowNodeType.swipe,
        label: 'Swipe',
        swipeMode: 'touch',
        swipeStartX: 10,
        swipeStartY: 20,
        swipeEndX: 150,
        swipeEndY: 20,
      ),
    );
    await _showBuilder(tester, state);
    for (final pair in [
      ('Touch swipe', 'Trackpad-style scroll', 'wheel'),
      ('Trackpad-style scroll', 'Mouse drag', 'drag'),
      ('Mouse drag', 'Touch swipe', 'touch'),
    ]) {
      await tester.tap(find.text(pair.$1).last);
      await tester.pumpAndSettle();
      await tester.tap(find.text(pair.$2).last);
      await tester.pumpAndSettle();
      expect(state.node.swipeMode, pair.$3);
      expect(state.node.swipeEndX, 150);
    }
    for (final pair in [
      ('Auto', 'Browser Extension', 'browser'),
      ('Browser Extension', 'Desktop Native', 'native'),
      ('Desktop Native', 'Auto', 'auto'),
    ]) {
      await tester.tap(find.text(pair.$1).last);
      await tester.pumpAndSettle();
      await tester.tap(find.text(pair.$2).last);
      await tester.pumpAndSettle();
      expect(state.node.swipeExecution, pair.$3);
      expect(
        find.text('Pick browser DOM element'),
        pair.$3 == 'browser' ? findsOneWidget : findsNothing,
      );
      expect(state.node.swipeEndX, 150);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'portable and recorded-app scope can be switched without losing points',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final provider = _BuilderState();
      addTearDown(provider.dispose);
      await _showBuilder(tester, provider);
      await tester.tap(find.text('Advanced'));
      await tester.pumpAndSettle();
      final scope = find.byWidgetPredicate(
        (w) =>
            w is DropdownButtonFormField<String> &&
            w.decoration.labelText == 'Run scroll in',
      );
      expect(provider.node.scrollTargetScope, 'screen');
      final original = provider.node.scrollPath;
      await tester.ensureVisible(scope);
      await tester.tap(scope);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Recorded window').last);
      await tester.pumpAndSettle();
      expect(provider.node.scrollTargetScope, 'recordedApp');
      await tester.tap(scope);
      await tester.pumpAndSettle();
      await tester.tap(find.text('App under the marked point').last);
      await tester.pumpAndSettle();
      expect(provider.node.scrollTargetScope, 'screen');
      expect(provider.node.scrollPath, same(original));
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('wheel scroll can opt into a fixed distance', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1280, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final provider = _BuilderState();
    addTearDown(provider.dispose);
    await _showBuilder(tester, provider);
    expect(provider.node.scrollMode, 'wheel');
    expect(find.text('Amount (1–20 wheel notches)'), findsOneWidget);

    final amount = find.byWidgetPredicate(
      (widget) =>
          widget is DropdownButtonFormField<String> &&
          widget.decoration.labelText == 'Scroll amount',
    );
    await tester.ensureVisible(amount);
    await tester.tap(amount);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Approximate distance').last);
    await tester.pumpAndSettle();

    expect(provider.node.scrollMode, 'distance');
    expect(find.text('Approx. screen distance (px)'), findsOneWidget);
    expect(find.text('Amount (1–20 wheel notches)'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('repicking points preserves the selected amount mode', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const windowChannel = MethodChannel('window_manager');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      windowChannel,
      (_) async => null,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        windowChannel,
        null,
      ),
    );
    final provider = _BuilderState();
    provider.node.scrollTargetScope = 'recordedApp';
    addTearDown(provider.dispose);
    await _showBuilder(tester, provider);
    await tester.ensureVisible(find.text('Adjust scroll point and direction'));
    await tester.tap(find.text('Adjust scroll point and direction'));
    await tester.pumpAndSettle();
    expect(provider.node.scrollMode, 'wheel');
    expect(provider.node.scrollPath!.distance, 900);
    await tester.tap(find.text('Advanced'));
    await tester.pumpAndSettle();
    expect(find.text('Recorded window: scroll-fixture.exe'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('custom amount overrides arrow and can be reset to its length', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1280, 1400));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final provider = _BuilderState();
    provider.node.scrollMode = 'distance';
    provider.node.scrollDistance = 17;
    addTearDown(provider.dispose);
    await _showBuilder(tester, provider);
    expect(provider.node.effectiveScrollDistance, 800);

    await tester.tap(find.text('Advanced'));
    await tester.pumpAndSettle();

    final source = find.byWidgetPredicate(
      (widget) =>
          widget is DropdownButtonFormField<String> &&
          widget.decoration.labelText == 'Distance source',
    );
    await tester.ensureVisible(source);
    await tester.tap(source);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Enter a distance').last);
    await tester.pumpAndSettle();
    expect(provider.node.scrollDistance, 800);

    final distance = find.widgetWithText(
      TextFormField,
      'Approx. screen distance (px)',
    );
    await tester.ensureVisible(distance);
    await tester.enterText(distance, '1250');
    await tester.pumpAndSettle();
    expect(provider.node.effectiveScrollDistance, 1250);

    final restored = DesktopFlowNode.fromJson(
      provider.node.toJson(),
    ).copyWith();
    expect(restored.scrollDistanceSource, 'custom');
    expect(restored.effectiveScrollDistance, 1250);
    expect(restored.scrollPath!.distance, 800);

    await tester.tap(source);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Use marker length (800 px)').last);
    await tester.pumpAndSettle();
    expect(provider.node.effectiveScrollDistance, 800);
    expect(distance, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'invalid scroll amounts are visible instead of silently defaulted',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final provider = _BuilderState();
      addTearDown(provider.dispose);
      await _showBuilder(tester, provider);
      final count = find.widgetWithText(
        TextFormField,
        'Amount (1–20 wheel notches)',
      );
      await tester.ensureVisible(count);
      await tester.enterText(count, '21');
      await tester.pumpAndSettle();
      expect(find.text('Enter a whole number from 1 to 20.'), findsOneWidget);

      provider.node.scrollMode = 'distance';
      provider.node.scrollDistanceSource = 'custom';
      provider.updateNode(provider.node);
      await tester.pumpAndSettle();
      final distance = find.widgetWithText(
        TextFormField,
        'Approx. screen distance (px)',
      );
      await tester.ensureVisible(distance);
      await tester.enterText(distance, '100001');
      await tester.pumpAndSettle();
      expect(
        find.text('Enter a distance from 1 to 100000 pixels.'),
        findsOneWidget,
      );
      await tester.enterText(distance, '');
      await tester.pumpAndSettle();
      expect(provider.node.effectiveScrollDistance, 0);
      expect(
        find.text('Enter a distance from 1 to 100000 pixels.'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('narrow and short windows keep settings and logs in bounds', (
    tester,
  ) async {
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final provider = _BuilderState();
    addTearDown(provider.dispose);
    await _showBuilder(tester, provider);
    for (final size in [
      const Size(153, 160),
      const Size(800, 320),
      const Size(1100, 700),
    ]) {
      await tester.binding.setSurfaceSize(size);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '$size');
    }
  });

  testWidgets(
    'browser amount names distinguish CSS distance from native notches',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final provider = _BuilderState();
      provider.node.target = UITargetSelector(mode: UITargetMode.browserDom);
      addTearDown(provider.dispose);
      await _showBuilder(tester, provider);
      expect(find.text('Amount (1–20 steps)'), findsOneWidget);
      expect(find.text('Amount (1–20 wheel notches)'), findsNothing);
      provider.node.scrollMode = 'distance';
      provider.updateNode(provider.node);
      await tester.pumpAndSettle();
      expect(find.text('Distance (CSS px)'), findsOneWidget);
      expect(find.text('Distance source'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
