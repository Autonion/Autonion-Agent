"""Drive the real point-picker callbacks without displaying an overlay or OS input."""
import ast
from pathlib import Path
import types
import unittest
from unittest.mock import Mock, patch


class ScrollPickerTests(unittest.TestCase):
    def setUp(self):
        source = ast.parse((Path(__file__).parents[1] / 'desktop_agent.py').read_text(encoding='utf-8'))
        method = next(n for n in ast.walk(source)
                      if isinstance(n, ast.FunctionDef) and n.name == 'handle_select_swipe_points')
        self.root, self.canvas, self.user32 = Mock(), Mock(), Mock()
        self.root.winfo_id.return_value = 17
        self.user32.GetAncestor.return_value = 19
        self.root_keys, self.canvas_keys = {}, {}
        self.root.bind.side_effect = lambda event, callback: self.root_keys.update({event: callback})
        self.canvas.bind.side_effect = lambda event, callback: self.canvas_keys.update({event: callback})
        self.hit_tags = ()
        self.canvas.find_overlapping.return_value = [1]
        self.canvas.gettags.side_effect = lambda _: self.hit_tags
        self.drawings = {}
        self.next_id = 0

        def draw(kind, *args, **kwargs):
            self.next_id += 1
            self.drawings[self.next_id] = (kind, args, kwargs)
            return self.next_id

        for kind in ('image', 'rectangle', 'oval', 'line', 'polygon', 'text'):
            getattr(self.canvas, f'create_{kind}').side_effect = (
                lambda *args, kind=kind, **kwargs: draw(kind, *args, **kwargs))
        self.canvas.delete.side_effect = lambda item: self.drawings.pop(item, None)
        sct = Mock()
        sct.monitors = [{'left': -1920, 'top': -100, 'width': 3840, 'height': 1180}]
        sct.grab.return_value = types.SimpleNamespace(size=(3840, 1180), bgra=b'')
        capture = Mock()
        capture.__enter__ = Mock(return_value=sct)
        capture.__exit__ = Mock(return_value=False)
        scope = {
            'mss': Mock(return_value=capture),
            'sys': types.SimpleNamespace(platform='win32'),
            'time': types.SimpleNamespace(sleep=Mock()),
            'ctypes': types.SimpleNamespace(windll=types.SimpleNamespace(user32=self.user32)),
        }
        exec(compile(ast.Module(body=[method], type_ignores=[]), '<production picker>', 'exec'), scope)
        self.agent = Mock()
        self.agent._capture_scroll_binding.return_value = {'hwnd': 123, 'processId': 456}
        self.pick = types.MethodType(scope[method.name], self.agent)
        self.modules = {
            'PIL': types.SimpleNamespace(Image=Mock(), ImageTk=Mock()),
            'tkinter': types.SimpleNamespace(Tk=Mock(return_value=self.root), Canvas=Mock(return_value=self.canvas)),
        }

    def click(self, x, y, tags=()):
        self.hit_tags = tags
        self.canvas_keys['<ButtonPress-1>'](types.SimpleNamespace(x=x, y=y))

    def drag(self, x, y):
        self.canvas_keys['<B1-Motion>'](types.SimpleNamespace(x=x, y=y))
        self.canvas_keys['<ButtonRelease-1>'](None)

    def visible_text(self):
        return [options['text'] for kind, _, options in self.drawings.values() if kind == 'text']

    def run_picker(self, scenario, initial=None, action='select_scroll_points', bind_target=True):
        self.root.mainloop.side_effect = scenario
        with patch.dict('sys.modules', self.modules):
            self.pick({'id': 7, 'action': action, 'payload': {'initialPoints': initial, 'bindTarget': bind_target}})
        self.agent.send_response.assert_called_once()
        _, response = self.agent.send_response.call_args
        self.assertTrue(response['success'], response.get('error'))
        self.root.destroy.assert_called_once()
        self.user32.SetWindowPos.assert_called_once_with(19, -1, -1920, -100, 3840, 1180, 0x0010)
        if action == 'select_scroll_points' and bind_target and not response['data'].get('cancelled'):
            self.assertEqual(response['data'].pop('targetBinding'), {'hwnd': 123, 'processId': 456})
        return response['data']

    def test_portable_picker_records_points_without_inspecting_an_app(self):
        def scenario():
            self.click(200, 300)
            self.click(500, 700)
            self.root_keys['<Return>']()
        result = self.run_picker(scenario, bind_target=False)
        self.assertEqual(result, {
            'cancelled': False, 'startX': -1720, 'startY': 200, 'endX': -1420, 'endY': 600,
        })
        self.agent._capture_scroll_binding.assert_not_called()

    def test_place_points_shows_midpoint_and_returns_absolute_monitor_coordinates(self):
        def scenario():
            self.assertTrue(any('SCROLL START' in text for text in self.visible_text()))
            self.click(200, 300)
            self.assertNotIn('END', self.visible_text())
            self.click(500, 700)
            self.assertIn('WHEEL TARGET · DOWN', self.visible_text())
            yellow = [args for kind, args, opts in self.drawings.values()
                      if kind == 'oval' and opts.get('fill') == '#fbbf24']
            self.assertEqual(yellow, [(343.0, 493.0, 357.0, 507.0)])
            self.root_keys['<Return>']()
        self.assertEqual(self.run_picker(scenario), {
            'cancelled': False, 'startX': -1720, 'startY': 200, 'endX': -1420, 'endY': 600,
        })

    def test_saved_points_can_be_dragged_and_confirmed(self):
        initial = {'startX': -1800, 'startY': 100, 'endX': -1600, 'endY': 500}
        def scenario():
            self.assertIn('START', self.visible_text())
            self.assertIn('END', self.visible_text())
            self.click(320, 600, ('end_marker',))
            self.drag(900, 210)
            self.assertIn('WHEEL TARGET · RIGHT', self.visible_text())
            self.click(900, 30, ('confirm_btn',))
        result = self.run_picker(scenario, initial)
        self.assertEqual(result, {
            'cancelled': False, 'startX': -1800, 'startY': 100, 'endX': -1020, 'endY': 110,
        })
        self.assertEqual(initial['endX'], -1600)

    def test_coincident_points_cannot_confirm_and_cancel_keeps_original(self):
        def scenario():
            self.click(200, 300)
            self.click(200, 300)
            self.root_keys['<Return>']()
            self.root.quit.assert_not_called()
            self.assertTrue(any('MOVE MARKERS APART' in text for text in self.visible_text()))
            self.root_keys['<Escape>']()
        self.assertEqual(self.run_picker(scenario), {'cancelled': True})

    def test_offscreen_saved_points_start_a_new_pick_and_escape_cancels(self):
        initial = {'startX': -9999, 'startY': 0, 'endX': -9998, 'endY': 400}
        def scenario():
            self.assertNotIn('START', self.visible_text())
            self.assertNotIn('END', self.visible_text())
            self.root_keys['<Escape>']()
        self.assertEqual(self.run_picker(scenario, initial), {'cancelled': True})

    def test_swipe_rejects_stationary_press(self):
        def scenario():
            self.click(2000, 300)
            self.click(2000, 300)
            self.root_keys['<space>']()
            self.root.quit.assert_not_called()
            self.root_keys['<Escape>']()
        self.assertEqual(self.run_picker(scenario, action='select_swipe_points'), {'cancelled': True})

    def test_swipe_escape_after_placement(self):
        def scenario():
            self.click(2000, 300)
            self.click(2100, 400)
            self.root_keys['<Escape>']()
        self.assertEqual(self.run_picker(scenario, action='select_swipe_points'), {'cancelled': True})

    def test_swipe_picker_retains_swipe_labels_and_endpoints(self):
        def scenario():
            self.assertTrue(any('SWIPE START' in text for text in self.visible_text()))
            self.click(2000, 300)
            self.click(2300, 500)
            self.assertFalse(any('WHEEL TARGET' in text for text in self.visible_text()))
            self.root_keys['<space>']()
        self.assertEqual(self.run_picker(scenario, action='select_swipe_points'), {
            'cancelled': False, 'startX': 80, 'startY': 200, 'endX': 380, 'endY': 400,
        })


if __name__ == '__main__':
    unittest.main()
