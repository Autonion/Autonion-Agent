"""Opt-in native wheel receiver: production focus, binding, input and observation.
AUTONION_UIA_SCROLL_TEST=1 opens only our own WinForms control without ScrollPattern.
Independent receiving-control offsets verify reported pixel movement.
"""
import ctypes
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch


@unittest.skipUnless(sys.platform == 'win32' and os.environ.get('AUTONION_UIA_SCROLL_TEST') == '1',
                     'Opt-in Windows receiving-control integration test')
class WindowsScrollDistanceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        sys.path.insert(0, str(Path(__file__).parents[1]))
        from desktop_agent import DesktopAgent
        cls.agent = DesktopAgent()
        cls.user32 = ctypes.windll.user32
        cls.user32.SendMessageW.argtypes = [ctypes.c_void_p, ctypes.c_uint, ctypes.c_size_t, ctypes.c_ssize_t]
        cls.user32.SendMessageW.restype = ctypes.c_ssize_t
        cls.old_cursor = __import__('pyautogui').position()
        cls.temp = tempfile.TemporaryDirectory(prefix='autonion-scroll-receiver-')
        cls.state_path = Path(cls.temp.name) / 'state.json'
        cls.evidence = []
        cls.process = subprocess.Popen([
            'powershell.exe', '-NoProfile', '-STA', '-File',
            str(Path(__file__).with_name('scroll_receiver_fixture.ps1')),
            '-StatePath', str(cls.state_path)], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            creationflags=subprocess.CREATE_NO_WINDOW)
        try:
            state = cls.read_state(timeout=20)
            cls.hwnd = state['hwnd']
            if cls.agent._get_window_process_id(cls.hwnd) != cls.process.pid:
                raise AssertionError('Receiver window belongs to another process')
            time.sleep(.3)
        except Exception:
            cls.process.terminate()
            cls.process.communicate(timeout=5)
            cls.temp.cleanup()
            raise

    @classmethod
    def read_state(cls, timeout=2):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            try:
                return json.loads(cls.state_path.read_text(encoding='utf-8-sig'))
            except (OSError, ValueError):
                if cls.process.poll() is not None:
                    raise AssertionError(cls.process.stderr.read().decode(errors='replace'))
                time.sleep(.03)
        raise AssertionError('Receiver did not report its offsets')

    @classmethod
    def tearDownClass(cls):
        cls.user32.SendMessageW(cls.hwnd, 0x8002, 0, 0)
        try:
            cls.process.communicate(timeout=4)
        except subprocess.TimeoutExpired:
            cls.process.terminate()  # Only the child fixture created here.
            cls.process.communicate(timeout=4)
        cls.user32.SetCursorPos(*cls.old_cursor)
        cls.temp.cleanup()
        output = Path(__file__).parents[3] / 'artifacts' / 'scroll-distance' / 'native-feedback-v5.json'
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text(json.dumps(cls.evidence, indent=2), encoding='utf-8')

    def reset(self, x=1000, y=1000):
        self.assertEqual(self.agent._get_window_process_id(self.hwnd), self.process.pid)
        self.user32.SendMessageW(self.hwnd, 0x8001, x, y)
        time.sleep(.15)
        self.assertTrue(self.agent._activate_window(self.hwnd, restore_if_minimized=True))
        state = self.read_state()
        point = (state['x'] + state['width'] // 2, state['y'] + state['height'] // 2)
        return state, point

    def run_distance(self, direction, distance, fake_pattern=False):
        before, (x, y) = self.reset()
        horizontal = direction in ('left', 'right')
        binding = self.agent._capture_scroll_binding(x, y, horizontal)
        self.assertEqual(binding['hwnd'], self.hwnd)
        self.assertIsNone(self.agent._find_scroll_container(x, y, horizontal, self.hwnd))
        payload = {'direction': direction, 'scrollDistancePx': distance, 'scrollTarget': binding,
                   'x': x, 'y': y, 'coordinateSpace': 'screen'}
        if fake_pattern:
            import uiautomation as auto
            class IneffectivePattern:
                VerticalScrollPercent = HorizontalScrollPercent = 50
                def SetScrollPercent(self, *args, **kwargs):
                    raise AssertionError('The controller must not call the ineffective setter')
                def Scroll(self, *args, **kwargs):
                    pass
            control = auto.ControlFromHandle(before['panelHwnd'])
            target = {'pattern': IneffectivePattern(), 'control': control, 'before': 50,
                      'container': 'Emulated no-op provider on real receiver'}
            with patch.object(self.agent, '_find_scroll_container', return_value=target):
                result = self.agent._scroll(payload)
        else:
            result = self.agent._scroll(payload)
        time.sleep(.1)
        after = self.read_state()
        key = 'offsetX' if horizontal else 'offsetY'
        actual = after[key] - before[key]
        record = {'direction': direction, 'requested': distance, 'actual': actual,
                  'noOpPattern': fake_pattern, 'result': result}
        self.evidence.append(record)
        print(json.dumps(record), flush=True)
        self.assertEqual(result['status'], 'verified', result)
        self.assertAlmostEqual(result['movedPx'], actual, delta=2)
        self.assertLessEqual(abs(abs(actual) - distance), result['tolerancePx'])
        self.assertGreater(after['events'], 0)

    def test_distance_all_directions_without_scroll_pattern(self):
        for direction in ('down', 'up', 'right', 'left'):
            for distance in (450, 900):
                with self.subTest(direction=direction, distance=distance):
                    self.run_distance(direction, distance)

    def test_portable_raw_wheel_moves_current_receiver_despite_stale_parent(self):
        import uiautomation as auto
        class StaleParent:
            VerticalScrollPercent = 0
            HorizontalScrollPercent = 0
            def Scroll(self, *args, **kwargs):
                raise AssertionError('Raw wheel must not inject extra accessibility scrolling')
        for direction, count in [('down', 3), ('down', 20), ('up', 3), ('right', 3), ('left', 3)]:
            with self.subTest(direction=direction, count=count):
                before, (x, y) = self.reset()
                target = {'pattern': StaleParent(), 'control': auto.ControlFromHandle(before['panelHwnd']),
                          'before': 0, 'container': 'Stale parent on real receiver'}
                # No recorded HWND or UIA selector is provided. Execution must
                # use the receiving app under the saved screen position now.
                with patch.object(self.agent, '_find_scroll_container', return_value=target):
                    result = self.agent._scroll({'direction': direction, 'amount': count * 120,
                                                 'x': x, 'y': y, 'coordinateSpace': 'screen'})
                time.sleep(.15)
                after = self.read_state()
                key = 'offsetX' if direction in ('left', 'right') else 'offsetY'
                actual = after[key] - before[key]
                sign = -1 if direction in ('up', 'left') else 1
                self.assertEqual(actual, sign * count * 120)
                self.assertEqual(result['status'], 'unverified')
                self.assertEqual(result['uiaSteps'], 0)
                self.assertEqual(result['targetBinding']['hwnd'], self.hwnd)
                self.evidence.append({'mode': 'portable_wheel', 'direction': direction, 'notches': count,
                                      'actual': actual, 'result': result})

    def test_no_op_accessibility_provider_does_not_block_actual_input(self):
        self.run_distance('down', 900, fake_pattern=True)

    def test_boundary_without_metrics_stops_as_partial(self):
        before, (x, y) = self.reset(y=4930)
        binding = self.agent._capture_scroll_binding(x, y)
        result = self.agent._scroll({'direction': 'down', 'scrollDistancePx': 600,
                                    'scrollTarget': binding, 'x': x, 'y': y})
        after = self.read_state()
        self.evidence.append({'boundary': True, 'result': result, 'actual': after['offsetY'] - before['offsetY']})
        self.assertEqual(result['status'], 'partial', result)
        self.assertFalse(result['verified'])
        self.assertAlmostEqual(result['movedPx'], 70, delta=2)


if __name__ == '__main__':
    unittest.main()
