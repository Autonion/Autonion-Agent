import 'dart:convert';

import 'package:autonion_cross_device/features/desktop_automation/models/desktop_flow_models.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('new scrolls are portable; legacy bound scrolls retain their scope', () {
    final node = DesktopFlowNode(
      nodeType: DesktopFlowNodeType.scroll,
      label: 'Scroll',
    );
    expect(node.scrollTargetScope, 'screen');
    final legacy = node.toJson()..remove('scrollTargetScope');
    expect(DesktopFlowNode.fromJson(legacy).scrollTargetScope, 'screen');
    legacy['scrollPath'] = {
      'startX': 10,
      'startY': 20,
      'endX': 10,
      'endY': 200,
      'targetBinding': {'hwnd': 123},
    };
    final bound = DesktopFlowNode.fromJson(legacy);
    expect(bound.scrollTargetScope, 'recordedApp');
    bound.scrollTargetScope = 'screen';
    final saved = DesktopFlowNode.fromJson(bound.copyWith().toJson());
    expect(saved.scrollTargetScope, 'screen');
    expect(saved.scrollPath!.targetBinding, {'hwnd': 123});
  });
  const path = ScrollPath(
    startX: -700,
    startY: 50,
    endX: -700,
    endY: 950,
    targetBinding: {
      'hwnd': 123,
      'processId': 456,
      'processName': 'fixture.exe',
      'windowClass': 'FixturePanel',
      'windowRect': {'left': -900, 'top': 0, 'right': 0, 'bottom': 1000},
      'point': {'xRatio': 0.2, 'yRatio': 0.5},
      'panel': {'automationId': 'content'},
    },
  );

  test('legacy saved arrow ignores stale distance fallback', () {
    final json = DesktopFlowNode(
      nodeType: DesktopFlowNodeType.scroll,
      label: 'Scroll',
      scrollMode: 'distance',
      scrollPath: path,
      scrollDistance: 500,
    ).toJson()..remove('scrollDistanceSource');
    final restored = DesktopFlowNode.fromJson(json).copyWith();
    expect(restored.scrollDistanceSource, 'arrow');
    expect(restored.effectiveScrollDistance, 900);
    expect(restored.configSummary, contains('≈900px'));
  });

  test('manual override survives copy and save with bound target intact', () {
    final node = DesktopFlowNode(
      nodeType: DesktopFlowNodeType.scroll,
      label: 'Scroll',
      scrollMode: 'distance',
      scrollPath: path,
      scrollDistance: 1400,
      scrollDistanceSource: 'custom',
    );
    final restored = DesktopFlowNode.fromJson(
      jsonDecode(jsonEncode(node.toJson())) as Map<String, dynamic>,
    ).copyWith();
    restored.scrollPath = restored.scrollPath!.reversed;
    expect(restored.effectiveScrollDistance, 1400);
    expect(restored.scrollPath!.direction, 'up');
    expect(restored.scrollPath!.targetBinding, path.targetBinding);
    expect(restored.configSummary, contains('≈1400px · Custom'));
    restored.scrollDistanceSource = 'arrow';
    expect(restored.effectiveScrollDistance, 900);
  });

  test('browser CSS distance never inherits a stale native arrow length', () {
    final node = DesktopFlowNode(
      nodeType: DesktopFlowNodeType.scroll,
      label: 'Browser Scroll',
      scrollMode: 'distance',
      scrollPath: path,
      scrollDistance: 1350,
      target: UITargetSelector(mode: UITargetMode.browserDom),
    );
    expect(node.effectiveScrollDistance, 1350);
    expect(node.configSummary, 'down 1350px');
  });

  test('unbound legacy points remain readable and reversible', () {
    final legacy = path.toJson()..remove('targetBinding');
    final restored = ScrollPath.fromJson(legacy);
    expect(restored.targetBinding, isNull);
    expect(restored.reversed.reversed.toJson(), legacy);
  });
}
