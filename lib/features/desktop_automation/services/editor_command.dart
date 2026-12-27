/// Literal commands with a verifiable effect in a plain text editor.
/// Requests for generated prose and mixed actions use the normal model loop.
enum EditorOperation { type, replaceSelection, appendLine, selectAll }

class EditorCommand {
  final EditorOperation operation;
  final String text;
  const EditorCommand(this.operation, [this.text = '']);

  static EditorCommand? parse(String goal, {bool afterNotepadLaunch = false}) {
    var body = goal.trim().replaceFirst(
      RegExp(r'^please\s+', caseSensitive: false),
      '',
    );
    final target = RegExp(
      r'\s+(?:in|into|to)\s+(?:the\s+)?notepad(?:\s+app)?[.!]?$',
      caseSensitive: false,
    );
    if (!target.hasMatch(body) && !afterNotepadLaunch) return null;
    body = body.replaceFirst(target, '');
    if (RegExp(
      r'^select all(?: (?:the )?text)?$',
      caseSensitive: false,
    ).hasMatch(body)) {
      return const EditorCommand(EditorOperation.selectAll);
    }
    final forms = {
      EditorOperation.replaceSelection:
          r'^replace (?:the )?selected text with (.+)$',
      EditorOperation.appendLine:
          r'^append (?:the (?:words|text) )?(.+?) on a new line$',
      EditorOperation.type: r'^type (.+)$',
    };
    for (final entry in forms.entries) {
      final match = RegExp(entry.value, caseSensitive: false).firstMatch(body);
      if (match == null) continue;
      var value = match[1]!;
      if (value.length >= 2 &&
          (value.startsWith('"') || value.startsWith("'")) &&
          value.endsWith(value[0])) {
        value = value.substring(1, value.length - 1);
      } else if (RegExp(
        r'\b(?:and|then|after|before|instead|using|about|into|in|on|twice|times)\b|^(?:a|an|my|the)\s',
        caseSensitive: false,
      ).hasMatch(value)) {
        return null;
      }
      if (value.isEmpty) return null;
      return EditorCommand(entry.key, value);
    }
    return null;
  }

  static String normalize(String text) =>
      text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');

  String insertion(String before) {
    if (operation == EditorOperation.appendLine &&
        before.isNotEmpty &&
        !before.endsWith('\n'))
      return '\r\n' + text;
    return text;
  }

  bool verified(String before, String after, String? selection) {
    if (operation == EditorOperation.selectAll) {
      return selection == 'all' && before.isNotEmpty && before == after;
    }
    if (operation == EditorOperation.appendLine) {
      return after == before + normalize(insertion(before));
    }
    if (selection == 'all' || before.isEmpty) return after == text;
    // A selection may be partial or the insertion point mid-document.
    // Prove the requested text replaced one contiguous range.
    final removed = before.length + text.length - after.length;
    if (removed < 0 || (selection == 'none' && removed != 0)) return false;
    for (var pos = 0; pos + removed <= before.length; pos++) {
      if (before.replaceRange(pos, pos + removed, text) == after) return true;
    }
    return false;
  }
}
