"""Opt-in Windows integration: consume our tagged wheel events in a low-level hook.

No window is activated, the cursor is not moved, and our input never reaches apps.
Run with AUTONION_NATIVE_SCROLL_TEST=1 on an interactive Windows desktop.
"""
import ast
import ctypes
from ctypes import wintypes
import os
from pathlib import Path
import sys
import time
import types
import unittest


@unittest.skipUnless(sys.platform == 'win32' and os.environ.get('AUTONION_NATIVE_SCROLL_TEST') == '1',
                     'Opt-in native Windows event integration test')
class WindowsScrollInputTests(unittest.TestCase):
    def test_production_scroll_sends_full_signed_wheel_deltas(self):
        user32 = ctypes.WinDLL('user32', use_last_error=True)
        kernel32 = ctypes.WinDLL('kernel32', use_last_error=True)
        tag = 0x41534C4C
        captured = []
        callback_errors = []
        pointer_size = ctypes.c_size_t

        class MouseHookData(ctypes.Structure):
            _fields_ = [('pt', wintypes.POINT), ('mouseData', wintypes.DWORD),
                        ('flags', wintypes.DWORD), ('time', wintypes.DWORD),
                        ('extraInfo', pointer_size)]

        callback_type = ctypes.WINFUNCTYPE(ctypes.c_ssize_t, ctypes.c_int, wintypes.WPARAM, wintypes.LPARAM)
        user32.CallNextHookEx.argtypes = [wintypes.HANDLE, ctypes.c_int, wintypes.WPARAM, wintypes.LPARAM]
        user32.CallNextHookEx.restype = ctypes.c_ssize_t
        user32.SetWindowsHookExW.argtypes = [ctypes.c_int, callback_type, wintypes.HINSTANCE, wintypes.DWORD]
        user32.SetWindowsHookExW.restype = wintypes.HANDLE
        user32.UnhookWindowsHookEx.argtypes = [wintypes.HANDLE]
        user32.SendInput.argtypes = [wintypes.UINT, ctypes.c_void_p, ctypes.c_int]
        user32.SendInput.restype = wintypes.UINT
        kernel32.GetModuleHandleW.argtypes = [wintypes.LPCWSTR]
        kernel32.GetModuleHandleW.restype = wintypes.HMODULE

        @callback_type
        def hook(code, message, data_ptr):
            if code >= 0:
                data = ctypes.cast(data_ptr, ctypes.POINTER(MouseHookData)).contents
                if data.extraInfo == tag:
                    try:
                        captured.append((message, ctypes.c_short(data.mouseData >> 16).value))
                    except Exception as exc:
                        callback_errors.append(exc)
                    return 1  # Consume only our tagged input; never deliver it to an app.
            return user32.CallNextHookEx(None, code, message, data_ptr)

        def tagged_send(count, event_ptr, size):
            # Add a test-only identifier without changing production flags/delta.
            event_ptr._obj.union.mi.dwExtraInfo = tag
            return user32.SendInput(count, event_ptr, size)

        class CtypesProxy:
            windll = types.SimpleNamespace(
                user32=types.SimpleNamespace(SendInput=tagged_send, GetForegroundWindow=user32.GetForegroundWindow),
                kernel32=kernel32,
            )

            def __getattr__(self, name):
                return getattr(ctypes, name)

        source = ast.parse((Path(__file__).parents[1] / 'desktop_agent.py').read_text(encoding='utf-8'))
        production = next(n for n in source.body if isinstance(n, ast.ClassDef) and n.name == 'DesktopAgent')
        subject = ast.ClassDef(name='Subject', bases=[], keywords=[], decorator_list=[],
                               body=[n for n in production.body if isinstance(n, ast.FunctionDef)
                                     and n.name in {'_scroll', '_send_mouse_event'}])
        scope = {'sys': sys, 'ctypes': CtypesProxy(), 'wintypes': wintypes,
                 'pyautogui': types.SimpleNamespace(position=lambda: (0, 0)), 'time': time}
        exec(compile(ast.fix_missing_locations(ast.Module(body=[subject], type_ignores=[])), '<production native input>', 'exec'), scope)
        agent = scope['Subject']()
        agent._has_start_target = lambda payload: False
        agent._prepare_mouse_action_window = lambda payload: None
        agent._root_hwnd = lambda hwnd: hwnd
        agent._find_scroll_container = lambda *args: None
        agent._prepare_scroll_target = lambda payload: (0, 0, 1, None, (0, 0, 800, 600))
        agent._validate_scroll_binding = lambda *args: None

        handle = user32.SetWindowsHookExW(14, hook, kernel32.GetModuleHandleW(None), 0)
        if not handle:
            raise ctypes.WinError(ctypes.get_last_error())
        try:
            message = wintypes.MSG()
            for direction, kind, delta in [('down', 0x020A, -360), ('up', 0x020A, 360),
                                            ('left', 0x020E, -360), ('right', 0x020E, 360)]:
                with self.subTest(direction=direction):
                    count = len(captured)
                    agent._scroll({'direction': direction, 'amount': 360})
                    deadline = time.monotonic() + 1
                    while len(captured) == count and time.monotonic() < deadline:
                        while user32.PeekMessageW(ctypes.byref(message), None, 0, 0, 1):
                            user32.TranslateMessage(ctypes.byref(message))
                            user32.DispatchMessageW(ctypes.byref(message))
                        time.sleep(0.005)
                    self.assertFalse(callback_errors)
                    self.assertEqual(captured[count:], [(kind, delta)])
        finally:
            user32.UnhookWindowsHookEx(handle)


if __name__ == '__main__':
    unittest.main()
