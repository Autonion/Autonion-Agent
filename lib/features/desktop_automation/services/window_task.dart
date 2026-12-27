import 'text_constraints.dart';

/// Operations with native controls and independent evidence of the result.
class WindowTask {
  final String kind;
  final Map<String, dynamic> arguments;
  const WindowTask(this.kind, this.arguments);

  static WindowTask? parse(String goal) {
    final text = goal
        .trim()
        .toLowerCase()
        .replaceFirst(RegExp(r'^please '), '')
        .replaceFirst(RegExp(r'[.!]$'), '');
    if (RegExp(
      r'^in (?:windows )?file explorer (?:navigate|go|switch) to (?:this pc|my computer)$',
    ).hasMatch(text)) {
      return const WindowTask('explorer_location', {'operation': 'computer'});
    }
    final clue = RegExp(
      r'^(?:in (?:windows )?file explorer )?select (?:the )?file named after (.+?) in (?:this|the current) folder(?: without opening it)?$',
    ).firstMatch(text);
    if (clue != null) return WindowTask('select_files', {'clue': clue[1]});
    final files = RegExp(
      r'^(?:in (?:windows )?file explorer )?select (?:the )?(?:(all|\w+) )?files (?:whose names |that )?(?:begin|start)(?:ning|ing)? with ([a-z0-9]+)(?: in (?:this|the current) folder)?(?: without opening (?:them|any files))?$',
    ).firstMatch(text);
    if (files != null) {
      final count = files[1];
      final expected = count == null || count == 'all'
          ? null
          : TextConstraints.number(count);
      if (count != null &&
          count != 'all' &&
          (expected == null || expected < 1 || expected > 100))
        return null;
      return WindowTask('select_files', {
        'prefix': files[2],
        if (expected != null) 'count': expected,
      });
    }
    final drawing = RegExp(
      r'^in (?:ms |microsoft )?paint draw (?:a |an )?(?:(large|small|medium) )?(blue|green|red|black|orange|purple) rectangle (?:in the (?:middle|center) of|centered on) (?:the |a )?blank canvas$',
    ).firstMatch(text);
    if (drawing != null)
      return WindowTask('paint_rectangle', {
        'size': drawing[1] ?? 'medium',
        'color': drawing[2],
      });
    return null;
  }
}
