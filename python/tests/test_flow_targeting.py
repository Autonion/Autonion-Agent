"""Flow target regressions using the production handlers without real input."""
import ast
import ctypes
from ctypes import wintypes
import os
import sys
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import Mock

import cv2
import numpy as np


class FlowTargetTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tree = ast.parse((Path(__file__).parents[1] / 'desktop_agent.py').read_text(encoding='utf8'))
        names = {'handle_template_match', 'handle_execute_action', '_require_input_focus', '_safe_attr',
                 '_type_notepad_text', '_prepare_mouse_action_window',
                 '_get_accessibility_tree', '_observe_flow_target', '_capture_screenshot'}
        cls.methods = compile(ast.Module([n for n in ast.walk(tree)
                              if isinstance(n, ast.FunctionDef) and n.name in names], []),
                              'desktop_agent.py', 'exec')

    def test_screenshots_require_an_explicit_image_tier(self):
        self.agent._capture_with_mss = Mock(return_value='frame')
        self.agent._capture_with_pyautogui = Mock()
        self.agent._capture_with_imagegrab = Mock()
        self.agent._capture_with_printwindow = Mock()
        self.agent._encode_screenshot = Mock(return_value={'base64': 'image'})
        for tier in ('accessibilityOnly', None, '', 'unknown'):
            with self.subTest(tier=tier):
                self.agent.last_screenshot_info = {'hash': 'old'}
                self.agent.pending_capture_bounds = (0, 0, 100, 100)
                self.assertEqual(self.agent._capture_screenshot(tier), {})
                self.assertEqual(self.agent.last_screenshot_info, {})
                self.assertIsNone(self.agent.pending_capture_bounds)
        self.agent._capture_with_mss.assert_not_called()
        for tier in ('treeWithThumbnail', 'treeWithFullScreenshot'):
            self.assertEqual(self.agent._capture_screenshot(tier), {'base64': 'image'})
            self.agent._encode_screenshot.assert_called_with('frame', tier=tier, source='mss')

    def setUp(self):
        self.monitor = {"left": -160, "top": -40, "width": 400, "height": 200}
        self.screen = np.random.default_rng(211).integers(0, 255, (200,400,4), dtype=np.uint8)
        capture = Mock()
        capture.monitors = [self.monitor]
        capture.grab.return_value = self.screen
        class Desktop:
            def __enter__(self):
                return capture

            def __exit__(self, *args):
                pass
        self.keys = Mock()
        self.keys.position.return_value = (0,0)
        methods = {}
        self.native = Mock(wraps=ctypes)
        self.native.windll = Mock()
        exec(self.methods, dict(mss=Desktop, os=os, pyautogui=self.keys, auto=Mock(), sys=sys,
                                ctypes=self.native, wintypes=wintypes,
                                time=Mock(monotonic=lambda: 0), eprint=Mock()), methods)
        self.agent = type('Driver', (), methods)()
        self.agent.send_response = Mock()
        self.agent._is_foreground_window = Mock(return_value=True)
        self.agent._has_start_target = Mock(return_value=False)
        self.agent._type_text = Mock()
        self.control = SimpleNamespace(HasKeyboardFocus=True, IsEnabled=True, IsOffscreen=False)
        self.agent.node_cache = {'chosen': self.control}
        self.agent.active_window_info = {'handle': 123}

    @unittest.skipUnless(sys.platform == 'win32', 'Windows window activation')
    def test_mouse_action_does_not_pin_target_over_following_app(self):
        self.agent._action_window_handle = Mock(return_value=42)
        self.agent._activate_window = Mock(return_value=True)
        self.agent._prepare_mouse_action_window({})
        self.agent._activate_window.assert_called_once_with(
            42, restore_if_minimized=True, persist_topmost=False)

    def match(self, x=190, y=70, region=None):
        with tempfile.TemporaryDirectory() as tmp:
            file = str(Path(tmp) / 'pattern.png')
            self.assertTrue(cv2.imwrite(file, self.screen[y:y+20, x:x+20, :3]))
            self.agent.handle_template_match({'payload':{'templatePath':file, 'searchRegion':region}})
            return self.agent.send_response.call_args.kwargs

    def test_nested_foreground_observations_rearm_only_within_scan_budget(self):
        agent = self.agent
        agent.last_tree_truncated = False
        agent.last_target_window_handle = 123
        agent.last_target_window_info = agent.active_window_info
        agent._control_type_set = lambda names: set()
        # Layout containers may have no visible rectangle of their own.
        rect = SimpleNamespace(width=lambda: 0)
        for depth, complete in ((15, True), (32, True), (33, False)):
            root = SimpleNamespace(BoundingRectangle=rect, GetChildren=lambda: [])
            for _ in range(depth):
                root = SimpleNamespace(BoundingRectangle=rect, GetChildren=lambda child=root: [child])
            agent._select_accessibility_scan_root = Mock(
                return_value=(root, {'source': 'foreground', 'handle': 123}))
            self.assertEqual(agent._observe_flow_target()['observationComplete'], complete)
            self.assertEqual(agent.node_cache, {'chosen': self.control})
            self.assertFalse(agent.last_tree_truncated)
        agent._get_accessibility_tree()
        self.assertTrue(agent.last_tree_truncated)

    def test_solid_color_and_invalid_threshold_never_match(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = str(Path(tmp) / 'template.png')
            for color in ((255, 255, 255), (90, 55, 110), (0, 0, 0)):
                self.assertTrue(cv2.imwrite(path, np.full((20, 20, 3), color, dtype=np.uint8)))
                self.agent.handle_template_match({'payload': {'templatePath': path, 'threshold': .99}})
                self.assertIn('contrast', self.agent.send_response.call_args.kwargs['error'])
            self.assertTrue(cv2.imwrite(path, self.screen[30:50, 60:80, :3]))
            for threshold in (-1, .499, 1.1, None, True, float('nan'), '0.9'):
                self.agent.handle_template_match({'payload': {'templatePath': path, 'threshold': threshold}})
                self.assertIn('threshold', self.agent.send_response.call_args.kwargs['error'])

    def test_left_and_above_primary(self):
        for region in (None, dict(x=20, y=20, width=50, height=50)):
            result = self.match(region=region)['data']
            self.assertEqual((result['x'],result['y']), (40,40))
            self.assertTrue(result['found'])

    def test_negative_coordinates_and_clipping(self):
        result = self.match(4, 5, dict(x=-190,y=-90,width=70,height=100))['data']
        self.assertEqual((result['x'],result['y']), (-146,-25))

    def test_single_monitor(self):
        self.monitor.update(left=0, top=0)
        result = self.match()['data']
        self.assertEqual((result['x'],result['y']), (200,80))

    def test_empty_or_small_search_never_finds_a_match(self):
        for region in (dict(x=250,y=10,width=60,height=25),dict(x=0,y=0,width=5,height=5)):
            self.assertFalse(self.match(region=region)['success'])

    def dispatch(self, **args):
        data = dict(type='type', text='ok', replace=True, requiredFocusId='chosen')
        self.agent.handle_execute_action({'payload':dict(data, **args)})
        return self.agent.send_response.call_args.kwargs['success']

    def test_wait_and_empty_input_never_mutate_fields(self):
        wait = self.agent.handle_execute_action.__func__.__globals__['time'].sleep
        for duration, seconds in [(0, 0), (100, .1), (None, 1), (25000, 10)]:
            self.assertTrue(self.dispatch(type='wait', durationMs=duration))
            wait.assert_called_with(seconds)
        self.assertFalse(self.dispatch(type='wait', durationMs=-1))
        for text in ('', None):
            self.assertFalse(self.dispatch(text=text))
        self.keys.hotkey.assert_not_called()
        self.agent._type_text.assert_not_called()

    def test_unknown_or_unmapped_keys_reject_entire_chord_before_dispatch(self):
        self.keys.KEYBOARD_KEYS = ['ctrl', 'a', 'unsupported']
        self.keys.platformModule.keyboardMapping = {'ctrl': 17, 'a': 65, 'unsupported': None}
        for keys in (['ctrl','typo','a'], ['ctrl','unsupported','a'], [], 'ctrl', [None]):
            for action in ('hotkey', 'key_down', 'key_up'):
                self.assertFalse(self.dispatch(type=action, keys=keys))
        self.keys.keyDown.assert_not_called()
        self.keys.keyUp.assert_not_called()
        self.keys.hotkey.assert_not_called()
        self.assertTrue(self.dispatch(type='hotkey', keys=['Ctrl', 'A']))
        self.keys.hotkey.assert_called_once_with('ctrl', 'a')

    def test_keys_held_then_released_in_reverse_order(self):
        self.keys.KEYBOARD_KEYS = ["shift", "a"]
        self.assertTrue(self.dispatch(type="key_down", keys=["shift","a"]))
        self.keys.keyUp.assert_not_called()
        self.assertTrue(self.dispatch(type="key_up", keys=["shift","a"]))
        self.assertEqual([c.args[0] for c in self.keys.keyUp.call_args_list], ["a", "shift"])
        self.keys.hotkey.assert_not_called()

    def test_partial_hold_releases_modifiers(self):
        self.keys.KEYBOARD_KEYS = ["shift", "a"]
        self.keys.keyDown.side_effect = [None, RuntimeError("test")]
        self.assertFalse(self.dispatch(type="key_down", keys=["shift","a"]))
        self.keys.keyUp.assert_called_once_with("shift", _pause=False)

    def test_focus_guard_blocks_select_all_and_submit(self):
        self.control.HasKeyboardFocus = False
        self.assertFalse(self.dispatch())
        self.assertFalse(self.dispatch(type='hotkey',keys=['enter']))
        self.keys.hotkey.assert_not_called()
        self.agent._type_text.assert_not_called()

    def test_window_switch_after_select_all(self):
        self.agent._is_foreground_window.side_effect = [True,False]
        self.assertFalse(self.dispatch())
        self.keys.hotkey.assert_called_once_with('ctrl','a')
        self.agent._type_text.assert_not_called()

    def test_insert_avoids_select_all(self):
        self.assertTrue(self.dispatch(replace=False))
        self.keys.hotkey.assert_not_called()
        self.agent._type_text.assert_called_once_with('ok')

    def prepare_notepad(self):
        self.agent.active_window_info['className'] = 'Notepad'
        self.control.NativeWindowHandle = 456
        self.agent._coerce_hwnd = int
        self.agent._root_hwnd = Mock(return_value=123)
        self.agent._get_window_class_name = Mock(return_value='RichEditD2DPT')
        return self.native.windll.user32.SendMessageTimeoutW

    def test_notepad_replaces_selection_in_one_undoable_edit(self):
        send = self.prepare_notepad()
        self.agent._type_notepad_text('A\n\U0001f680', 'chosen')
        send.assert_called_once()
        hwnd, message, undo, text, _, _, _ = send.call_args.args
        self.assertEqual((hwnd.value, message, undo, text.value),
                         (456, 0xC2, 1, 'A\r\n\U0001f680'))

    def test_notepad_rejects_unrelated_child_window(self):
        send = self.prepare_notepad()
        self.agent._root_hwnd.return_value = 777
        with self.assertRaises(RuntimeError):
            self.agent._type_notepad_text('test', 'chosen')
        send.assert_not_called()

    @unittest.skipUnless(sys.platform == 'win32', 'Windows input dispatch')
    def test_notepad_timeout_and_focus_loss_never_retry_paste(self):
        send = self.prepare_notepad()
        send.return_value = 0
        self.assertFalse(self.dispatch(replace=False))
        send.assert_called_once()
        self.agent._is_foreground_window.side_effect = [True, False]
        self.assertFalse(self.dispatch(replace=False))
        send.assert_called_once()
        self.agent._type_text.assert_not_called()


if __name__ == '__main__':
    unittest.main()
