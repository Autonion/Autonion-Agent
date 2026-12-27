import 'editor_command.dart';
import 'text_constraints.dart';

/// One operation on a verified, short Notepad document. Offsets use LF
/// newlines and UTF-16, like Dart strings and the Windows worker.
class DocumentStep {
  final String operation;
  final String value;
  final String? target;
  const DocumentStep(this.operation, [this.value = '', this.target]);

  /// The model supplies the content. Enforce explicit layout instructions
  /// independently, even when the provider returns one item per array entry.
  static String formatContent(String goal, List<String> lines) {
    final instruction = goal.toLowerCase();
    final text = EditorCommand.normalize(lines.join('\n'));
    final spaced = RegExp(
      r'\b(?:space[- ]separated|separated by (?:single |one |a )?spaces?|with spaces? between)\b',
    ).hasMatch(instruction);
    if (spaced) {
      final parts = text.trim().split(RegExp(r'\s+'));
      if (RegExp(
        r'\b(?:as digits|numbers? only|digits? only)\b',
      ).hasMatch(instruction)) {
        final numbers = text.trim().split(RegExp(r'[\s,;]+'));
        if (numbers.any((n) => !RegExp(r'^-?\d+$').hasMatch(n))) {
          throw StateError('The model did not return the requested digits.');
        }
        return numbers.join(' ');
      }
      return parts.join(' ');
    }
    if (RegExp(
      r'\b(?:on (?:one|a single) line|single[- ]line)\b',
    ).hasMatch(instruction)) {
      return text.split(RegExp(r'\s*\n\s*')).join(' ');
    }
    if (RegExp(
          r'\b(?:separate lines|one per line|each on (?:its own|a new) line)\b',
        ).hasMatch(instruction) &&
        !text.contains('\n')) {
      if (!text.contains(','))
        throw StateError('The model did not produce separate lines.');
      return text.split(RegExp(r',\s*')).join('\n');
    }
    return text;
  }

  static DocumentStep? parse(
    String goal, {
    required bool inNotepad,
    String? answer,
  }) {
    var body = goal.trim().replaceFirst(
      RegExp(r'^please\s+', caseSensitive: false),
      '',
    );
    final prefix = RegExp(
      r'^(?:in|using|with)\s+(?:the\s+)?(?:windows\s+)?notepad(?:\s+app)?[,:]?\s+',
      caseSensitive: false,
    );
    final suffix = RegExp(
      r'\s+(?:in|into|to)\s+(?:the\s+)?(?:windows\s+)?notepad(?:\s+app)?[.!]?$',
      caseSensitive: false,
    );
    if (!inNotepad && !prefix.hasMatch(body) && !suffix.hasMatch(body))
      return null;
    body = body.replaceFirst(prefix, '').replaceFirst(suffix, '').trim();
    final lower = body.toLowerCase().replaceFirst(RegExp(r'[.!]$'), '');
    final time = TextConstraints.clockTime(lower);
    if (time != null) return DocumentStep('insert', time);
    if (RegExp(
      r'^(?:type|write|enter|put|insert)\s+(?:(?:only|just)\s+)?(?:the\s+)?(?:answer|result|calculated value|total|it)(?:\s+(?:as (?:digits|a number)|only|in digits))?$',
    ).hasMatch(lower)) {
      if (answer == null) return null;
      return DocumentStep('insert', answer);
    }
    if (RegExp(
      r'^(?:press|hit)\s+(?:the\s+)?(?:enter|return)(?: key)?(?: once)?$',
    ).hasMatch(lower)) {
      return const DocumentStep('insert', '\n');
    }
    if (RegExp(
      r'^select (?:the )?(first|last|current) line$',
    ).hasMatch(lower)) {
      return DocumentStep('selectLine', lower.split(' ').reversed.elementAt(1));
    }
    final move = RegExp(
      r'^(?:move|put|place)(?: the)? (?:cursor|caret|insertion point) (?:to|at) (?:the )?(start|beginning|end)(?: of (?:the )?(document|text|file|line))?$',
    ).firstMatch(lower);
    if (move != null) return DocumentStep('move', move[1]!, move[2]);
    final convert = RegExp(
      r'^(?:(?:replace|change|convert|make) (?:the )?(?:selection|selected text|selected words)(?: with| to)?(?: the same (?:words|text))?(?: in)? |(?:uppercase|lowercase) (?:the )?)(uppercase|lowercase|upper case|lower case|all caps)$',
    ).firstMatch(lower);
    if (convert != null)
      return DocumentStep(
        'case',
        convert[1]!.startsWith('lower') ? 'lower' : 'upper',
      );
    final change = RegExp(
      r'^(?:change|replace) (?:only )?(?:the )?(.+?) (?:to|with) (.+?)(?: without changing (?:the )?(?:other words|rest|anything else))?$',
      caseSensitive: false,
    ).firstMatch(body);
    if (change != null) {
      final target = unquote(change[1]!);
      final replacement = unquote(change[2]!);
      if (!RegExp(
        r'\b(?:then|and|instead)\b',
        caseSensitive: false,
      ).hasMatch(replacement)) {
        return DocumentStep('substitute', replacement, target);
      }
    }
    final literal = EditorCommand.parse(body, afterNotepadLaunch: true);
    if (literal != null) {
      return switch (literal.operation) {
        EditorOperation.selectAll => const DocumentStep('selectAll'),
        EditorOperation.type => DocumentStep('insert', literal.text),
        EditorOperation.appendLine => DocumentStep('append', literal.text),
        EditorOperation.replaceSelection => DocumentStep(
          'substitute',
          literal.text,
          'selected text',
        ),
      };
    }
    // Keep existing-document transforms and mixed non-writing instructions in
    // the general loop. The content model only receives a composition request.
    if (RegExp(
          r'^(?:write|compose|put|list|type|generate|enter|draft|translate)\s+',
        ).hasMatch(lower) &&
        !RegExp(
          r'\b(?:then|save|send|select|copy|paste|press|click|open|switch|replace|current document|above|selected|existing|previous|clipboard)\b',
        ).hasMatch(lower) &&
        !RegExp(
          r'\b(?:in|into|using|with) (?:the )?(?:calculator|paint|wordpad|word|excel|browser|chrome)\b',
        ).hasMatch(
          lower.replaceAll(RegExp(r'\bwithout using the word\b'), ''),
        )) {
      return DocumentStep('compose', body);
    }
    return null;
  }

  static String unquote(String s) =>
      s.length >= 2 &&
          (s.startsWith('"') || s.startsWith("'")) &&
          s.endsWith(s[0])
      ? s.substring(1, s.length - 1)
      : s;

  DocumentEdit plan(Map<String, dynamic> state) {
    final text = state['text'] as String;
    final start = state['start'] as int;
    final end = state['end'] as int;
    if (start < 0 || end < start || end > text.length)
      throw StateError('Invalid Notepad selection.');
    final left = text.substring(0, start).lastIndexOf('\n') + 1;
    final nextBreak = text.indexOf('\n', start);
    final right = nextBreak < 0 ? text.length : nextBreak;
    switch (operation) {
      case 'insert':
        return DocumentEdit(text, start, end, EditorCommand.normalize(value));
      case 'append':
        return DocumentEdit(
          text,
          text.length,
          text.length,
          (text.isEmpty || text.endsWith('\n') ? '' : '\n') +
              EditorCommand.normalize(value),
        );
      case 'selectAll':
        if (text.isEmpty) throw StateError('There is no text to select.');
        return DocumentEdit(text, 0, text.length);
      case 'selectLine':
        final firstBreak = text.indexOf('\n');
        final a = value == 'first'
            ? 0
            : value == 'last'
            ? text.lastIndexOf('\n') + 1
            : left;
        final b = value == 'first'
            ? (firstBreak < 0 ? text.length : firstBreak)
            : value == 'last'
            ? text.length
            : right;
        if (a == b) throw StateError('The requested line is empty.');
        return DocumentEdit(text, a, b);
      case 'move':
        final pos = value == 'end'
            ? (target == 'line' ? right : text.length)
            : (target == 'line' ? left : 0);
        return DocumentEdit(text, pos, pos);
      case 'case':
        if (start == end) throw StateError('Select the text to convert first.');
        final s = text.substring(start, end);
        return DocumentEdit(
          text,
          start,
          end,
          value == 'upper' ? s.toUpperCase() : s.toLowerCase(),
        );
      case 'substitute':
        final label = target!.toLowerCase();
        if (['selection', 'selected text', 'selected words'].contains(label)) {
          if (start == end)
            throw StateError('Select text before replacing it.');
          return DocumentEdit(text, start, end, value);
        }
        final position = RegExp(
          r'^(first|middle|last|second|third|fourth|fifth) word$',
        ).firstMatch(label);
        if (position != null) {
          final words = RegExp(
            r"[\p{L}\p{N}]+(?:['’-][\p{L}\p{N}]+)*",
            unicode: true,
          ).allMatches(text).toList();
          final i = switch (position[1]) {
            'first' => 0,
            'second' => 1,
            'third' => 2,
            'fourth' => 3,
            'fifth' => 4,
            'middle' => words.length.isOdd ? words.length ~/ 2 : -1,
            _ => words.length - 1,
          };
          if (i < 0 || i >= words.length)
            throw StateError('No unique word at the requested position.');
          return DocumentEdit(text, words[i].start, words[i].end, value);
        }
        final occurrence = RegExp(
          r'^(first|second|third|fourth|fifth|last) (?:occurrence of )?(.+)$',
          caseSensitive: false,
        ).firstMatch(target!);
        final needle = occurrence == null ? target! : unquote(occurrence[2]!);
        final matches = RegExp(
          r'(?<![\p{L}\p{N}])' + RegExp.escape(needle) + r'(?![\p{L}\p{N}])',
          caseSensitive: false,
          unicode: true,
        ).allMatches(text).toList();
        if (occurrence != null) {
          final ordinal = occurrence[1]!.toLowerCase();
          final index = ordinal == 'last'
              ? matches.length - 1
              : const [
                  'first',
                  'second',
                  'third',
                  'fourth',
                  'fifth',
                ].indexOf(ordinal);
          if (needle.isEmpty || index < 0 || index >= matches.length) {
            throw StateError('No such occurrence in the document.');
          }
          return DocumentEdit(
            text,
            matches[index].start,
            matches[index].end,
            value,
          );
        }
        if (matches.length != 1)
          throw StateError('The requested text must match exactly once.');
        return DocumentEdit(
          text,
          matches.single.start,
          matches.single.end,
          value,
        );
      default:
        throw StateError('Resolve the content before editing.');
    }
  }
}

class DocumentEdit {
  final String before;
  final int start;
  final int end;
  final String? insert;
  const DocumentEdit(this.before, this.start, this.end, [this.insert]);
  String get expected =>
      insert == null ? before : before.replaceRange(start, end, insert!);
  bool verified(Map<String, dynamic> initial, Map<String, dynamic> fresh) {
    if (initial['window'] != fresh['window'] ||
        initial['editor'] != fresh['editor'] ||
        fresh['text'] != expected)
      return false;
    if (insert != null)
      return fresh['start'] == start + insert!.length &&
          fresh['end'] == fresh['start'];
    return fresh['start'] == start && fresh['end'] == end;
  }
}
