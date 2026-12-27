import 'package:autonion_cross_device/core/di/service_locator.dart';
import 'package:autonion_cross_device/core/services/logging_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/providers/desktop_automation_provider.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/desktop_agent_service.dart';
import 'package:autonion_cross_device/ui/screens/automation_screen.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'agent_execution_test.dart'
    show TestAiProvider, ScriptedAi, TestObservation, TestInput;
import 'prompt_coordinator_test.dart' show ReadyBridge;

void main() {
  testWidgets(
    'Automation reports verified completion after a multi-step prompt',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final log = LoggingService();
      final bridge = ReadyBridge();
      final input = TestInput(bridge);
      final ai = ScriptedAi([
        '{"action":{"type":"type","text":"hello"}}',
        '{"action":{"type":"done"}}',
        '{"achieved":true,"evidence":"Editor shows hello"}',
      ]);
      getIt.registerSingleton<DesktopAutomationProvider>(
        DesktopAutomationProvider(
          log: log,
          bridge: bridge,
          agent: DesktopAgentService(
            log: log,
            aiProvider: TestAiProvider(ai),
            a11y: TestObservation(bridge),
            input: input,
          ),
        ),
      );
      addTearDown(() => getIt.reset());
      await tester.binding.setSurfaceSize(const Size(1100, 750));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: AutomationScreen())),
      );
      await tester.pumpAndSettle();
      expect(find.text('Idle'), findsOneWidget);
      await tester.enterText(
        find.byType(TextField),
        'open Notepad and type hello',
      );
      await tester.tap(find.text('Run Task'));
      await tester.pump();
      expect(find.text('Stop Agent'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(input.opened, ['Notepad']);
      expect(input.dispatched, 1);
      expect(find.text('Completed'), findsOneWidget);
    },
  );
}
