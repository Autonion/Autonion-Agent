import 'package:flutter_test/flutter_test.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/document_step.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/task_decomposer_service.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/text_constraints.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/calculator_command.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/window_task.dart';

void main() {
  final splitter = TaskDecomposerService();
  DocumentStep? document(String goal) =>
      DocumentStep.parse(goal, inNotepad: true);
  test('compound requests keep expressions and translation inputs together', () {
    expect(
      splitter.decompose(
        'in calculator work out the cost of 12 items then switch to notepad then write the answer',
      ),
      hasLength(3),
    );
    final parts = splitter.decompose(
      'in notepad translate Hello and Thanks into Spanish on separate lines then select the last line',
    );
    expect(parts, hasLength(2));
    expect(document(parts.first.description)!.operation, 'compose');
    expect(document(parts.last.description)!.operation, 'selectLine');
  });
  test(
    'validates exact word count and excluded terms independent of layout',
    () {
      for (final suffix in [
        'without using the word light',
        'but exclude the term light',
      ]) {
        final s = 'write exactly three words about stars $suffix';
        expect(document(s)!.operation, 'compose');
        final limits = TextConstraints.parse(s);
        expect(limits.violation('Stars shine brightly.'), isNull);
        expect(limits.violation('Stars emit LIGHT!'), isNotNull);
        expect(limits.violation('One two\nthree four\nfive six'), isNotNull);
        expect(limits.violation('Starlight shines brightly.'), isNull);
      }
    },
  );
  test('selects an ordinal occurrence without changing other words', () {
    final state = {'text': 'cat, CAT catapult cat', 'start': 0, 'end': 0};
    expect(
      document('change only the second cat to dog')!.plan(state).expected,
      'cat, dog catapult cat',
    );
    expect(
      document(
        'replace the last occurrence of cat with dog',
      )!.plan(state).expected,
      'cat, CAT catapult dog',
    );
    expect(
      () => document('change the fourth cat to dog')!.plan(state),
      throwsStateError,
    );
    expect(() => document('change cat to dog')!.plan(state), throwsStateError);
  });
  test('clock conversion and its output instruction form one step', () {
    for (final entry in {
      '0000': '12:00 AM',
      '12:45': '12:45 PM',
      '2359': '11:59 PM',
    }.entries) {
      final s =
          'in notepad convert ' +
          entry.key +
          ' hours to 12 hour time and write only the time including AM or PM';
      final step = splitter.decompose(s).single;
      expect(document(step.description)!.value, entry.value);
    }
    expect(
      () => document('convert 2561 hours to 12 hour time'),
      throwsStateError,
    );
  });
  test(
    'uses calculator operations rather than entering a precomputed answer',
    () {
      CalculatorCommand? parse(String s) =>
          CalculatorCommand.quantity('in calculator work out ' + s);
      final price = parse(
        'the price after a 25 percent discount on 90 dollars',
      )!;
      expect(price.matchesDisplay('Display is 67.5'), isTrue);
      expect(price.keys, containsAllInOrder(['multiply', 'divide']));
      expect(
        parse('how many minutes are in three and a half hours')!.expected,
        210,
      );
      expect(parse('how many seconds are in 4 minutes')!.expected, 240);
      expect(parse('the square root of 625')!.expected, 25);
      expect(parse('the square root of 25 then switch to paint'), isNull);
      expect(
        CalculatorCommand.quantity('calculate the square root of 16'),
        isNull,
      );
      expect(
        CalculatorCommand.requestedMode(
          'in calculator switch to scientific mode',
        ),
        'scientific',
      );
    },
  );
  test('restricts targeted operations to supported instructions', () {
    expect(
      WindowTask.parse('in file explorer go to This PC')!.kind,
      'explorer_location',
    );
    expect(
      WindowTask.parse('in file explorer go to This PC and delete'),
      isNull,
    );
    expect(
      WindowTask.parse(
        'select the file named after the capital of Spain in this folder without opening it',
      )!.arguments,
      {'clue': 'the capital of spain'},
    );
    expect(
      WindowTask.parse(
        'in paint draw a small red rectangle in the center of the blank canvas',
      )!.arguments,
      {'color': 'red', 'size': 'small'},
    );
    expect(
      WindowTask.parse('in paint draw a red rectangle on my photo'),
      isNull,
    );
    expect(
      WindowTask.parse(
        'select the three files whose names begin with ab without opening them',
      )!.arguments,
      {'prefix': 'ab', 'count': 3},
    );
    expect(
      WindowTask.parse('select files whose names start with zz and open them'),
      isNull,
    );
  });
}
