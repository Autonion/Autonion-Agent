import 'dart:async';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:autonion_cross_device/core/services/logging_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/models/desktop_flow_models.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/accessibility_tree_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/flow_execution_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/secure_credential_service.dart';
import 'flow_builder_execution_test.dart'
    show RecordingInput, RecordingBridge, node, edge;

import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'package:autonion_cross_device/features/desktop_automation/services/flow_storage_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/unlock_admin_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/unlock_service_pipe.dart';
import 'package:autonion_cross_device/features/desktop_automation/providers/flow_builder_provider.dart';

class EmptyScreen extends RecordingBridge {
  EmptyScreen(super.log);
  @override
  Future<dynamic> sendCommand(
    String action, [
    Map<String, dynamic>? payload,
  ]) async {
    if (action != 'get_screen_state') throw StateError(action);
    return <String, dynamic>{'elements': []};
  }
}

class PausedStorage extends FlowStorageService {
  PausedStorage({required super.root, required super.log});
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  Future<void> saveFlow(DesktopFlow flow) async {
    if (!entered.isCompleted) {
      entered.complete();
      await release.future;
    }
    await super.saveFlow(flow);
  }
}

DesktopFlowNode keyNode(String id) =>
    node(DesktopFlowNodeType.keyboard, id)
      ..keyboardConfig = KeyboardNodeConfig(keys: [id]);
DesktopFlow graph(List<DesktopFlowNode> actions, List<DesktopFlowEdge> edges) =>
    DesktopFlow(
      name: 'Regression',
      nodes: [node(DesktopFlowNodeType.start, 's'), ...actions],
      edges: [edge('s', actions.first.id), ...edges],
    );
DesktopFlowNode condition(bool value) =>
    node(DesktopFlowNodeType.conditional, 'if')
      ..target = UITargetSelector.fromStableId('absent-autonion-fixture')
      ..conditionOperator = value ? 'element_missing' : 'element_exists';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final log = LoggingService();
  late FlowExecutionService engine;
  late RecordingInput input;
  late FlowBuilderProvider provider;
  late Directory temp;
  late SecureCredentialService vault;
  late PausedStorage storage;
  List<String> keys() => input.actions.map((a) => a.keys!.single).toList();
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('flow_regression_');
    storage = PausedStorage(root: temp, log: log);
    FlutterSecureStorage.setMockInitialValues({});
    vault = SecureCredentialService(log: log, flows: storage);
    final bridge = EmptyScreen(log);
    final a11y = AccessibilityTreeService(log: log, bridge: bridge);
    final pipe = UnlockServicePipe(log: log);
    input = RecordingInput(bridge);
    engine = FlowExecutionService(
      input: input,
      bridge: bridge,
      log: log,
      a11y: a11y,
      credentials: vault,
    );
    provider = FlowBuilderProvider(
      storage: storage,
      execution: engine,
      a11y: a11y,
      bridge: bridge,
      log: log,
      credentials: vault,
      pipe: pipe,
      adminService: UnlockAdminService(pipe: pipe, log: log),
    );
  });
  tearDown(() async {
    provider.dispose();
    engine.dispose();
    await temp.delete(recursive: true);
  });
  test('only Failure ends a successful path', () async {
    final r = await engine.executeFlow(
      graph([keyNode('a'), keyNode('x')], [edge('a', 'x', 'failure')]),
    );
    expect(r.success, true);
    expect(keys(), ['a']);
  });
  for (final result in [true, false]) {
    test('missing $result never follows opposite branch', () async {
      final r = await engine.executeFlow(
        graph(
          [condition(result), keyNode('x')],
          [edge('if', 'x', (!result).toString())],
        ),
      );
      expect(r.errorMessage, contains('no $result branch'));
      expect(keys(), isEmpty);
    });
    test('legacy conditional $result', () async {
      final r = await engine.executeFlow(
        graph(
          [condition(result), keyNode('a'), keyNode('b')],
          [edge('if', 'a'), edge('if', 'b')],
        ),
      );
      expect(r.success, true);
      expect(keys(), [result ? 'a' : 'b']);
    });
  }
  test('conditional with no outputs fails', () async {
    expect(
      (await engine.executeFlow(graph([condition(true)], []))).success,
      false,
    );
  });
  for (final bodyLabel in ['body', 'success', null]) {
    test(
      'Repeat $bodyLabel follows full chain, ignores Failure and exits once',
      () async {
        final r = await engine.executeFlow(
          graph(
            [
              node(DesktopFlowNodeType.repeat, 'loop')..repeatCount = 3,
              keyNode('a'),
              keyNode('b'),
              keyNode('c'),
              keyNode('x'),
            ],
            [
              edge('loop', 'x', 'failure'),
              edge('loop', 'c', 'done'),
              edge('loop', 'a', bodyLabel),
              edge('a', 'b'),
              edge('b', 'loop'),
            ],
          ),
        );
        expect(r.success, true, reason: r.errorMessage);
        expect(keys(), ['a', 'b', 'a', 'b', 'a', 'b', 'c']);
      },
    );
  }
  test('Repeat catches body failure only once', () async {
    final r = await engine.executeFlow(
      graph(
        [
          node(DesktopFlowNodeType.repeat, 'loop')..repeatCount = 3,
          node(DesktopFlowNodeType.keyboard, 'bad'),
          keyNode('c'),
          keyNode('x'),
        ],
        [
          edge('loop', 'bad', 'body'),
          edge('loop', 'c', 'done'),
          edge('loop', 'x', 'failure'),
        ],
      ),
    );
    expect(r.success, true);
    expect(keys(), ['x']);
  });
  test('Repeat handles nested conditions and repeats', () async {
    final r = await engine.executeFlow(
      graph(
        [
          node(DesktopFlowNodeType.repeat, 'r')..repeatCount = 2,
          node(DesktopFlowNodeType.repeat, 'nested')..repeatCount = 2,
          condition(true),
          keyNode('a'),
          keyNode('b'),
        ],
        [
          edge('r', 'nested', 'body'),
          edge('nested', 'if', 'body'),
          edge('if', 'a', 'true'),
          edge('if', 'nested', 'false'),
          edge('nested', 'b', 'done'),
        ],
      ),
    );
    expect(r.success, true);
    expect(keys(), ['a', 'a', 'b', 'a', 'a', 'b']);
  });
  for (final mode in ['focus', 'type', 'double']) {
    test('Stop during $mode prevents next input and failure action', () async {
      final action =
          node(
              mode == 'double'
                  ? DesktopFlowNodeType.doubleClick
                  : DesktopFlowNodeType.typeText,
              'action',
              text: 'fixture',
            )
            ..autoDetectInput = false
            ..postAction = 'enter';
      if (mode != 'type') action.target = UITargetSelector.coordinate(20, 20);
      input.onExecute = () async {
        if (input.actions.length == 1) {
          Timer(const Duration(milliseconds: 10), engine.stopFlow);
        }
      };
      final r = await engine.executeFlow(
        graph([action, keyNode('x')], [edge('action', 'x', 'failure')]),
      );
      expect(r.errorMessage, 'Stopped by user');
      expect(input.actions, hasLength(1));
    });
  }
  test(
    'copies and imported unlock nodes have independent keys and PNG assets',
    () async {
      storage.release.complete();
      final png = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAMAAAADCAIAAADZSiLoAAAAG0lEQVQIHWNkYmRgBgNGbi5OZjBgFBEWYgYDAAdxAJTQaRgKAAAAAElFTkSuQmCC',
      );
      final file = File('${temp.path}/asset.png');
      await file.writeAsBytes(png);
      final original = graph(
        [
          node(DesktopFlowNodeType.visualTrigger, 'v')
            ..templateImagePath = file.path,
          node(DesktopFlowNodeType.unlock, 'u')..hasUnlockPassword = true,
        ],
        [edge('v', 'u', 'success')],
      );
      await storage.saveFlow(original);
      await vault.saveUnlockPassword('u', 'fixture-only', flowId: original.id);
      final copy = await storage.duplicateFlow(original.id);
      final out = File('${temp.path}/out.json');
      expect(await storage.exportFlowToFile(original.id, out.path), true);
      final json = await out.readAsString();
      expect(json, isNot(contains('fixture-only')));
      expect(json, isNot(contains('templateImagePath')));
      await file.delete();
      final imported = await storage.importFlowFromFile(out.path);
      for (final flow in [copy!, imported!]) {
        final unlock = flow.nodes.last;
        expect(unlock.hasUnlockPassword, false);
        expect(unlock.id, isNot('u'));
        expect(flow.edges.last.toNodeId, unlock.id);
        expect(await File(flow.nodes[1].templateImagePath!).readAsBytes(), png);
        expect(
          await vault.getUnlockPassword(unlock.id, flowId: flow.id),
          isNull,
        );
        await vault.saveUnlockPassword(unlock.id, 'other', flowId: flow.id);
        await vault.deleteUnlockPassword(unlock.id, flowId: flow.id);
        expect(
          await vault.getUnlockPassword('u', flowId: original.id),
          'fixture-only',
        );
      }
    },
  );
  test('shared legacy keys are never handed to copies', () async {
    storage.release.complete();
    FlutterSecureStorage.setMockInitialValues({'flow_unlock_u': 'legacy'});
    final a = graph([node(DesktopFlowNodeType.unlock, 'u')], []);
    final b = graph([node(DesktopFlowNodeType.unlock, 'u')], []);
    await storage.saveFlow(a);
    await storage.saveFlow(b);
    expect(await vault.getUnlockPassword('u', flowId: b.id), isNull);
    await storage.deleteFlow(a.id);
    expect(await vault.getUnlockPassword('u', flowId: b.id), isNull);
    await storage.saveFlow(a);
    await vault.saveUnlockPassword('u', 'A', flowId: a.id);
    await vault.saveUnlockPassword('u', 'B', flowId: b.id);
    await vault.deleteUnlockPassword('u', flowId: b.id);
    expect(await vault.getUnlockPassword('u', flowId: a.id), 'A');
  });
  test('unique legacy unlock migrates once', () async {
    storage.release.complete();
    FlutterSecureStorage.setMockInitialValues({'flow_unlock_u': 'legacy'});
    final a = graph([node(DesktopFlowNodeType.unlock, 'u')], []);
    await storage.saveFlow(a);
    expect(await vault.getUnlockPassword('u', flowId: a.id), 'legacy');
    expect(
      await const FlutterSecureStorage().read(key: 'flow_unlock_u'),
      isNull,
    );
  });
  test('save captures snapshot and later edit stays dirty', () async {
    provider.newFlow('before');
    final id = provider.currentFlow!.id;
    final first = provider.saveFlow();
    await storage.entered.future;
    provider.updateFlowName('after');
    storage.release.complete();
    await first;
    expect(provider.isDirty, true);
    expect((await storage.loadFlow(id))!.name, 'before');
    await provider.saveFlow();
    expect(provider.isDirty, false);
    expect((await storage.loadFlow(id))!.name, 'after');
  });
  test('save queue preserves order when switching drafts', () async {
    provider.newFlow('one');
    final id = provider.currentFlow!.id;
    final first = provider.saveFlow();
    await storage.entered.future;
    provider.updateFlowName('two');
    final second = provider.saveFlow();
    provider.newFlow('other');
    storage.release.complete();
    await Future.wait([first, second]);
    expect((await storage.loadFlow(id))!.name, 'two');
    expect(provider.isDirty, true);
  });
}
