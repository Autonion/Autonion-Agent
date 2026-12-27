/// Basic binary expressions explicitly directed to Windows Calculator.
/// Keep the grammar narrow. Other requests stay in the observed model loop.
class CalculatorCommand {
  final List<String> keys;
  final num expected;
  CalculatorCommand._(this.keys, this.expected);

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
    return observed != null && (observed - expected).abs() < 1e-12;
  }
}
