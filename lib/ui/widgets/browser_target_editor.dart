import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

import '../../core/di/service_locator.dart';
import '../../features/browser_automation/services/flow_browser_service.dart';
import '../../features/desktop_automation/models/desktop_flow_models.dart';

class BrowserTargetEditor extends StatefulWidget {
  final UITargetSelector? target;
  final ValueChanged<UITargetSelector> onChanged;
  const BrowserTargetEditor({super.key, this.target, required this.onChanged});

  @override
  State<BrowserTargetEditor> createState() => _BrowserTargetEditorState();
}

class _BrowserTargetEditorState extends State<BrowserTargetEditor> {
  bool _busy = false;
  String? _error;
  late final TextEditingController _selector;

  @override
  void initState() {
    super.initState();
    _selector = TextEditingController(
      text: widget.target?.browser?['selector']?.toString() ?? '',
    );
  }

  @override
  void didUpdateWidget(covariant BrowserTargetEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    final value = widget.target?.browser?['selector']?.toString() ?? '';
    if (_selector.text != value) _selector.text = value;
  }

  @override
  void dispose() {
    _selector.dispose();
    super.dispose();
  }

  Future<Map<String, dynamic>?> _choose(
    String title,
    List<Map<String, dynamic>> choices,
    String Function(Map<String, dynamic>) label,
  ) {
    return showDialog<Map<String, dynamic>>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: SizedBox(
          width: 640,
          height: 360,
          child: choices.isEmpty
              ? const Text('No accessible browser pages found.')
              : ListView.builder(
                  itemCount: choices.length,
                  itemBuilder: (context, index) => ListTile(
                    title: Text(label(choices[index])),
                    subtitle: Text(
                      choices[index]['url']?.toString() ?? '',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onTap: () => Navigator.pop(context, choices[index]),
                  ),
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
        ],
      ),
    );
  }

  Future<void> _pick() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    var minimized = false;
    try {
      final service = getIt<FlowBrowserService>();
      final tabs = await service.listTabs();
      if (!mounted) return;
      final tab = await _choose(
        'Select browser and tab',
        tabs,
        (t) => '${t['browserName']} · window ${t['windowId']} · ${t['title']}',
      );
      if (tab == null || !mounted) return;
      final data = await service.request('frames', tab);
      final frames = (data['frames'] as List)
          .map((f) => Map<String, dynamic>.from(f as Map))
          .toList();
      if (!mounted) return;
      final frame = frames.length == 1
          ? frames.single
          : await _choose(
              'Select page or embedded frame',
              frames,
              (f) =>
                  '${f['frameId'] == 0 ? 'Main page' : 'Frame ${f['frameId']}'} · ${f['title']}',
            );
      if (frame == null || !mounted) return;
      final target = {
        ...tab,
        'frameId': frame['frameId'],
        'frameUrl': frame['url'],
      };
      await windowManager.minimize();
      minimized = true;
      final selected = await service.request('pick', target);
      if (mounted) {
        widget.onChanged(
          UITargetSelector(
            mode: UITargetMode.browserDom,
            browser: {...target, ...selected},
          ),
        );
      }
    } catch (error) {
      if (mounted) setState(() => _error = error.toString());
    } finally {
      if (minimized) {
        try {
          await windowManager.restore();
          await windowManager.focus();
        } catch (_) {}
      }
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final browser = widget.target?.browser;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: _busy ? null : _pick,
          icon: const Icon(Icons.ads_click, size: 16),
          label: Text(
            _busy ? 'Selecting browser element…' : 'Pick browser DOM element',
          ),
        ),
        const Text(
          'Choose a browser/tab and frame, then hover and click. Press ↑ to select its containing list or scroll area. Esc cancels.',
          style: TextStyle(fontSize: 11),
        ),
        if (browser != null) ...[
          const SizedBox(height: 8),
          Text(
            '${browser['browserName']} · ${browser['title']} · frame ${browser['frameId']}',
            style: const TextStyle(fontSize: 11),
          ),
          TextFormField(
            controller: _selector,
            decoration: const InputDecoration(
              labelText: 'CSS selector (advanced)',
            ),
            onChanged: (value) => widget.onChanged(
              UITargetSelector(
                mode: UITargetMode.browserDom,
                browser: {...browser, 'selector': value},
              ),
            ),
          ),
        ],
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              _error!,
              style: TextStyle(
                color: Theme.of(context).colorScheme.error,
                fontSize: 12,
              ),
            ),
          ),
      ],
    );
  }
}
