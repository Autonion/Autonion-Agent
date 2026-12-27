"""Exercise the selection protocol without touching real desktop windows."""
import importlib.util
from pathlib import Path
import unittest
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location('notepad_editor', Path(__file__).parents[1] / 'notepad_editor.py')
editor = importlib.util.module_from_spec(spec)
spec.loader.exec_module(editor)


class DocumentTests(unittest.TestCase):
    snapshot_original = staticmethod(editor._snapshot)

    def setUp(self):
        self.state = dict(window=11, editor=22, text='owl\nfox', start=0, end=0)
        self.command = dict(before=self.state, start=4, end=7, insert='dog')
        self.focus = patch.object(editor, '_focused', return_value=(11, 22, False)).start()
        self.snapshot = patch.object(editor, '_snapshot', return_value=self.state).start()
        self.send = patch.object(editor, '_message').start()
        self.addCleanup(patch.stopall)

    def run_edit(self):
        return editor.notepad_request(Mock(), Mock(), self.command)

    def test_rejects_document_or_selection_change(self):
        for item in [dict(text='owl\nrat'), dict(start=1, end=1), dict(editor=42)]:
            self.snapshot.return_value = dict(self.state, **item)
            with self.assertRaises(RuntimeError):
                self.run_edit()
        self.send.assert_not_called()

    def test_check_selection_and_focus_before_replacement(self):
        with self.assertRaisesRegex(RuntimeError, 'range'):
            self.run_edit()
        self.send.assert_called_once_with(22, editor._EM_SETSEL, 4, 7)
        self.send.reset_mock()
        self.snapshot.side_effect = [self.state, dict(self.state, start=4, end=7)]
        self.focus.side_effect = [(11,22,False), (11,22,False), None]
        with self.assertRaisesRegex(RuntimeError, 'lost focus'):
            self.run_edit()
        self.send.assert_called_once_with(22, editor._EM_SETSEL, 4, 7)

    def test_delayed_observation_does_not_duplicate_input(self):
        selected = dict(self.state, start=4, end=7)
        done = dict(self.state, text='owl\ndog', start=7, end=7)
        self.snapshot.side_effect = [self.state, selected, selected, done]
        self.assertEqual(self.run_edit(), done)
        self.assertEqual(self.send.call_count, 2)
        self.assertEqual(self.send.call_args.args[1], editor._EM_REPLACESEL)

    def test_utf16_offsets_and_line_endings(self):
        self.assertEqual(editor._offset('\U0001f680\nbird', 3, True), 4)
        self.assertEqual(editor._offset('\U0001f680\nbird', 3, False), 3)
        with self.assertRaises(UnicodeDecodeError):
            editor._offset('\U0001f680', 1, False)

    def test_classic_and_rich_edit_agree_on_range(self):
        for classic, start in [(True,5),(False,4)]:
            def message(hwnd, msg, *args):
                if msg == editor._WM_GETTEXTLENGTH:
                    return 8
                if msg == editor._WM_GETTEXT:
                    args[1].value = 'owl\r\nfox'
                    return 8
                return ((start+3)<<16) | start
            self.send.side_effect = message
            state = self.snapshot_original(11,22,classic)
            self.assertEqual(state, dict(self.state, start=4,end=7))
