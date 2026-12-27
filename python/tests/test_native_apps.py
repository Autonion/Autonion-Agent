from pathlib import Path
import sys
import unittest
from unittest.mock import Mock
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from native_apps import native_identity, resolve_app, window_matches, open_verified_app


class NativeAppTests(unittest.TestCase):
    def setUp(self):
        self.app = {'name': 'ChatGPT', 'kind': 'packaged', 'aumid': 'OpenAI.ChatGPT_abc!App'}
        self.window = {'hwnd': 7, 'title': 'ChatGPT', 'processId': 10, 'isVisible': True, 'isMinimized': False}

    def test_notepad_popup_is_not_the_editor_even_with_matching_identity(self):
        app = dict(self.app, name='Notepad', aumid='Microsoft.WindowsNotepad_xyz!App')
        window = dict(self.window, processName='Notepad.exe', className='Popup')
        lookup = lambda pid: app['aumid']
        self.assertFalse(window_matches(app, window, lookup))
        self.assertTrue(window_matches(app, dict(window, className='Notepad'), lookup))

    def test_packaged_identity_is_resolved_and_web_shortcuts_are_excluded(self):
        web = {'name': 'ChatGPT', 'kind': 'win32', 'path': r'C:\links\ChatGPT.lnk',
               'executable': r'C:\Chrome\chrome.exe', 'arguments': '--app=https://chatgpt.com'}
        self.assertIsNone(native_identity(web))
        self.assertEqual(resolve_app('chatgpt', [web, self.app]), self.app)
        with self.assertRaisesRegex(RuntimeError, 'not found'):
            resolve_app('ChatGPT', [web])

    def test_ambiguous_apps_are_not_arbitrarily_launched(self):
        other = dict(self.app, aumid='Another.App_abc!App')
        with self.assertRaisesRegex(RuntimeError, 'Multiple'):
            resolve_app('ChatGPT', [self.app, other])

    def test_aliases_preserve_exact_matches_ambiguity_and_native_identity(self):
        for alias, label in [('chrome', 'Google Chrome'), ('ms paint', 'Paint'),
                             ('calc', 'Calculator'), ('vlc', 'VLC media player'),
                             ('mozilla firefox', 'Firefox'), ('vs code', 'Visual Studio Code')]:
            app = dict(self.app, name=label)
            self.assertEqual(resolve_app(alias, [app]), app)
            exact = dict(app, name=alias, aumid='Custom.App!App')
            self.assertEqual(resolve_app(alias, [app, exact]), exact)
            with self.assertRaisesRegex(RuntimeError, 'Multiple'):
                resolve_app(alias, [app, dict(exact, name=label)])
        web = dict(name='Google Chrome', kind='win32', executable=r'C:\Chrome.exe',
                   arguments='--app-id=abc')
        with self.assertRaisesRegex(RuntimeError, 'not found'):
            resolve_app('chrome', [web])

    def test_shared_frame_must_host_the_requested_application(self):
        window = dict(self.window, className='ApplicationFrameWindow',
                      processName='ApplicationFrameHost.exe')
        lookup = {11: self.app['aumid'], 12: 'Other.App!App'}.get
        self.assertTrue(window_matches(self.app, window, lookup, lambda h: {11} if h == 7 else set()))
        for pids in [set(), {12}, {11, 12}, {99}]:
            self.assertFalse(window_matches(self.app, window, lookup, lambda h: pids))
        for invalid in [dict(window, isCloaked=True), dict(window, processName='other.exe')]:
            self.assertFalse(window_matches(self.app, invalid, lookup, lambda h: {11}))

    def test_explorer_shell_is_not_a_folder_window(self):
        app = dict(kind='win32', executable=r'C:\Windows\explorer.exe')
        window = dict(processPath=app['executable'])
        self.assertFalse(window_matches(app, dict(window, className='Shell_TrayWnd')))
        self.assertTrue(window_matches(app, dict(window, className='CabinetWClass')))

    def test_browser_window_with_same_title_is_not_native_app_evidence(self):
        self.assertFalse(window_matches(self.app, self.window, get_aumid=lambda pid: None))
        self.assertFalse(window_matches(self.app, self.window, get_aumid=lambda pid: 'Other.App!App'))
        self.assertTrue(window_matches(self.app, self.window, get_aumid=lambda pid: self.app['aumid']))

    def test_win32_identity_checks_executable_not_window_title(self):
        app = {'kind': 'win32', 'executable': r'C:\Apps\Editor.exe'}
        self.assertTrue(window_matches(app, {'processPath': r'c:\apps\editor.exe'}))
        self.assertFalse(window_matches(app, {'title': 'Editor', 'processPath': r'C:\Chrome\chrome.exe'}))

    def launch(self, windows, foreground=True):
        now = [0.0]
        self.launcher = Mock()
        return open_verified_app('ChatGPT', [self.app], windows=windows,
            activate=lambda hwnd: True, describe=lambda hwnd: self.window,
            is_foreground=lambda hwnd: foreground, launch=self.launcher,
            matches=lambda app, window: window.get('processId') == 10,
            clock=lambda: now[0], sleep=lambda amount: now.__setitem__(0, now[0] + amount), timeout=0.5)

    def test_existing_window_is_focused_without_duplicate_launch(self):
        self.assertEqual(self.launch(lambda: [self.window])['status'], 'verified')
        self.launcher.assert_not_called()

    def test_failed_foreground_does_not_open_a_second_copy(self):
        with self.assertRaisesRegex(RuntimeError, 'could not be verified'):
            self.launch(lambda: [self.window], foreground=False)
        self.launcher.assert_not_called()

    def test_launch_without_visible_foreground_window_fails(self):
        with self.assertRaisesRegex(RuntimeError, 'could not be verified'):
            self.launch(lambda: [], foreground=False)
        self.launcher.assert_called_once()

    def test_window_appearing_after_launch_can_complete(self):
        count = [0]
        def windows():
            count[0] += 1
            return [] if count[0] == 1 else [self.window]
        self.assertEqual(self.launch(windows)['status'], 'verified')
        self.launcher.assert_called_once()


if __name__ == '__main__':
    unittest.main()
