import 'package:flutter_test/flutter_test.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/document_step.dart';
import 'package:autonion_cross_device/features/desktop_automation/services/task_decomposer_service.dart';

void main() {
  test('explicit separators override model line boundaries', () {
    expect(
      DocumentStep.formatContent(
        'write the counts as digits separated by spaces',
        ['11', '24', '99'],
      ),
      '11 24 99',
    );
    expect(
      DocumentStep.formatContent('space-separated labels', ['p  q\nr']),
      'p q r',
    );
    expect(
      DocumentStep.formatContent('list the items on separate lines', [
        'one, two',
      ]),
      'one\ntwo',
    );
    expect(
      () =>
          DocumentStep.formatContent('as digits separated by spaces', ['six']),
      throwsStateError,
    );
  });
  Map<String, dynamic> state(String text, int start, [int? end]) => {
    'text': text,
    'start': start,
    'end': end ?? start,
    'window': 9,
    'editor': 11,
  };
  DocumentStep step(String body) => DocumentStep.parse(body, inNotepad: true)!;
  test('mixed connectors split at actions, preserving quoted content', () {
    const input =
        'open Notepad and type "red then blue" then select all then replace the selection with the same words in uppercase';
    expect(TaskDecomposerService().decompose(input).map((s) => s.description), [
      'open Notepad',
      'type "red then blue"',
      'select all',
      'replace the selection with the same words in uppercase',
    ]);
  });
  test(
    'resolve a verified result only when available and never inside quotes',
    () {
      expect(
        DocumentStep.parse('type the answer as digits', inNotepad: true),
        isNull,
      );
      expect(
        DocumentStep.parse(
          'write only the answer as digits',
          inNotepad: true,
          answer: '-32',
        )!.value,
        '-32',
      );
      expect(
        DocumentStep.parse(
          'type "the answer"',
          inNotepad: true,
          answer: '42',
        )!.value,
        'the answer',
      );
    },
  );
  test(
    'named and relative replacements preserve punctuation and unrelated text',
    () {
      final s = state('cat, dog! fox', 0);
      for (final cmd in [
        'change only the middle word to bird',
        'change dog to bird without changing the other words',
      ]) {
        expect(step(cmd).plan(s).expected, 'cat, bird! fox');
      }
      expect(
        () => step('change dog to bird').plan(state('dog dog', 0)),
        throwsStateError,
      );
      expect(
        () => step('change the middle word to bird').plan(state('cat dog', 0)),
        throwsStateError,
      );
    },
  );
  test('selection and caret require fresh evidence in the same control', () {
    const text = 'aa\ncc';
    final s = state(text, 0);
    final plan = step('select the last line').plan(s);
    expect(plan.verified(s, state(text, 3, 5)), isTrue);
    expect(plan.verified(s, state(text, 0, 5)), isFalse);
    expect(plan.verified(s, {...state(text, 3, 5), 'editor': 42}), isFalse);
    final home = step('move the cursor to the beginning').plan(state(text, 5));
    expect(home.verified(s, state(text, 0)), isTrue);
    expect(home.verified(s, state(text, 1)), isFalse);
    expect(home.verified(s, state(text, 0, 3)), isFalse);
  });
  test('transforms only the selection and verifies the entire document', () {
    final s = state('sun moon', 4, 8);
    final plan = step(
      'replace the selection with the same words in uppercase',
    ).plan(s);
    expect(plan.expected, 'sun MOON');
    expect(plan.verified(s, state('sun MOON', 8)), isTrue);
    expect(plan.verified(s, state('SUN MOON', 8)), isFalse);
    expect(plan.verified(s, state('', 0)), isFalse);
    expect(step('press enter').plan(state('left', 4)).expected, 'left\n');
  });
  test('free composition is restricted to a Notepad target', () {
    expect(DocumentStep.parse('write a short list', inNotepad: false), isNull);
    expect(
      DocumentStep.parse(
        'in Notepad write a short list',
        inNotepad: false,
      )!.operation,
      'compose',
    );
    expect(
      DocumentStep.parse('write something in Word', inNotepad: true),
      isNull,
    );
    expect(
      DocumentStep.parse('write hello then click save', inNotepad: true),
      isNull,
    );
  });
}
