import 'dart:math' as math;
import 'text_constraints.dart';

/// Arithmetic explicitly directed to Windows Calculator.
/// Keep the grammar narrow. Other requests stay in the observed model loop.
class CalculatorCommand {
  final List<String> keys;
  final num expected;
  CalculatorCommand._(this.keys, this.expected);

  static String? requestedMode(String goal) => RegExp(
    r'^(?:please )?(?:in (?:windows )?calculator (?:switch|change) to (?:the )?(scientific|standard) mode|switch (?:the )?calculator to (scientific|standard) mode)[.!]?$',
  ).firstMatch(goal.toLowerCase().trim())?.groups([1, 2]).whereType<String>().first;

  /// Evaluate amounts as integer ratios so that Windows keyboard input
  /// doesn't depend on a locale-specific decimal separator.
  static CalculatorCommand? quantity(String goal, {bool inCalculator = false}) {
    final lower = goal.toLowerCase().trim().replaceFirst(RegExp(r'[.!?]$'), '');
    final body = lower
        .replaceFirst(
          RegExp(r'^(?:please )?in (?:the )?(?:windows )?calculator '),
          '',
        )
        .replaceFirst(
          RegExp(r' (?:in|using|with) (?:the )?(?:windows )?calculator$'),
          '',
        );
    if (body == lower && !inCalculator) return null;
    final problem = body
        .replaceFirst(
          RegExp(r'^(?:work out|compute|calculate|find|what is) '),
          '',
        )
        .replaceFirst(
          RegExp(
            r' (?:then|and) leave (?:the )?(?:answer|result) on (?:the )?(?:display|screen)$',
          ),
          '',
        );
    final root = RegExp(
      r'^(?:the )?square root of (\d{1,7})$',
    ).firstMatch(problem);
    if (root != null) {
      final n = int.parse(root[1]!);
      return CalculatorCommand._([
        'esc',
        ...n.toString().split(''),
        'shift+2',
      ], math.sqrt(n));
    }
    final discount = RegExp(
      r'^(?:(?:the )?(?:final )?price after )?(?:an? )?(\d{1,3})\s*(?:percent|%) (discount|increase|markup) (?:on|of) (?:\$)?(\d{1,7})(?: dollars)?$',
    ).firstMatch(problem);
    if (discount != null) {
      final rate = int.parse(discount[1]!);
      if (rate > 100 && discount[2] == 'discount')
        throw StateError('Discount exceeds 100 percent.');
      final amount = int.parse(discount[3]!);
      final factor = 100 + (discount[2] == 'discount' ? -rate : rate);
      return _ratio(amount, factor, 100);
    }
    final duration = RegExp(
      r'^how many (seconds|minutes|hours) (?:are )?in ([a-z]+|\d{1,5})(?: and (?:a |one )?(half|quarter))? (hour|minute|day)s?$',
    ).firstMatch(problem);
    if (duration != null) {
      const units = {'day': 86400, 'hour': 3600, 'minute': 60, 'second': 1};
      final count = TextConstraints.number(duration[2]!);
      if (count == null) return null;
      final divisor = switch (duration[3]) {
        'half' => 2,
        'quarter' => 4,
        _ => 1,
      };
      final numerator = count * divisor + (divisor == 1 ? 0 : 1);
      return _ratio(
        numerator,
        units[duration[4]]!,
        divisor * units[duration[1]!.replaceFirst(RegExp(r's$'), '')]!,
      );
    }
    return null;
  }

  static CalculatorCommand _ratio(int amount, int factor, int divisor) {
    final gcd = factor.gcd(divisor);
    final scale = factor ~/ gcd;
    final denominator = divisor ~/ gcd;
    return CalculatorCommand._([
      'esc',
      ...amount.toString().split(''),
      'multiply',
      ...scale.toString().split(''),
      if (denominator != 1) ...['divide', ...denominator.toString().split('')],
      'enter',
    ], amount * scale / denominator);
  }

  static CalculatorCommand? parse(String goal) {
    final match = RegExp(
      r'^(?:please\s+)?(?:calculate|compute|evaluate|what is)\s+(\d{1,7})\s*(plus|minus|times|multiplied by|divided by|[+*/×÷x-])\s*(\d{1,7})\s+(?:in|using|with)\s+(?:the\s+)?(?:windows\s+)?calculator(?:\s+app)?[.?!]?$',
    ).firstMatch(goal.trim().toLowerCase());
    if (match == null) return null;
    final a = int.parse(match[1]!);
    final b = int.parse(match[3]!);
    final op = switch (match[2]) {
      '+' || 'plus' => 'add',
      '-' || 'minus' => 'subtract',
      '/' || '÷' || 'divided by' => 'divide',
      _ => 'multiply',
    };
    if (op == 'divide' && b == 0) return null;
    final answer = switch (op) {
      'add' => a + b,
      'subtract' => a - b,
      'divide' => a / b,
      _ => a * b,
    };
    return CalculatorCommand._([
      'esc',
      ...a.toString().split(''),
      op,
      ...b.toString().split(''),
      'enter',
    ], answer);
  }

  bool matchesDisplay(String label) {
    final value = label.replaceAll('−', '-').trim();
    final number = RegExp(
      r'(?:^|\s)(-?(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+)?)$',
    ).firstMatch(value);
    if (number == null) return false;
    final observed = num.tryParse(number[1]!.replaceAll(',', ''));
    return observed != null &&
        (observed - expected).abs() < math.max(1e-12, expected.abs() * 1e-15);
  }
}
