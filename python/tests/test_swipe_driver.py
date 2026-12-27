"""Characterize production swipe behavior with simulated time and no OS input."""
import ast
import os
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, call


class SwipeDriverTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        tree = ast.parse((Path(__file__).parents[1] / 'desktop_agent.py').read_text(encoding='utf8'))
        names = {'_drag', '_native_drag', '_resolve_drag_path',
                 '_resolve_point', '_assert_point_in_virtual_desktop', '_native_button_flags'}
        cls.methods = compile(ast.Module([n for n in ast.walk(tree)
                              if isinstance(n, ast.FunctionDef) and n.name in names], []),
                              'desktop_agent.py', 'exec')

    def setUp(self):
        self.mouse = Mock()
        self.elapsed = 0
        def sleep(delay):
            self.elapsed += delay
        self.clock = SimpleNamespace(sleep=sleep, monotonic=lambda: self.elapsed)
        scope = dict(os=os, pyautogui=self.mouse, time=self.clock,
                     sys=SimpleNamespace(platform='win32'), eprint=Mock())
        methods = {}
        exec(self.methods, scope, methods)
        self.agent = type('Driver', (), methods)()
        self.agent._prepare_mouse_action_window = Mock()
        self.agent._virtual_desktop_bounds = lambda: (0, 0, 1365, 767)
        self.agent._send_mouse_move = Mock()
        self.agent._send_mouse_event = Mock()

    def drag(self, x=100, y=100, endX=400, endY=100, durationMs=350):
        self.agent._drag(dict(x=x, y=y, endX=endX, endY=endY,
                              durationMs=durationMs, coordinateSpace='screen'))

    def test_default_down_uses_primary_monitor(self):
        self.mouse.size.return_value = (1366, 768)
        self.agent._drag(dict(swipePermit='.', direction='down', amount=300, coordinateSpace='screen'))
        moves = self.agent._send_mouse_move.call_args_list
        self.assertEqual((moves[0], moves[-1]), (call(683, 384), call(683, 684)))
        self.agent._prepare_mouse_action_window.assert_not_called()

    def test_offscreen_fails_before_input(self):
        with self.assertRaisesRegex(ValueError, 'outside virtual desktop'):
            self.drag(960, 540, 960, 840)
        self.agent._send_mouse_move.assert_not_called()

    def test_negative_monitor_and_diagonal(self):
        self.agent._virtual_desktop_bounds = lambda: (-1920, -100, 1365, 767)
        self.drag(-200, 0, 150, 250)
        moves = self.agent._send_mouse_move.call_args_list
        self.assertEqual((moves[0], moves[-1]), (call(-200, 0), call(150, 250)))
        self.assertEqual(self.agent._send_mouse_event.call_args_list, [call(2), call(4)])

    def test_stationary_press_rejected(self):
        with self.assertRaises(ValueError):
            self.drag(endX=100)
        self.agent._send_mouse_event.assert_not_called()

    def test_deadline(self):
        self.drag(endX=1300, durationMs=100)
        self.assertAlmostEqual(self.elapsed, .1)
        self.agent._send_mouse_move.assert_called_with(1300, 100)

    def test_mid_drag_error_releases_without_replay(self):
        self.agent._send_mouse_move.side_effect = [None, None, OSError('interrupted')]
        with self.assertRaises(OSError):
            self.drag()
        self.assertEqual(self.agent._send_mouse_event.call_args_list, [call(2), call(4)])
        self.mouse.mouseDown.assert_not_called()

    def test_cancel_releases_mouse_or_touch(self):
        inject = Mock()
        self.agent._touch_injector = lambda: inject
        def check():
            if self.elapsed >= .12:
                raise InterruptedError()
        for mode in ('touch_swipe', 'drag', 'wheel_swipe'):
            self.elapsed = 0
            with self.assertRaises(InterruptedError):
                self.agent._native_drag([(20, 30), (300, 30)], 'left', 5, mode, check)
            self.assertLess(self.elapsed, .15)
        self.assertEqual(inject.call_args.args[1], 0x48000)
        self.assertIn(call(4), self.agent._send_mouse_event.call_args_list)

    def test_wheel_directions(self):
        for dx, dy, flag, total in [(240, 0, 4096, -240), (-240, 0, 4096, 240),
                                    (0, 240, 2048, 240), (0, -240, 2048, -240)]:
            self.agent._send_mouse_event.reset_mock()
            self.agent._native_drag([(0, 0), (dx, dy)], 'left', .2, 'wheel_swipe', lambda: None)
            events = self.agent._send_mouse_event.call_args_list
            self.assertTrue(all(c.args == (flag,) for c in events))
            self.assertEqual(sum(c.kwargs['mouse_data'] for c in events), total)


if __name__ == '__main__':
    unittest.main()
