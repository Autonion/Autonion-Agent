/// Small, locally checkable constraints on AI-generated text.
class TextConstraints {
  static const counts = [
    'zero',
    'one',
    'two',
    'three',
    'four',
    'five',
    'six',
    'seven',
    'eight',
    'nine',
    'ten',
    'eleven',
    'twelve',
    'thirteen',
    'fourteen',
    'fifteen',
    'sixteen',
    'seventeen',
    'eighteen',
    'nineteen',
    'twenty',
  ];

  static int? number(String token) {
    final value = counts.indexOf(token.toLowerCase());
    return value < 0 ? int.tryParse(token) : value;
  }

  static final _word = RegExp(
    r"[\p{L}\p{N}]+(?:['’-][\p{L}\p{N}]+)*",
    unicode: true,
  );
  final int? count;
  final String? excluded;
  const TextConstraints(this.count, this.excluded);

  factory TextConstraints.parse(String goal) {
    final lower = goal.toLowerCase();
    final required = RegExp(
      r'\bexactly ([a-z]+|\d+) words?\b',
    ).firstMatch(lower);
    final excluded = RegExp(
      r"""\b(?:without (?:using )?|exclude |excluding |avoid )(?:the )?(?:word|term) ["'“]?([\p{L}\p{N}’'-]+)""",
      unicode: true,
    ).firstMatch(lower);
    return TextConstraints(
      required == null ? null : number(required[1]!),
      excluded?[1]?.replaceFirst(RegExp(r"['’]$"), ''),
    );
  }

  String? violation(String value) {
    final words = _word
        .allMatches(value.toLowerCase())
        .map((m) => m[0]!)
        .toList();
    if (count != null && words.length != count) {
      return 'Expected exactly $count words, received ' +
          words.length.toString() +
          '.';
    }
    if (excluded != null && words.contains(excluded)) {
      return 'The text contains the excluded word "$excluded".';
    }
    return null;
  }

  /// Output format belongs to the conversion, not a second independent edit.
  static String? clockTime(String body) {
    final match = RegExp(
      r'^convert (\d{1,2}):?(\d{2})(?: hours)?(?: from (?:a )?24[- ]hour (?:time|clock))? (?:to|into) (?:a )?12[- ]hour (?:time|clock)(?: and (?:write|type) (?:only )?the time)?(?: (?:including|with) am (?:or|/) ?pm)?$',
    ).firstMatch(body);
    if (match == null) return null;
    final hour = int.parse(match[1]!);
    if (hour > 23 || int.parse(match[2]!) > 59)
      throw StateError('Invalid 24-hour time.');
    return ((hour + 11) % 12 + 1).toString() +
        ':' +
        match[2]! +
        (hour < 12 ? ' AM' : ' PM');
  }
}
