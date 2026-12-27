"""Tests for selection integrity and geometry, without injecting desktop input."""
import importlib.util
from pathlib import Path
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

spec = importlib.util.spec_from_file_location("window_tasks", Path(__file__).parents[1] / "window_tasks.py")
tasks = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tasks)


def collection(values):
    return SimpleNamespace(Count=len(values), Item=values.__getitem__)


class ExplorerSelection(unittest.TestCase):
    def setUp(self):
        self.view = Mock()
        self.files = [
            SimpleNamespace(Name=name, Path="/test/"+name, IsFolder=name=="Logs", IsFileSystem=True)
            for name in ("Lemon", "Logs", "lime", "orange")
        ]
        self.view.Folder.Self.Path = "/test"
        self.view.Folder.Items.return_value = collection(self.files)
        self.view.SelectedItems.return_value = collection(self.files[::2])

    def test_replace_then_extend(self):
        result = tasks._select_matches(self.view, "l", 2, Mock())
        self.assertEqual(result["selectedCount"], 2)
        flags = [call.args[1] for call in self.view.SelectItem.call_args_list]
        self.assertEqual(flags, [29, 1])

    def test_count_mismatch_does_not_change_selection(self):
        with self.assertRaises(RuntimeError):
            tasks._select_matches(self.view, "l", 3, Mock())
        self.view.SelectItem.assert_not_called()

    def test_exact_stem_must_identify_one_file_across_extensions(self):
        self.files[0].Path = "/test/Lemon.txt"
        self.view.SelectedItems.return_value = collection(self.files[:1])
        result = tasks._select_matches(self.view, None, 1, Mock(), "lemon")
        self.assertTrue(result["verified"])
        self.files[2].Path = "/test/lemon.pdf"
        with self.assertRaises(RuntimeError):
            tasks._select_matches(self.view, None, 1, Mock(), "lemon")
        self.assertEqual(self.view.SelectItem.call_count, 1)

    def test_wrong_selection_of_equal_size_is_not_verified(self):
        self.view.SelectedItems.return_value = collection(self.files[2:])
        with patch.object(tasks.time, "sleep"), self.assertRaisesRegex(RuntimeError, "complete selection"):
            tasks._select_matches(self.view, "l", 2, Mock())

    def test_folder_changed(self):
        def move():
            self.view.Folder.Self.Path = "/other"
        with self.assertRaises(RuntimeError):
            tasks._select_matches(self.view, "l", 2, move)
        self.view.SelectItem.assert_not_called()


class ExplorerLocation(unittest.TestCase):
    def setUp(self):
        self.agent, self.auto, self.keyboard = Mock(), Mock(), Mock()
        self.tab, self.shell = Mock(), Mock()
        self.computer = "::{20D04FE0-3AEA-1069-A2D8-08002B30309D}"
        self.navigate = patch.object(tasks, "_navigate_computer").start()
        self.tab.Document.Folder.Self.Path = "folder"
        self.tab.Busy = False
        patch.object(tasks, "_explorer", return_value=(14, self.shell, lambda: self.tab)).start()
        patch.object(tasks.time, "sleep").start()
        self.addCleanup(patch.stopall)

    def run_op(self, operation, hwnd=14):
        return tasks.explorer_location(self.agent, self.auto, self.keyboard,
                                       {"operation": operation, "window": hwnd})

    def test_target_must_be_observed(self):
        with self.assertRaisesRegex(RuntimeError, "did not reach"):
            self.run_op("computer")
        self.navigate.assert_called_once()
        self.tab.Document.Folder.Self.Path = self.computer
        self.assertTrue(self.run_op("computer")["verified"])

    def test_wrong_location_or_new_tab_rejects_input(self):
        with self.assertRaises(RuntimeError):
            self.run_op("address")
        self.tab.Document.Folder.Self.Path = self.computer
        with self.assertRaises(RuntimeError):
            self.run_op("address", 42)
        self.keyboard.hotkey.assert_not_called()

    def test_address_bar_selection_is_verified(self):
        self.tab.Document.Folder.Self.Path = self.computer
        control = self.auto.GetFocusedControl.return_value
        control.Name = "Address Bar"
        control.ControlType = self.auto.ControlType.EditControl
        self.agent._selection_state.return_value = "partial"
        with self.assertRaisesRegex(RuntimeError, "address selection"):
            self.run_op("address")
        self.agent._selection_state.return_value = "all"
        self.assertTrue(self.run_op("address")["verified"])
        self.keyboard.hotkey.assert_called_with("ctrl", "l")


class RectangleVerification(unittest.TestCase):
    def test_all_four_colored_edges_are_required(self):
        bounds = tasks._rectangle_bounds(500, 200, "large")
        self.assertEqual(bounds, (75, 30, 425, 170))
        image = Mock()
        blue = (63, 72, 204)
        edges = {30, 170}
        image.getpixel.side_effect = lambda p: blue if p[0] in (75, 425) or p[1] in edges else (255, 255, 255)
        self.assertTrue(tasks._rectangle_visible(image, bounds, blue))
        self.assertFalse(tasks._rectangle_visible(image, bounds, (180, 12, 12)))
        edges.remove(170)
        self.assertFalse(tasks._rectangle_visible(image, bounds, blue))
