"""Native scroll routing, observed distance, failure and confidence tests."""
import ast
import math
from pathlib import Path
import types
import unittest
from unittest.mock import Mock


def production_subject(scope):
    source = ast.parse((Path(__file__).parents[1] / 'desktop_agent.py').read_text(encoding='utf-8'))
    production = next(n for n in source.body if isinstance(n, ast.ClassDef) and n.name == 'DesktopAgent')
    names = {'_scroll', '_scroll_position', '_find_scroll_container', '_wait_scroll_position',
             '_scroll_distance', '_measure_scroll_frames', '_prepare_scroll_target',
             '_validate_scroll_binding', '_scroll_control_identity', 'handle_execute_action'}
    subject = ast.ClassDef(name='Subject', bases=[], keywords=[], decorator_list=[],
                           body=[n for n in production.body if isinstance(n, ast.FunctionDef) and n.name in names])
    exec(compile(ast.fix_missing_locations(ast.Module(body=[subject], type_ignores=[])),
                 '<production scroll>', 'exec'), scope)
    return scope['Subject']()


class ScrollTests(unittest.TestCase):
    def setUp(self):
        self.mouse, self.user32, self.auto = Mock(), Mock(), Mock()
        self.mouse.position.return_value = (400, 300)
        self.auto.ScrollAmount = types.SimpleNamespace(SmallIncrement=4, SmallDecrement=1, NoAmount=2)
        self.agent = production_subject({
            'sys': types.SimpleNamespace(platform='win32'), 'pyautogui': self.mouse,
            'math': math, 'auto': self.auto, 'eprint': Mock(),
            'time': types.SimpleNamespace(sleep=Mock(), monotonic=lambda: 0),
            'ctypes': types.SimpleNamespace(windll=types.SimpleNamespace(user32=self.user32)),
            'wintypes': types.SimpleNamespace(POINT=lambda x, y: (x, y), HWND=int)})
        self.binding = {'hwnd': 55, 'processId': 100, 'windowClass': 'test',
                        'windowRect': {'left': 0, 'top': 0, 'right': 800, 'bottom': 600},
                        'point': {'xRatio': 0.5, 'yRatio': 0.5}}
        self.rect = (0, 0, 800, 600)
        self.prepare = self.agent._prepare_scroll_target
        self.agent._prepare_scroll_target = Mock(return_value=(400, 300, 55, self.binding, self.rect))
        self.agent._validate_scroll_binding = Mock()
        self.agent._scroll_observation_rect = Mock(return_value=self.rect)
        self.agent._find_scroll_container = Mock(return_value=None)
        self.agent._send_mouse_event = Mock()
        self.agent.send_response = Mock()
        self.agent._capture_scroll_frame = Mock(return_value=0)
        self.agent._measure_scroll_frames = Mock(side_effect=lambda a, b, h: {'pixels': b-a, 'confidence': .99, 'anchors': 8})

    def pattern(self, before=50):
        pattern = Mock(VerticalScrollPercent=before, HorizontalScrollPercent=before)
        self.agent._find_scroll_container.return_value = {
            'pattern': pattern, 'control': Mock(), 'before': before, 'container': 'Selected panel'}
        return pattern

    def receiver(self, pixels_per_notch=120, maximum=10000, opposite=False, quantized=False):
        state = {'offset': 0, 'pending': 0}
        def wheel(flags, mouse_data):
            units = mouse_data if flags == 0x1000 else -mouse_data
            state['pending'] += units
            if quantized:
                consumed = math.trunc(state['pending'] / 120) * 120
                state['pending'] -= consumed
            else:
                consumed = units
            state['offset'] += consumed / 120 * pixels_per_notch * (-1 if opposite else 1)
            state['offset'] = min(maximum, state['offset'])
        self.agent._send_mouse_event.side_effect = wheel
        self.agent._capture_scroll_frame.side_effect = lambda rect: state['offset']
        return state

    def test_wheel_units_preserve_user_amount_and_direction(self):
        for direction, flag, units in [('down', 0x0800, -360), ('up', 0x0800, 360),
                                       ('left', 0x1000, -360), ('right', 0x1000, 360)]:
            with self.subTest(direction=direction):
                self.agent._send_mouse_event.reset_mock()
                result = self.agent._scroll({'direction': direction, 'amount': 360, 'scrollTarget': self.binding})
                self.agent._send_mouse_event.assert_called_once_with(flag, mouse_data=units)
                self.assertEqual(result['status'], 'unverified')
                self.assertEqual(result['targetBinding'], self.binding)

    def test_missing_scroll_pattern_still_receives_distance_input(self):
        state = self.receiver()
        result = self.agent._scroll({'direction': 'down', 'scrollDistancePx': 600})
        self.assertEqual(result['status'], 'verified', result)
        self.assertEqual(result['movedPx'], state['offset'])
        self.assertAlmostEqual(state['offset'], 600, delta=result['tolerancePx'])
        self.assertEqual(result['measurement'], 'visual_translation')
        self.assertGreater(self.agent._send_mouse_event.call_count, 1)

    def test_broken_absolute_setter_cannot_block_native_wheel(self):
        pattern = self.pattern()
        pattern.SetScrollPercent.side_effect = RuntimeError('Provider does not implement this')
        self.receiver()
        result = self.agent._scroll({'direction': 'down', 'scrollDistancePx': 900})
        self.assertEqual(result['status'], 'verified', result)
        pattern.SetScrollPercent.assert_not_called()
        pattern.Scroll.assert_not_called()

    def test_distance_all_directions_and_larger_amounts(self):
        for direction in ['up', 'down', 'left', 'right']:
            for distance in [450, 900]:
                with self.subTest(direction=direction, distance=distance):
                    self.receiver()
                    result = self.agent._scroll({'direction': direction, 'scrollDistancePx': distance})
                    sign = -1 if direction in ('up', 'left') else 1
                    self.assertEqual(result['status'], 'verified', result)
                    self.assertAlmostEqual(result['movedPx'], sign * distance, delta=result['tolerancePx'])

    def test_partial_motion_then_fallback_accounts_for_prior_movement(self):
        pattern = self.pattern()
        state = self.receiver(maximum=120)
        def relative(*args, **kwargs):
            state['offset'] += 60
            pattern.VerticalScrollPercent += 1
        pattern.Scroll.side_effect = relative
        result = self.agent._scroll({'direction': 'down', 'scrollDistancePx': 300})
        self.assertEqual(result['status'], 'verified', result)
        self.assertEqual(result['movedPx'], 300)
        self.assertEqual(pattern.Scroll.call_count, 3)

    def test_unobservable_input_is_sent_once_and_not_claimed_complete(self):
        self.receiver()
        self.agent._measure_scroll_frames.side_effect = None
        self.agent._measure_scroll_frames.return_value = None
        result = self.agent._scroll({'direction': 'down', 'scrollDistancePx': 600})
        self.assertEqual(result['status'], 'unverified')
        self.assertFalse(result['verified'])
        self.agent._send_mouse_event.assert_called_once()
        self.assertIn('Wheel notches', result['reason'])
        self.assertIsNone(result['movedPx'])

    def test_uia_percent_alone_cannot_verify_pixel_distance(self):
        pattern = self.pattern()
        self.agent._send_mouse_event.side_effect = lambda *a, **kw: setattr(pattern, 'VerticalScrollPercent', 80)
        self.agent._measure_scroll_frames.side_effect = None
        self.agent._measure_scroll_frames.return_value = None
        result = self.agent._scroll({'direction': 'down', 'scrollDistancePx': 600})
        self.assertEqual(result['after'], 80)
        self.assertIsNone(result['movedPx'])
        self.assertFalse(result['verified'])

    def test_same_panel_boundary_prevents_parent_wheel_chaining(self):
        self.pattern(100)
        result = self.agent._scroll({'direction': 'down', 'scrollDistancePx': 600})
        self.assertEqual(result['status'], 'boundary')
        self.agent._send_mouse_event.assert_not_called()

    def test_no_motion_wrong_direction_and_injection_failure(self):
        self.assertEqual(self.agent._scroll({'direction': 'down', 'scrollDistancePx': 600})['status'], 'no_movement')
        self.receiver(opposite=True)
        self.assertEqual(self.agent._scroll({'direction': 'down', 'scrollDistancePx': 600})['status'], 'wrong_direction')
        self.agent._send_mouse_event.side_effect = OSError('Input denied')
        self.assertEqual(self.agent._scroll({'direction': 'down', 'scrollDistancePx': 600})['status'], 'blocked_input')

    def test_target_loss_after_input_is_not_success(self):
        self.receiver()
        self.agent._validate_scroll_binding.side_effect = [None, RuntimeError('Window moved')]
        result = self.agent._scroll({'direction': 'down', 'scrollDistancePx': 120})
        self.assertEqual(result['status'], 'target_lost')
        self.assertFalse(result['verified'])

    def test_quantized_amount_uses_bounded_independent_calibration(self):
        self.receiver(pixels_per_notch=100, quantized=True)
        result = self.agent._scroll({'direction': 'down', 'scrollDistancePx': 557})
        self.assertEqual(result['status'], 'verified', result)
        self.assertEqual(result['calibratedStepPx'], 100)
        self.assertEqual(result['tolerancePx'], 50)
        self.assertLessEqual(abs(result['movedPx'] - 557), 50)

    def test_large_quantized_overshoot_is_partial(self):
        self.receiver(pixels_per_notch=300)
        result = self.agent._scroll({'direction': 'down', 'scrollDistancePx': 20})
        self.assertEqual(result['status'], 'partial')
        self.assertEqual(result['tolerancePx'], 2)

    def test_bounded_run_does_not_claim_a_large_request_completed(self):
        self.receiver(pixels_per_notch=10)
        result = self.agent._scroll({'direction': 'down', 'scrollDistancePx': 100000})
        self.assertEqual(result['status'], 'partial')
        self.assertLessEqual(len(result['driverAttempts']), 40)

    def test_invalid_distances_fail_before_target_preparation(self):
        for distance in [0, -1, 100001, math.inf, math.nan, True, 'bad']:
            with self.subTest(distance=distance), self.assertRaises(ValueError):
                self.agent._scroll({'direction': 'down', 'scrollDistancePx': distance})
        self.agent._prepare_scroll_target.assert_not_called()

    def test_binding_rejects_replaced_window_before_activation(self):
        self.agent._get_window_process_id = Mock(return_value=999)
        self.agent._activate_window = Mock()
        with self.assertRaisesRegex(RuntimeError, 'no longer available'):
            self.prepare({'scrollTarget': self.binding})
        self.agent._activate_window.assert_not_called()

    def test_incomplete_binding_is_rejected_before_input(self):
        for binding in [{}, {'hwnd': 55}, {**self.binding, 'point': {'xRatio': math.nan, 'yRatio': .5}}]:
            with self.assertRaisesRegex(ValueError, 'incomplete'):
                self.prepare({'scrollTarget': binding})
        self.mouse.moveTo.assert_not_called()

    def test_binding_rebases_moved_window_and_rejects_resize(self):
        self.agent._get_window_process_id = Mock(return_value=100)
        self.agent._get_window_class_name = Mock(return_value='test')
        self.agent._activate_window = Mock(return_value=True)
        self.agent._is_foreground_window = Mock(return_value=True)
        self.agent._get_window_rect = Mock(return_value=(-800, 50, 0, 650))
        result = self.prepare({'scrollTarget': self.binding})
        self.agent._activate_window.assert_called_once_with(55, restore_if_minimized=True, persist_topmost=False)
        self.assertEqual(result[:3], (-400, 350, 55))
        self.mouse.moveTo.assert_called_once_with(-400, 350, duration=0.08)
        self.agent._get_window_rect.return_value = (0, 0, 900, 600)
        with self.assertRaisesRegex(RuntimeError, 'resized'):
            self.prepare({'scrollTarget': self.binding})

    def test_raw_wheel_does_not_fail_or_double_scroll_on_stale_parent_percent(self):
        for percent in [0, 50, 100]:
            with self.subTest(percent=percent):
                pattern = self.pattern(percent)
                self.agent._send_mouse_event.reset_mock()
                result = self.agent._scroll({'direction': 'down', 'amount': 2400})
                self.agent._send_mouse_event.assert_called_once_with(0x0800, mouse_data=-2400)
                pattern.Scroll.assert_not_called()
                self.assertEqual(result['status'], 'unverified')
                self.assertFalse(result['verified'])
                self.assertNotIn('moved', result)
                self.assertEqual(result['uiaSteps'], 0)

    def test_raw_wheel_target_loss_is_still_failure(self):
        self.agent._validate_scroll_binding.side_effect = RuntimeError('Target covered')
        self.agent.handle_execute_action({'id': 8, 'payload': {'type': 'scroll', 'direction': 'down', 'amount': 360}})
        self.assertEqual(self.agent.send_response.call_args.kwargs['data']['status'], 'target_lost')

    def test_raw_wheel_can_confirm_readable_movement_without_additional_input(self):
        pattern = self.pattern(20)
        self.agent._send_mouse_event.side_effect = lambda *a, **kw: setattr(pattern, 'VerticalScrollPercent', 25)
        result = self.agent._scroll({'direction': 'down', 'amount': 360})
        self.assertEqual(result['status'], 'verified')
        self.assertEqual(result['moved'], 5)
        pattern.Scroll.assert_not_called()


class VisualObservationTests(unittest.TestCase):
    def setUp(self):
        import numpy as np
        self.np = np
        self.agent = production_subject({})
        self.texture = np.random.default_rng(937).integers(0, 256, (900, 900), dtype=np.uint8)

    def test_tracks_unique_content_on_both_axes_and_stationary_frame(self):
        for horizontal in [False, True]:
            before = self.texture[100:700, 100:700]
            after = self.texture[100:700, 180:780] if horizontal else self.texture[180:780, 100:700]
            result = self.agent._measure_scroll_frames(before, after, horizontal)
            self.assertIsNotNone(result)
            self.assertEqual(result['pixels'], 80)
            self.assertEqual(self.agent._measure_scroll_frames(before, before, horizontal)['pixels'], 0)

    def test_rejects_blank_repeated_animated_and_cross_axis_content(self):
        np = self.np
        blank = np.full((600, 600), 128, dtype=np.uint8)
        repeated = np.tile(self.texture[:30, :30], (20, 20))
        before = self.texture[100:700, 100:700]
        unrelated = np.random.default_rng(999).integers(0, 256, before.shape, dtype=np.uint8)
        sideways = self.texture[100:700, 180:780]
        for first, second in [(blank, blank), (repeated, np.roll(repeated, 15, axis=0)),
                              (before, unrelated), (before, sideways)]:
            self.assertIsNone(self.agent._measure_scroll_frames(first, second, False))

    def test_small_animation_cannot_be_mistaken_for_whole_panel_scroll(self):
        before = self.texture[100:700, 100:700].copy()
        after = before.copy()
        after[100:200, 100:200] = self.texture[250:350, 250:350]
        result = self.agent._measure_scroll_frames(before, after, False)
        self.assertIsNotNone(result)
        self.assertEqual(result['pixels'], 0)

    def test_left_aligned_text_in_wide_blank_panel(self):
        import cv2
        text = self.np.full((1400, 900), 245, dtype=self.np.uint8)
        for row, y in enumerate(range(30, 1400, 37)):
            cv2.putText(text, f'{row:03} Item {row * 197}', (12, y),
                        cv2.FONT_HERSHEY_SIMPLEX, .6, 20, 1, cv2.LINE_AA)
        result = self.agent._measure_scroll_frames(text[100:700], text[174:774], False)
        self.assertIsNotNone(result)
        self.assertEqual(result['pixels'], 74)


if __name__ == '__main__':
    unittest.main()
