import sys
import os
import json
import base64
import time
import io
import hashlib
import ctypes
import threading
import subprocess
import uuid
import re
import math
from pathlib import Path
from ctypes import wintypes
from unlock_verification import query_console_session, confirm_unlock_result
from native_apps import discover_windows_apps, open_verified_app

import uiautomation as auto
import pyautogui
try:
    from mss import MSS as mss
except ImportError:  # Older provisioned runtimes expose only the factory.
    from mss import mss

try:
    import pyperclip
except Exception:
    pyperclip = None


def eprint(*args, **kwargs):
    """Print to stderr for debugging without interfering with stdout JSON."""
    print(*args, file=sys.stderr, **kwargs)


WINDOW_SCAN_SKIP_CLASSES = {
    "Shell_TrayWnd",
    "Shell_SecondaryTrayWnd",
    "NotifyIconOverflowWindow",
    "TaskListThumbnailWnd",
    "TaskSwitcherWnd",
    "MultitaskingViewFrame",
    "ForegroundStaging",
    "Progman",
    "WorkerW",
}

WINDOW_SCAN_SKIP_TITLES = {
    "start",
    "search",
    "task view",
    "notification center",
    "quick settings",
    "program manager",
}

WINDOW_SCAN_SKIP_PROCESS_NAMES = {
    "startmenuexperiencehost.exe",
    "searchhost.exe",
    "shellexperiencehost.exe",
    "textinputhost.exe",
}


class FlowHotkeys:
    """Only register requested combinations. Win32 ties each one to its message thread."""
    def __init__(self, bindings):
        self.bindings = bindings
        self.stop = threading.Event()
        self.ready = threading.Event()
        self.conflicts = []
        self.latest = None
        self.lock = threading.Lock()
        self.thread = threading.Thread(target=self._run, daemon=True)
        self.thread.start()
        if not self.ready.wait(3):
            self.stop.set()
            raise RuntimeError("Flow shortcuts did not start")

    def _run(self):
        user = ctypes.windll.user32
        registered = {}
        try:
            for index, item in enumerate(self.bindings, 1):
                # MOD_NOREPEAT prevents repeated runs while the key is held.
                if user.RegisterHotKey(None, index, int(item["modifiers"]) | 0x4000, int(item["vk"])):
                    registered[index] = item["id"]
                else:
                    self.conflicts.append(item["id"])
            self.ready.set()
            msg = wintypes.MSG()
            while not self.stop.wait(0.025):
                while user.PeekMessageW(ctypes.byref(msg), None, 0x0312, 0x0312, 1):
                    if msg.wParam in registered:
                        with self.lock:
                            self.latest = (registered[msg.wParam], time.monotonic())
        finally:
            for index in registered:
                user.UnregisterHotKey(None, index)

    def take(self):
        with self.lock:
            event, self.latest = self.latest, None
        if event and time.monotonic() - event[1] < 0.8:
            return event[0]
        return None

    def close(self):
        self.stop.set()
        self.thread.join(2)


class DesktopAgent:
    def __init__(self):
        self.flow_hotkeys = None
        self._enable_dpi_awareness()
        self._configure_win32_api()
        auto.SetGlobalSearchTimeout(1.0)
        pyautogui.FAILSAFE = False
        pyautogui.PAUSE = 0.05
        self.node_cache = {}
        self.active_window_info = {}
        self.last_screenshot_info = {}
        self.last_virtual_bounds = self._virtual_desktop_bounds()
        self.pending_capture_bounds = None
        self.last_target_window_handle = 0
        self.last_target_window_info = {}
        self.last_launch_request = {}
        self.automation_topmost_window_handle = 0
        self.last_tree_truncated = False

    def run(self):
        eprint("Python bridge starting up. Waiting for JSON commands on stdin...")
        eprint("Scroll engine: native-feedback-v5 (portable targets; exact wheel counts; independent visual distance)")
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue

            cmd_id = None
            try:
                command = json.loads(line)
                cmd_id = command.get("id")
                action = command.get("action")

                if action == "ping":
                    self.send_response(cmd_id, success=True, data="pong")
                elif action == "flow_hotkeys":
                    bindings = command["payload"]["bindings"]
                    if self.flow_hotkeys and self.flow_hotkeys.bindings != bindings:
                        self.flow_hotkeys.close()
                        self.flow_hotkeys = None
                    if bindings and not self.flow_hotkeys:
                        self.flow_hotkeys = FlowHotkeys(bindings)
                    worker = self.flow_hotkeys
                    self.send_response(cmd_id, success=True, data={
                        "pressed": worker.take() if worker else None,
                        "conflicts": worker.conflicts if worker else [],
                    })
                elif action == "observe_flow_target":
                    self.send_response(cmd_id, success=True, data=self._observe_flow_target())
                elif action == "get_screen_state":
                    self.handle_get_screen_state(command)
                elif action == "explorer_location":
                    from window_tasks import explorer_location
                    self.send_response(cmd_id, success=True, data=explorer_location(
                        self, auto, pyautogui, command.get("payload") or {}))
                elif action == "select_files":
                    from window_tasks import select_files
                    self.send_response(cmd_id, success=True, data=select_files(
                        self, command.get("payload") or {}))
                elif action == "paint_rectangle":
                    from window_tasks import paint_rectangle
                    self.send_response(cmd_id, success=True, data=paint_rectangle(
                        self, auto, pyautogui, command.get("payload") or {}))
                elif action == "notepad_document":
                    from notepad_editor import notepad_request
                    self.send_response(cmd_id, success=True, data=notepad_request(
                        self, auto, command.get("payload") or {}))
                elif action == "execute_action":
                    self.handle_execute_action(command)
                elif action == "list_apps":
                    self.handle_list_apps(command)
                elif action == "open_app":
                    self.handle_open_app(command)
                elif action == "select_screen_region":
                    self.handle_select_screen_region(command)
                elif action == "template_match":
                    self.handle_template_match(command)
                elif action == "select_ui_element":
                    self.handle_select_ui_element(command)
                elif action in ("select_swipe_points", "select_scroll_points"):
                    self.handle_select_swipe_points(command)
                elif action == "select_click_point":
                    self.handle_select_click_point(command)
                elif action == "unlock_desktop":
                    self.handle_unlock_desktop(command)
                elif action == "provision_prelogin_identity":
                    self.handle_provision_prelogin_identity(command)
                elif action == "provision_prelogin_unlock":
                    self.handle_provision_prelogin_unlock(command)
                elif action == "delete_prelogin_unlock":
                    self.handle_delete_prelogin_unlock(command)
                elif action == "enumerate_children":
                    self.handle_enumerate_children(command)
                elif action == "preview_children":
                    self.handle_preview_children(command)
                elif action == "get_foreground_hwnd":
                    self.handle_get_foreground_hwnd(command)
                elif action == "focus_window":
                    self.handle_focus_window(command)
                else:
                    self.send_response(cmd_id, success=False, error=f"Unknown action: {action}")
            except Exception as exc:
                eprint(f"Error processing command {line}: {exc}")
                self.send_response(cmd_id, success=False, error=str(exc))

    def send_response(self, cmd_id, success, data=None, error=None):
        response = {"id": cmd_id, "success": success}
        if success and data is not None:
            response["data"] = data
        if not success and error:
            response["error"] = error

        sys.stdout.write(json.dumps(response) + "\n")
        sys.stdout.flush()

    def _observe_flow_target(self):
        # Background observations must not replace the node ids or launch
        # target in use by an interactive picker or a manual automation.
        saved = (self.node_cache, self.active_window_info, self.last_tree_truncated,
                 self.last_target_window_handle, self.last_target_window_info)
        try:
            self.node_cache = {}
            elements = self._get_accessibility_tree({"foregroundOnly": True})
            info = self.active_window_info
            hwnd = info.get("handle") or info.get("hwnd")
            if info.get("source") != "foreground" or (
                    sys.platform == "win32" and (not hwnd or not self._is_foreground_window(hwnd))):
                return {"elements": [], "observationComplete": False}
            return {"elements": elements, "observationComplete": not self.last_tree_truncated,
                    "activeWindowSource": "foreground", "activeWindowProcessId": info.get("processId")}
        finally:
            (self.node_cache, self.active_window_info, self.last_tree_truncated,
             self.last_target_window_handle, self.last_target_window_info) = saved

    def handle_get_screen_state(self, command):
        payload = command.get("payload", {})
        tier = payload.get("tier", "accessibilityOnly")
        eprint(f"Getting screen state with tier: {tier}")

        elements = self._get_accessibility_tree(payload)
        left, top, right, bottom = self._virtual_desktop_bounds()
        self.last_virtual_bounds = (left, top, right, bottom)
        screen_width = right - left + 1
        screen_height = bottom - top + 1
        mouse_x, mouse_y = pyautogui.position()
        screenshot = self._capture_screenshot(tier)

        data = {
            "elements": elements,
            "screenWidth": screen_width,
            "screenHeight": screen_height,
            "screenLeft": left,
            "screenTop": top,
            "mouseX": mouse_x,
            "mouseY": mouse_y,
            "elementTreeHash": self._hash_json(elements),
            "observationComplete": not self.last_tree_truncated,
            "activeWindowTitle": self.active_window_info.get("title"),
            "activeWindowClassName": self.active_window_info.get("className"),
            "activeWindowProcessId": self.active_window_info.get("processId"),
            "activeWindowHandle": self.active_window_info.get("handle"),
            "activeWindowSource": self.active_window_info.get("source"),
            "activeWindowIsSystemSurface": self.active_window_info.get("isSystemSurface"),
            "screenshotBase64": screenshot.get("base64"),
            "screenshotHash": screenshot.get("hash"),
            "screenshotWidth": screenshot.get("width"),
            "screenshotHeight": screenshot.get("height"),
            "screenshotSource": screenshot.get("source"),
            "screenshotError": screenshot.get("error"),
        }
        self.send_response(command.get("id"), success=True, data=data)

    def handle_list_apps(self, command):
        apps = self._list_installed_apps()
        self.send_response(command.get("id"), success=True, data={"apps": apps})

    def handle_open_app(self, command):
        if sys.platform != "win32":
            raise RuntimeError("Verified native app launch is currently supported on Windows only")
        name = str(command.get("payload", {}).get("appName") or "").strip()
        if not name:
            raise ValueError("open_app requires appName")
        # Windows may give a newly launched app focus before we activate it.
        # Release any earlier automation pin even on that fast path.
        self._release_automation_topmost()
        # Refresh per request so an installation/removal cannot leave stale identities.
        apps = discover_windows_apps()
        result = open_verified_app(
            name, apps,
            windows=lambda: self._snapshot_top_level_windows(include_minimized=True),
            activate=lambda hwnd: self._activate_window(
                hwnd, restore_if_minimized=True, persist_topmost=False),
            describe=self._describe_window, is_foreground=self._is_foreground_window,
        )
        window = result["window"]
        self.last_target_window_handle = int(window["hwnd"])
        self.last_target_window_info = window
        self.send_response(command.get("id"), success=True, data=result)

    def _require_input_focus(self, focus_id):
        # Check the actual control again at dispatch, after the Dart-side scan.
        if not focus_id:
            return
        control = self.node_cache.get(focus_id)
        hwnd = self.active_window_info.get("handle") or self.active_window_info.get("hwnd")
        if (control is None or not self._safe_attr(control, "HasKeyboardFocus", False)
                or not self._safe_attr(control, "IsEnabled", False)
                or self._safe_attr(control, "IsOffscreen", True)
                or (hwnd and not self._is_foreground_window(hwnd))):
            raise RuntimeError("Selected input field lost focus. Typing stopped.")

    def handle_execute_action(self, command):
        payload = command.get("payload", {})
        action_type = payload.get("type")
        started = time.monotonic()
        action_result = {}

        try:
            if action_type == "wait":
                requested = payload.get("durationMs")
                duration_ms = 1000 if requested is None else int(requested)
                if duration_ms < 0:
                    raise ValueError("Wait duration cannot be negative")
                time.sleep(min(duration_ms, 10000) / 1000.0)
            elif action_type in ("click", "double_click", "right_click"):
                clicks = 2 if action_type == "double_click" else 1
                button = "right" if action_type == "right_click" else payload.get("button") or "left"
                self._click(payload, clicks=clicks, button=button)
            elif action_type in ("drag", "touch_swipe", "wheel_swipe"):
                self._drag(payload)
            elif action_type == "type":
                text = payload.get("text")
                if not isinstance(text, str) or not text:
                    raise ValueError("Type requires nonempty text")
                if self._has_start_target(payload):
                    self._click(payload, clicks=1, button="left")
                    time.sleep(0.1)
                if payload.get("requiredFocusId"):
                    self._require_input_focus(payload["requiredFocusId"])
                if payload.get("replace"):
                    pyautogui.hotkey("ctrl", "a")
                    time.sleep(0.05)
                    if payload.get("requiredFocusId"):
                        self._require_input_focus(payload["requiredFocusId"])
                if (sys.platform == "win32" and payload.get("requiredFocusId")
                        and str(self.active_window_info.get("className")).lower() == "notepad"
                        and len(text) < 100):
                    self._type_notepad_text(text, payload["requiredFocusId"])
                else:
                    self._type_text(text)
            elif action_type == "scroll":
                action_result = self._scroll(payload)
            elif action_type in ("key_down", "key_up", "hotkey"):
                raw = payload.get("keys")
                if not isinstance(raw, list) or not raw or not all(isinstance(k, str) for k in raw):
                    raise ValueError("Keyboard action requires a list of keys")
                keys = [key.lower() for key in raw]
                mapping = getattr(getattr(pyautogui, "platformModule", None), "keyboardMapping", None)
                # Windows can list names for keys that have no virtual-key mapping.
                if any(key not in pyautogui.KEYBOARD_KEYS or
                       (isinstance(mapping, dict) and mapping.get(key) is None) for key in keys):
                    raise ValueError("Unknown keyboard key")
                held = []
                try:
                    if action_type == "hotkey":
                        expected = payload.get("requiredWindowHandle")
                        if expected is not None and not self._is_foreground_window(expected):
                            raise RuntimeError("The target window lost focus. Keyboard input stopped.")
                        if payload.get("requiredFocusId"):
                            self._require_input_focus(payload["requiredFocusId"])
                        pyautogui.hotkey(*keys)
                    elif action_type == "key_down":
                        for key in keys:
                            pyautogui.keyDown(key, _pause=False)
                            held.append(key)
                    else:
                        held = keys
                finally:
                    if action_type == "key_up" or len(held) != len(keys):
                        for key in reversed(held):
                            pyautogui.keyUp(key, _pause=False)
            elif action_type == "launch_app":
                self._launch_app(payload)
            elif action_type == "take_screenshot":
                result = self._take_screenshot(payload)
                mouse_x, mouse_y = pyautogui.position()
                self.send_response(command.get("id"), success=True, data={
                    "status": "executed",
                    "action": action_type,
                    "durationMs": int((time.monotonic() - started) * 1000),
                    "mouseX": mouse_x,
                    "mouseY": mouse_y,
                    "filepath": result.get("filepath"),
                    "verified": result.get("verified", False),
                    "sha256": result.get("sha256"),
                })
                return
            elif action_type == "done":
                eprint("Agent indicates task is complete.")
            else:
                raise ValueError(f"Unsupported action: {action_type}")

            mouse_x, mouse_y = pyautogui.position()
            self.send_response(command.get("id"), success=True, data={
                "status": "executed",
                "action": action_type,
                "durationMs": int((time.monotonic() - started) * 1000),
                "mouseX": mouse_x,
                "mouseY": mouse_y,
                **action_result,
            })
        except Exception as exc:
            eprint(f"Action execution error: {exc}")
            self.send_response(command.get("id"), success=False, error=str(exc))

    def _list_installed_apps(self):
        if sys.platform == "win32":
            return self._list_windows_apps()
        if sys.platform == "darwin":
            return self._list_macos_apps()
        return self._list_linux_apps()

    def _list_windows_apps(self):
        roots = []
        appdata = os.environ.get("APPDATA")
        programdata = os.environ.get("PROGRAMDATA")
        public = os.environ.get("PUBLIC")
        if appdata:
            roots.append(Path(appdata) / "Microsoft" / "Windows" / "Start Menu" / "Programs")
        if programdata:
            roots.append(Path(programdata) / "Microsoft" / "Windows" / "Start Menu" / "Programs")
        roots.append(Path.home() / "Desktop")
        if public:
            roots.append(Path(public) / "Desktop")

        apps = []
        seen = set()
        allowed = {".lnk", ".exe", ".bat", ".cmd", ".appref-ms", ".url"}
        blocked_words = ("uninstall", "readme", "help", "documentation")
        for root in roots:
            if not root.exists():
                continue
            try:
                candidates = root.rglob("*")
            except Exception:
                continue
            for path in candidates:
                try:
                    if not path.is_file() or path.suffix.lower() not in allowed:
                        continue
                    name = path.stem.strip()
                    if not name or name.lower().startswith(blocked_words):
                        continue
                    key = (name.lower(), str(path).lower())
                    if key in seen:
                        continue
                    seen.add(key)
                    apps.append({
                        "name": name,
                        "path": str(path),
                        "source": "startMenu" if "Start Menu" in str(path) else "desktop",
                    })
                except Exception:
                    continue

        apps.sort(key=lambda item: item["name"].lower())
        return apps[:750]

    def _list_macos_apps(self):
        apps = []
        seen = set()
        for root in (Path("/Applications"), Path.home() / "Applications"):
            if not root.exists():
                continue
            for path in root.glob("*.app"):
                name = path.stem.strip()
                key = str(path).lower()
                if name and key not in seen:
                    seen.add(key)
                    apps.append({"name": name, "path": str(path), "source": "applications"})
        apps.sort(key=lambda item: item["name"].lower())
        return apps

    def _list_linux_apps(self):
        apps = []
        seen = set()
        roots = [Path("/usr/share/applications"), Path.home() / ".local" / "share" / "applications"]
        for root in roots:
            if not root.exists():
                continue
            for path in root.glob("*.desktop"):
                try:
                    parsed = self._parse_desktop_file(path)
                    name = parsed.get("Name") or path.stem
                    exec_cmd = parsed.get("Exec") or str(path)
                    key = name.lower()
                    if name and key not in seen:
                        seen.add(key)
                        apps.append({"name": name, "path": exec_cmd, "source": "desktopFile"})
                except Exception:
                    continue
        apps.sort(key=lambda item: item["name"].lower())
        return apps

    def _parse_desktop_file(self, path):
        data = {}
        for raw_line in path.read_text(encoding="utf-8", errors="ignore").splitlines():
            line = raw_line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            if key in ("Name", "Exec") and key not in data:
                data[key] = value.strip()
        return data

    def _launch_app(self, payload):
        app_path = str(payload.get("appPath") or payload.get("path") or "").strip()
        app_name = str(payload.get("appName") or payload.get("text") or "").strip()
        before_windows = self._snapshot_top_level_windows(include_minimized=True)
        launched_path = app_path

        if app_path:
            self._launch_path(app_path)
        elif app_name:
            shortcut = self._find_windows_app_shortcut(app_name) if sys.platform == "win32" else None
            if shortcut:
                launched_path = shortcut
                eprint(f"launch_app: using shortcut for '{app_name}': {shortcut}")
                self._launch_path(shortcut)
            else:
                eprint(f"launch_app: no shortcut found for '{app_name}', using OS search")
                self._launch_by_search(app_name)
        else:
            raise ValueError("launch_app requires appPath or appName")

        self.last_launch_request = {
            "appName": app_name,
            "appPath": launched_path,
            "startedAt": time.time(),
        }

        if sys.platform == "win32":
            activated = self._wait_and_activate_launched_window(
                app_name=app_name,
                app_path=launched_path,
                before_windows=before_windows,
            )
            if activated:
                eprint(
                    "launch_app: activated "
                    f"hwnd={activated.get('hwnd')} title='{activated.get('title')}' "
                    f"class='{activated.get('className')}'"
                )
            else:
                eprint(f"launch_app: no target app window found for '{app_name or app_path}'")

    def _launch_path(self, app_path):
        if sys.platform == "win32":
            os.startfile(app_path)  # noqa: S606 - user-selected local shortcut/path
            return
        if sys.platform == "darwin":
            subprocess.Popen(["open", app_path])
            return
        command = app_path
        if app_path.endswith(".desktop") and Path(app_path).exists():
            command = self._parse_desktop_file(Path(app_path)).get("Exec") or app_path
        command = self._clean_desktop_exec(command)
        subprocess.Popen(command, shell=True)

    def _launch_by_search(self, app_name):
        if sys.platform == "darwin":
            pyautogui.hotkey("command", "space")
        elif sys.platform == "win32":
            pyautogui.hotkey("win")
        else:
            pyautogui.hotkey("alt", "f2")
        time.sleep(0.4)
        self._type_text(app_name)
        time.sleep(0.4)
        pyautogui.hotkey("enter")

    def _clean_desktop_exec(self, command):
        for token in ("%f", "%F", "%u", "%U", "%i", "%c", "%k"):
            command = command.replace(token, "")
        return command.strip()

    def _find_windows_app_shortcut(self, app_name):
        if sys.platform != "win32" or not app_name:
            return None

        target = self._normalize_window_text(app_name)
        scored = []
        for app in self._list_windows_apps():
            name = str(app.get("name") or "")
            path = str(app.get("path") or "")
            if not path:
                continue

            candidates = {name, Path(path).stem}
            score = 0
            for candidate in candidates:
                normalized = self._normalize_window_text(candidate)
                if not normalized:
                    continue
                if normalized == target:
                    score = max(score, 100)
                elif normalized.startswith(target) or target.startswith(normalized):
                    score = max(score, 80)
                elif len(target) >= 4 and target in normalized:
                    score = max(score, 65)

            if score > 0:
                scored.append((score, len(path), path))

        if not scored:
            return None
        scored.sort(key=lambda item: (-item[0], item[1], item[2].lower()))
        return scored[0][2]

    def _wait_and_activate_launched_window(self, app_name="", app_path="", before_windows=None, timeout=12.0):
        """Activate only the window that plausibly belongs to this launch."""
        if sys.platform != "win32":
            return None

        before_handles = {
            int(item.get("hwnd") or 0)
            for item in (before_windows or [])
            if item.get("hwnd")
        }
        deadline = time.time() + timeout
        best_seen = None

        while time.time() < deadline:
            candidates = self._rank_launch_windows(app_name, app_path, before_handles)
            if candidates:
                best_seen = candidates[0]
                if best_seen["score"] >= 55:
                    if self._activate_window(best_seen["hwnd"], restore_if_minimized=True):
                        self.last_target_window_handle = int(best_seen["hwnd"])
                        self.last_target_window_info = best_seen
                        return best_seen
            time.sleep(0.25)

        if best_seen and best_seen["score"] >= 35:
            if self._activate_window(best_seen["hwnd"], restore_if_minimized=True):
                self.last_target_window_handle = int(best_seen["hwnd"])
                self.last_target_window_info = best_seen
                return best_seen

        return None

    def _rank_launch_windows(self, app_name, app_path, before_handles):
        foreground = self._get_foreground_top_level_hwnd()
        candidates = []
        for info in self._snapshot_top_level_windows(include_minimized=True):
            hwnd = int(info.get("hwnd") or 0)
            if not hwnd:
                continue
            if not self._is_automation_target_window(hwnd, allow_minimized=True):
                continue

            hint_score = self._app_hint_score(info, app_name, app_path)
            is_new = hwnd not in before_handles
            score = hint_score
            if is_new:
                score += 60
            if foreground and hwnd == foreground:
                score += 20
            if info.get("title"):
                score += 5
            if not info.get("isMinimized"):
                score += 5

            if score >= 35 or (is_new and hint_score >= 0):
                item = dict(info)
                item["score"] = score
                item["hintScore"] = hint_score
                item["isNew"] = is_new
                candidates.append(item)

        candidates.sort(key=lambda item: item["score"], reverse=True)
        return candidates

    def _find_window_by_title(self, search_text):
        """Find a real app window whose title matches search_text."""
        if sys.platform != "win32":
            return None

        scored = []
        for info in self._snapshot_top_level_windows(include_minimized=True):
            hwnd = int(info.get("hwnd") or 0)
            if not self._is_automation_target_window(hwnd, allow_minimized=True):
                continue
            score = self._app_hint_score(info, search_text, "")
            if score > 0:
                scored.append((score, hwnd))
        if not scored:
            return None
        scored.sort(reverse=True)
        return scored[0][1]

    def _snapshot_top_level_windows(self, include_minimized=False):
        if sys.platform != "win32":
            return []

        user32 = ctypes.windll.user32
        hwnds = []

        def _enum_cb(hwnd, _):
            hwnd_int = self._hwnd_to_int(hwnd)
            if hwnd_int:
                hwnds.append(hwnd_int)
            return True

        WNDENUMPROC = ctypes.WINFUNCTYPE(ctypes.c_bool, wintypes.HWND, wintypes.LPARAM)
        user32.EnumWindows(WNDENUMPROC(_enum_cb), 0)

        windows = []
        for hwnd in hwnds:
            info = self._describe_window(hwnd)
            if not info:
                continue
            if info.get("isMinimized") and not include_minimized:
                continue
            windows.append(info)
        return windows

    def _select_accessibility_scan_root(self, desktop_root, payload):
        if sys.platform != "win32":
            control = auto.GetForegroundControl() or desktop_root
            try:
                top = control.GetTopLevelControl()
                if top:
                    control = top
            except Exception:
                pass
            return control, self._control_window_info(control, source="foreground")

        if payload.get("foregroundOnly"):
            hwnd = self._get_foreground_top_level_hwnd()
            if hwnd and self._is_automation_target_window(hwnd):
                control = self._control_from_hwnd(hwnd)
                if control:
                    info = self._describe_window(hwnd) or {}
                    return control, dict(info, handle=hwnd, source="foreground")
            return None, {}

        preferred_hwnd = self._coerce_hwnd(
            payload.get("windowHandle") or payload.get("hwnd")
        )
        preferred_app = str(
            payload.get("preferredAppName")
            or self.last_launch_request.get("appName")
            or ""
        ).strip()
        preferred_path = str(
            payload.get("preferredAppPath")
            or self.last_launch_request.get("appPath")
            or ""
        ).strip()
        prefer_last = bool(
            payload.get("preferLastLaunchedApp")
            or payload.get("preferLastTarget")
        )

        candidates = []
        if preferred_hwnd:
            candidates.append((preferred_hwnd, "preferred"))
        if prefer_last and self.last_target_window_handle:
            candidates.append((self.last_target_window_handle, "lastLaunchedApp"))

        if preferred_app:
            for ranked in self._rank_launch_windows(preferred_app, preferred_path, set()):
                if ranked.get("hintScore", 0) > 0:
                    candidates.append((ranked["hwnd"], "matchingApp"))
                    break

        foreground = self._get_foreground_top_level_hwnd()
        if foreground:
            candidates.append((foreground, "foreground"))
        if self.last_target_window_handle:
            candidates.append((self.last_target_window_handle, "lastTargetFallback"))

        seen = set()
        for hwnd, source in candidates:
            hwnd = self._root_hwnd(hwnd)
            if not hwnd or hwnd in seen:
                continue
            seen.add(hwnd)
            if not self._is_automation_target_window(hwnd):
                continue
            control = self._control_from_hwnd(hwnd)
            if control:
                info = self._describe_window(hwnd) or {}
                info["source"] = source
                info["isSystemSurface"] = False
                if source in ("foreground", "matchingApp", "lastLaunchedApp"):
                    self.last_target_window_handle = hwnd
                    self.last_target_window_info = info
                return control, info

        fallback = self._best_visible_app_window(preferred_app, preferred_path)
        if fallback:
            control = self._control_from_hwnd(fallback["hwnd"])
            if control:
                fallback["source"] = "visibleAppFallback"
                fallback["isSystemSurface"] = False
                self.last_target_window_handle = int(fallback["hwnd"])
                self.last_target_window_info = fallback
                return control, fallback

        return desktop_root, self._control_window_info(desktop_root, source="desktopFallback")

    def _best_visible_app_window(self, app_name="", app_path=""):
        best = None
        best_score = -1
        foreground = self._get_foreground_top_level_hwnd()
        for info in self._snapshot_top_level_windows(include_minimized=False):
            hwnd = int(info.get("hwnd") or 0)
            if not self._is_automation_target_window(hwnd):
                continue
            score = self._app_hint_score(info, app_name, app_path)
            if foreground and hwnd == foreground:
                score += 20
            if info.get("title"):
                score += 5
            area = int(info.get("width") or 0) * int(info.get("height") or 0)
            score += min(area / 1000000.0, 5)
            if score > best_score:
                best = dict(info)
                best["score"] = score
                best_score = score
        return best

    def _control_from_hwnd(self, hwnd):
        try:
            return auto.ControlFromHandle(int(hwnd))
        except Exception:
            return None

    def _control_window_info(self, control, source="foreground"):
        hwnd = self._coerce_hwnd(self._safe_attr(control, "NativeWindowHandle", 0))
        info = self._describe_window(hwnd) if hwnd else None
        if info:
            info["source"] = source
            info["isSystemSurface"] = self._is_system_surface_window(hwnd)
            return info
        return {
            "title": self._safe_attr(control, "Name", ""),
            "className": self._safe_attr(control, "ClassName", ""),
            "processId": self._safe_attr(control, "ProcessId", 0),
            "handle": hwnd,
            "hwnd": hwnd,
            "source": source,
            "isSystemSurface": False,
        }

    def _describe_window(self, hwnd):
        hwnd = self._root_hwnd(hwnd)
        if not hwnd:
            return None
        title = self._get_window_text(hwnd)
        class_name = self._get_window_class_name(hwnd)
        pid = self._get_window_process_id(hwnd)
        process_path = self._get_process_path(pid) if pid else ""
        rect = self._get_window_rect(hwnd)
        return {
            "hwnd": int(hwnd),
            "handle": int(hwnd),
            "title": title,
            "className": class_name,
            "processId": pid,
            "processPath": process_path,
            "processName": Path(process_path).name if process_path else "",
            "isMinimized": bool(ctypes.windll.user32.IsIconic(int(hwnd))),
            "isVisible": bool(ctypes.windll.user32.IsWindowVisible(int(hwnd))),
            "isCloaked": self._is_cloaked_window(hwnd),
            "left": rect[0],
            "top": rect[1],
            "right": rect[2],
            "bottom": rect[3],
            "width": max(0, rect[2] - rect[0]),
            "height": max(0, rect[3] - rect[1]),
            "isSystemSurface": self._is_system_surface_info(title, class_name, process_path),
        }

    def _is_automation_target_window(self, hwnd, allow_minimized=False):
        hwnd = self._root_hwnd(hwnd)
        if not hwnd:
            return False
        user32 = ctypes.windll.user32
        try:
            if not user32.IsWindow(int(hwnd)):
                return False
            if not user32.IsWindowVisible(int(hwnd)):
                return False
            if self._is_cloaked_window(hwnd):
                return False
            info = self._describe_window(hwnd)
            if not info or info.get("isSystemSurface"):
                return False
            if user32.IsIconic(int(hwnd)):
                return bool(allow_minimized)
            left, top, right, bottom = self._get_window_rect(hwnd)
            width = right - left
            height = bottom - top
            if width < 80 or height < 80:
                return False
            v_left, v_top, v_right, v_bottom = self._virtual_desktop_bounds()
            return right > v_left and left < v_right and bottom > v_top and top < v_bottom
        except Exception:
            return False

    def _is_system_surface_window(self, hwnd):
        hwnd = self._root_hwnd(hwnd)
        if not hwnd:
            return True
        title = self._get_window_text(hwnd)
        class_name = self._get_window_class_name(hwnd)
        pid = self._get_window_process_id(hwnd)
        process_path = self._get_process_path(pid) if pid else ""
        return self._is_system_surface_info(title, class_name, process_path)

    def _is_system_surface_info(self, title, class_name, process_path):
        class_name = str(class_name or "")
        title_lower = str(title or "").strip().lower()
        process_name = Path(str(process_path or "")).name.lower()

        if class_name in WINDOW_SCAN_SKIP_CLASSES:
            return True
        if title_lower in WINDOW_SCAN_SKIP_TITLES:
            return True
        if process_name in WINDOW_SCAN_SKIP_PROCESS_NAMES:
            return True
        if "autonion agent" in title_lower:
            return True
        return False

    def _activate_window(self, hwnd, restore_if_minimized=False, *, persist_topmost=True):
        hwnd = self._root_hwnd(hwnd)
        if not hwnd or not self._is_automation_target_window(hwnd, allow_minimized=restore_if_minimized):
            return False
        user32 = ctypes.windll.user32
        hwnd = int(hwnd)
        if user32.IsIconic(hwnd):
            if not restore_if_minimized:
                return False
            user32.ShowWindow(hwnd, 9)  # SW_RESTORE
            time.sleep(0.1)
        else:
            user32.ShowWindow(hwnd, 5)  # SW_SHOW

        self._allow_foreground_activation()
        user32.BringWindowToTop(hwnd)
        # Alt can activate the destination's menu key tips even when UIA
        # reports a focused document. Use the attached-thread fallback below.
        user32.SetForegroundWindow(hwnd)
        activated = self._is_foreground_window(hwnd)

        if not activated:
            current_thread = self._get_current_thread_id()
            target_thread = self._get_window_thread_id(hwnd)
            foreground = self._get_foreground_top_level_hwnd()
            foreground_thread = self._get_window_thread_id(foreground)
            attached_threads = []

            try:
                for thread_id in (foreground_thread, target_thread):
                    if (
                        thread_id
                        and current_thread
                        and thread_id != current_thread
                        and thread_id not in attached_threads
                    ):
                        if user32.AttachThreadInput(current_thread, thread_id, True):
                            attached_threads.append(thread_id)

                self._allow_foreground_activation()
                user32.BringWindowToTop(hwnd)
                user32.SetActiveWindow(hwnd)
                user32.SetFocus(hwnd)
                user32.SetForegroundWindow(hwnd)
                activated = self._is_foreground_window(hwnd)
            finally:
                for thread_id in reversed(attached_threads):
                    try:
                        user32.AttachThreadInput(current_thread, thread_id, False)
                    except Exception:
                        pass

        if not self._is_foreground_window(hwnd):
            # Windows sometimes defers the foreground request. If the
            # standard activation paths failed, suppress Alt's menu gesture
            # with Ctrl before retrying. Never release a user's held keys.
            if not any(user32.GetAsyncKeyState(k) & 0x8000 for k in (0x10, 0x11, 0x12)):
                pyautogui.hotkey("alt", "ctrl")
                user32.SetForegroundWindow(hwnd)
        frontmost = self._raise_window_to_front(hwnd, allow_persist_topmost=persist_topmost)
        foreground = self._is_foreground_window(hwnd)
        kept_topmost = self.automation_topmost_window_handle == hwnd
        eprint(
            "activate_window: "
            f"hwnd={hwnd} foreground={foreground} frontmost={frontmost} "
            f"keptTopmost={kept_topmost}"
        )
        return foreground or frontmost

    def _allow_foreground_activation(self):
        try:
            ctypes.windll.user32.AllowSetForegroundWindow(0xFFFFFFFF)  # ASFW_ANY
        except Exception:
            pass

    def _get_current_thread_id(self):
        if sys.platform != "win32":
            return 0
        try:
            return int(ctypes.windll.kernel32.GetCurrentThreadId())
        except Exception:
            return 0

    def _get_window_thread_id(self, hwnd):
        hwnd = self._coerce_hwnd(hwnd)
        if not hwnd or sys.platform != "win32":
            return 0
        try:
            return int(ctypes.windll.user32.GetWindowThreadProcessId(int(hwnd), None))
        except Exception:
            return 0

    def _is_foreground_window(self, hwnd):
        hwnd = self._root_hwnd(hwnd)
        if not hwnd or sys.platform != "win32":
            return False
        return self._get_foreground_top_level_hwnd() == int(hwnd)

    def _raise_window_to_front(self, hwnd, allow_persist_topmost=True):
        if sys.platform != "win32":
            return False
        try:
            user32 = ctypes.windll.user32
            hwnd = int(hwnd)
            flags = 0x0001 | 0x0002 | 0x0040  # NOSIZE | NOMOVE | SHOWWINDOW
            self._release_automation_topmost(except_hwnd=hwnd)
            user32.SetWindowPos(hwnd, 0, 0, 0, 0, 0, flags)  # HWND_TOP
            user32.SetWindowPos(hwnd, -1, 0, 0, 0, 0, flags)  # HWND_TOPMOST
            user32.SetWindowPos(hwnd, -2, 0, 0, 0, 0, flags)  # HWND_NOTOPMOST
            user32.BringWindowToTop(hwnd)
            if self._is_window_frontmost(hwnd):
                if self.automation_topmost_window_handle == hwnd:
                    self.automation_topmost_window_handle = 0
                return True

            if allow_persist_topmost:
                user32.SetWindowPos(hwnd, -1, 0, 0, 0, 0, flags)  # HWND_TOPMOST
                user32.BringWindowToTop(hwnd)
                self.automation_topmost_window_handle = hwnd
                return self._is_window_frontmost(hwnd)
        except Exception as exc:
            eprint(f"raise_window_to_front failed for hwnd={hwnd}: {exc}")
        return False

    def _release_automation_topmost(self, except_hwnd=0):
        previous = self._coerce_hwnd(self.automation_topmost_window_handle)
        except_hwnd = self._coerce_hwnd(except_hwnd)
        if not previous or previous == except_hwnd or sys.platform != "win32":
            return
        try:
            user32 = ctypes.windll.user32
            if user32.IsWindow(int(previous)):
                flags = 0x0001 | 0x0002  # NOSIZE | NOMOVE
                user32.SetWindowPos(int(previous), -2, 0, 0, 0, 0, flags)  # HWND_NOTOPMOST
        except Exception:
            pass
        self.automation_topmost_window_handle = 0

    def _is_window_frontmost(self, hwnd):
        hwnd = self._root_hwnd(hwnd)
        if not hwnd or sys.platform != "win32":
            return False
        try:
            user32 = ctypes.windll.user32
            current = user32.GetTopWindow(0)
            seen = set()
            seen_roots = set()
            while current:
                current_int = self._hwnd_to_int(current)
                if not current_int or current_int in seen:
                    break
                seen.add(current_int)
                root = self._root_hwnd(current_int)
                if root and root not in seen_roots:
                    seen_roots.add(root)
                    if root == int(hwnd):
                        return True
                    if self._is_automation_target_window(root):
                        return False
                current = user32.GetWindow(current_int, 2)  # GW_HWNDNEXT
        except Exception:
            pass
        return False

    def _app_hint_score(self, info, app_name="", app_path=""):
        score = 0
        title = str(info.get("title") or "")
        process_name = str(info.get("processName") or "")
        process_path = str(info.get("processPath") or "")
        path_stem = Path(str(app_path or "")).stem

        if app_name:
            score = max(score, self._text_hint_score(title, app_name))
            score = max(score, self._text_hint_score(process_name, app_name))
        if path_stem:
            score = max(score, self._text_hint_score(title, path_stem))
            score = max(score, self._text_hint_score(process_name, path_stem))
        if app_path and process_path and Path(app_path).suffix.lower() == ".exe":
            try:
                if Path(app_path).resolve().as_posix().lower() == Path(process_path).resolve().as_posix().lower():
                    score = max(score, 90)
            except Exception:
                if str(app_path).lower() == process_path.lower():
                    score = max(score, 90)
        return score

    def _text_hint_score(self, text, hint):
        text = str(text or "")
        hint = str(hint or "")
        if not text or not hint:
            return 0

        text_tokens = re.findall(r"[a-z0-9]+", text.lower())
        hint_tokens = re.findall(r"[a-z0-9]+", hint.lower())
        if not hint_tokens:
            return 0

        normalized_text = self._normalize_window_text(text)
        normalized_hint = self._normalize_window_text(hint)
        if normalized_text == normalized_hint:
            return 70

        if len(normalized_hint) <= 3:
            return 45 if normalized_hint in text_tokens else 0

        if all(token in text_tokens for token in hint_tokens):
            return 60
        if normalized_hint in normalized_text:
            return 45
        if normalized_text in normalized_hint:
            return 35
        return 0

    def _normalize_window_text(self, value):
        return "".join(ch for ch in str(value or "").lower() if ch.isalnum())

    def _get_foreground_top_level_hwnd(self):
        if sys.platform != "win32":
            return 0
        try:
            hwnd = ctypes.windll.user32.GetForegroundWindow()
            return self._root_hwnd(hwnd)
        except Exception:
            return 0

    def _root_hwnd(self, hwnd):
        hwnd = self._coerce_hwnd(hwnd)
        if not hwnd or sys.platform != "win32":
            return hwnd
        try:
            root = ctypes.windll.user32.GetAncestor(int(hwnd), 2)  # GA_ROOT
            return self._hwnd_to_int(root) or hwnd
        except Exception:
            return hwnd

    def _coerce_hwnd(self, value):
        if value is None:
            return 0
        try:
            return self._hwnd_to_int(value)
        except Exception:
            try:
                return int(str(value), 0)
            except Exception:
                return 0

    def _hwnd_to_int(self, value):
        raw = getattr(value, "value", value)
        return int(raw or 0)

    def _get_window_text(self, hwnd):
        try:
            user32 = ctypes.windll.user32
            length = user32.GetWindowTextLengthW(int(hwnd))
            if length <= 0:
                return ""
            buf = ctypes.create_unicode_buffer(length + 1)
            user32.GetWindowTextW(int(hwnd), buf, length + 1)
            return buf.value
        except Exception:
            return ""

    def _get_window_class_name(self, hwnd):
        try:
            buf = ctypes.create_unicode_buffer(256)
            ctypes.windll.user32.GetClassNameW(int(hwnd), buf, 256)
            return buf.value
        except Exception:
            return ""

    def _get_window_process_id(self, hwnd):
        try:
            pid = wintypes.DWORD(0)
            ctypes.windll.user32.GetWindowThreadProcessId(int(hwnd), ctypes.byref(pid))
            return int(pid.value)
        except Exception:
            return 0

    def _get_process_path(self, pid):
        if not pid or sys.platform != "win32":
            return ""
        try:
            kernel32 = ctypes.windll.kernel32
            kernel32.OpenProcess.restype = wintypes.HANDLE
            handle = kernel32.OpenProcess(0x1000, False, int(pid))  # PROCESS_QUERY_LIMITED_INFORMATION
            if not handle:
                return ""
            try:
                size = wintypes.DWORD(32768)
                buf = ctypes.create_unicode_buffer(size.value)
                if kernel32.QueryFullProcessImageNameW(handle, 0, buf, ctypes.byref(size)):
                    return buf.value
            finally:
                kernel32.CloseHandle(handle)
        except Exception:
            pass
        return ""

    def _get_window_rect(self, hwnd):
        class RECT(ctypes.Structure):
            _fields_ = [
                ("left", wintypes.LONG),
                ("top", wintypes.LONG),
                ("right", wintypes.LONG),
                ("bottom", wintypes.LONG),
            ]

        rect = RECT()
        try:
            if ctypes.windll.user32.GetWindowRect(int(hwnd), ctypes.byref(rect)):
                return int(rect.left), int(rect.top), int(rect.right), int(rect.bottom)
        except Exception:
            pass
        return 0, 0, 0, 0

    def _is_cloaked_window(self, hwnd):
        try:
            value = ctypes.c_int(0)
            result = ctypes.windll.dwmapi.DwmGetWindowAttribute(
                int(hwnd),
                14,  # DWMWA_CLOAKED
                ctypes.byref(value),
                ctypes.sizeof(value),
            )
            return result == 0 and value.value != 0
        except Exception:
            return False

    @staticmethod
    def _selection_state(control):
        # Report only range coverage, never the selected content.
        try:
            if control.IsPassword:
                return None
            pattern = control.GetTextPattern()
            ranges = pattern.GetSelection()
            if not ranges or not ranges[0].GetText(1):
                return "none"
            if len(ranges) == 1 and ranges[0].Compare(pattern.DocumentRange):
                return "all"
            return "partial"
        except Exception:
            return None

    def _get_accessibility_tree(self, payload=None):
        """Walk the UIA tree and return actionable elements safely.

        Runtime flows can request the last launched app as the scan root.
        Shell surfaces such as the taskbar, Start, and Search are never used
        as scan roots because their UIA children can collide with app UI.
        """
        payload = payload or {}
        self.node_cache.clear()
        self.active_window_info = {}
        elements = []
        node_id_counter = 0
        scan_deadline = time.monotonic() + 6.0
        # Chrome may nest a page below several layers of browser UI. A
        # truncated observation cannot establish absence to re-arm a trigger.
        # Retain the same node and time budgets and the picker's depth limit.
        max_depth = 32 if payload.get("foregroundOnly") else 14
        self.last_tree_truncated = False

        root = auto.GetRootControl()
        scan_root, scan_info = self._select_accessibility_scan_root(root, payload)
        if not scan_root and payload.get("foregroundOnly"):
            self.last_tree_truncated = True
            return []
        if not scan_root:
            scan_root = root
            scan_info = self._control_window_info(root, source="desktopFallback")

        self.active_window_info = scan_info
        window_title = self.active_window_info.get("title", "")
        window_class_name = self.active_window_info.get("className", "")
        window_handle = self.active_window_info.get("handle") or self.active_window_info.get("hwnd")
        window_is_system_surface = bool(self.active_window_info.get("isSystemSurface", False))

        clickable_types = self._control_type_set([
            "ButtonControl",
            "MenuItemControl",
            "TabItemControl",
            "HyperlinkControl",
            "ListItemControl",
            "CheckBoxControl",
            "RadioButtonControl",
            "TreeItemControl",
            "DataItemControl",
            "SplitButtonControl",
        ])
        focusable_types = self._control_type_set([
            "EditControl",
            "ComboBoxControl",
            "DocumentControl",
        ])
        canvas_like_types = self._control_type_set([
            "PaneControl",
            "CustomControl",
            "ImageControl",
            "DocumentControl",
        ])

        def walk(control, depth, path="0"):
            nonlocal node_id_counter
            if not control:
                return
            if depth > max_depth or node_id_counter >= 350 or time.monotonic() >= scan_deadline:
                self.last_tree_truncated = True
                return

            try:
                rect = control.BoundingRectangle
                if rect.width() > 0 and rect.height() > 0:
                    control_type = control.ControlType
                    is_clickable = control_type in clickable_types
                    is_focusable = control_type in focusable_types
                    is_canvas_like = (
                        control_type in canvas_like_types
                        and rect.width() >= 120
                        and rect.height() >= 120
                    )

                    name = self._truncate(self._safe_attr(control, "Name", ""))
                    value = ""
                    focused = bool(self._safe_attr(control, "HasKeyboardFocus", False))
                    password = self._safe_attr(control, "IsPassword", False)
                    # Plain documents, static text and focused buttons are not inputs.
                    editable = control_type == auto.ControlType.EditControl
                    try:
                        value_pattern = None if password else control.GetValuePattern()
                        if value_pattern:
                            if is_focusable:
                                editable = not value_pattern.IsReadOnly
                            value = self._truncate(value_pattern.Value)
                    except Exception:
                        pass
                    # In a tabbed editor, titles are not evidence of the
                    # active document's contents. RichEdit often exposes
                    # TextPattern instead of ValuePattern.
                    if focused and not password and not value and is_focusable:
                        try:
                            content = control.GetTextPattern().DocumentRange.GetText(101)
                            value = self._truncate(content)
                        except Exception:
                            pass

                    if name or value or is_clickable or is_focusable or is_canvas_like:
                        is_clickable = is_clickable or is_canvas_like
                        node_id = f"node_{node_id_counter}"
                        node_id_counter += 1
                        automation_id = self._safe_attr(control, "AutomationId", "")
                        class_name = self._safe_attr(control, "ClassName", "")
                        framework_id = self._safe_attr(control, "FrameworkId", "")
                        process_id = self._safe_attr(control, "ProcessId", 0)
                        stable_id = self._stable_id(
                            control=control,
                            rect=rect,
                            path=path,
                            name=name,
                            automation_id=automation_id,
                            class_name=class_name,
                        )

                        self.node_cache[node_id] = control
                        self.node_cache[stable_id] = control
                        selection = self._selection_state(control) if focused else None

                        elements.append({
                            "id": node_id,
                            "stableId": stable_id,
                            "name": name,
                            "role": self._get_role_name(control_type),
                            "type": str(control_type),
                            "automationId": automation_id,
                            "className": class_name,
                            "frameworkId": framework_id,
                            "processId": process_id,
                            "hierarchyPath": path,
                            "windowTitle": window_title,
                            "windowClassName": window_class_name,
                            "windowHandle": window_handle,
                            "isSystemSurface": window_is_system_surface,
                            "boundingBox": {
                                "x": rect.left,
                                "y": rect.top,
                                "width": rect.width(),
                                "height": rect.height(),
                            },
                            "isClickable": is_clickable,
                            "isKeyboardFocusable": is_focusable,
                            "isEditable": editable,
                            "isEnabled": bool(self._safe_attr(control, "IsEnabled", True)),
                            "isFocused": focused,
                            **({"selection": selection} if selection is not None else {}),
                            "isOffscreen": bool(self._safe_attr(control, "IsOffscreen", False)),
                            "value": value,
                        })
            except Exception:
                pass

            try:
                children = control.GetChildren()
            except Exception:
                children = []

            for index, child in enumerate(children):
                walk(child, depth + 1, f"{path}/{index}")

        walk(scan_root, 0)
        return elements

    def _click(self, payload, clicks=1, button="left"):
        self._prepare_mouse_action_window(payload)
        x, y = self._resolve_point(payload)
        pyautogui.moveTo(x, y, duration=0.12)
        pyautogui.click(x=x, y=y, clicks=clicks, interval=0.05, button=button)

    def _configure_win32_api(self):
        if sys.platform != "win32":
            return
        try:
            user32 = ctypes.windll.user32
            user32.GetForegroundWindow.restype = wintypes.HWND
            user32.GetAncestor.argtypes = [wintypes.HWND, ctypes.c_uint]
            user32.GetAncestor.restype = wintypes.HWND
            user32.GetTopWindow.argtypes = [wintypes.HWND]
            user32.GetTopWindow.restype = wintypes.HWND
            user32.GetWindow.argtypes = [wintypes.HWND, ctypes.c_uint]
            user32.GetWindow.restype = wintypes.HWND
            user32.GetWindowTextLengthW.argtypes = [wintypes.HWND]
            user32.GetWindowTextW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
            user32.GetClassNameW.argtypes = [wintypes.HWND, wintypes.LPWSTR, ctypes.c_int]
            user32.GetWindowThreadProcessId.argtypes = [wintypes.HWND, ctypes.POINTER(wintypes.DWORD)]
            user32.GetWindowThreadProcessId.restype = wintypes.DWORD
            user32.IsWindow.argtypes = [wintypes.HWND]
            user32.IsWindowVisible.argtypes = [wintypes.HWND]
            user32.IsIconic.argtypes = [wintypes.HWND]
            user32.ShowWindow.argtypes = [wintypes.HWND, ctypes.c_int]
            user32.BringWindowToTop.argtypes = [wintypes.HWND]
            user32.BringWindowToTop.restype = wintypes.BOOL
            user32.SetForegroundWindow.argtypes = [wintypes.HWND]
            user32.SetForegroundWindow.restype = wintypes.BOOL
            user32.SetActiveWindow.argtypes = [wintypes.HWND]
            user32.SetActiveWindow.restype = wintypes.HWND
            user32.SetFocus.argtypes = [wintypes.HWND]
            user32.SetFocus.restype = wintypes.HWND
            user32.AttachThreadInput.argtypes = [wintypes.DWORD, wintypes.DWORD, wintypes.BOOL]
            user32.AttachThreadInput.restype = wintypes.BOOL
            user32.AllowSetForegroundWindow.argtypes = [wintypes.DWORD]
            user32.AllowSetForegroundWindow.restype = wintypes.BOOL
            user32.SetWindowPos.argtypes = [
                wintypes.HWND,
                wintypes.HWND,
                ctypes.c_int,
                ctypes.c_int,
                ctypes.c_int,
                ctypes.c_int,
                ctypes.c_uint,
            ]
            user32.SetWindowPos.restype = wintypes.BOOL
            user32.GetWindowRect.argtypes = [wintypes.HWND, ctypes.c_void_p]
            ctypes.windll.kernel32.GetCurrentThreadId.restype = wintypes.DWORD
        except Exception:
            pass

    def _enable_dpi_awareness(self):
        if sys.platform != "win32":
            return
        try:
            ctypes.windll.shcore.SetProcessDpiAwareness(2)
        except Exception:
            try:
                ctypes.windll.user32.SetProcessDPIAware()
            except Exception:
                pass

    def _drag(self, payload):
        permit = payload.get("swipePermit")
        def check():
            if permit and not os.path.isdir(permit):
                raise InterruptedError("Swipe stopped")

        check()
        mode = payload.get("type", "drag")
        duration = payload.get("durationMs")
        duration = 350 if duration is None else int(duration)
        if permit and not 100 <= duration <= 5000:
            raise ValueError("Swipe duration must be 100–5000 ms")
        duration = max(100, min(duration, 5000)) / 1000
        if permit and payload.get("x") is None:
            if any(payload.get(k) is not None for k in ("y", "endX", "endY")):
                raise ValueError("Incomplete swipe coordinates")
            width, height = pyautogui.size()
            dx, dy = {"up": (0, -1), "down": (0, 1), "left": (-1, 0),
                      "right": (1, 0)}[payload["direction"]]
            distance = int(payload["amount"])
            if distance <= 0:
                raise ValueError("Swipe distance must be positive")
            x, y = width // 2, height // 2
            payload = dict(payload, x=x, y=y, endX=x + dx * distance,
                           endY=y + dy * distance)
        points = self._resolve_drag_path(payload)
        if all(p == points[0] for p in points):
            raise ValueError("Swipe Start and End must be different")
        # A screen-picked swipe must not bring a previously inspected app
        # over the coordinates the user selected.
        if not permit:
            self._prepare_mouse_action_window(payload)
        check()
        self._native_drag(points, payload.get("button") or "left", duration, mode, check)

    @staticmethod
    def _scroll_position(pattern, horizontal):
        value = float(pattern.HorizontalScrollPercent if horizontal else pattern.VerticalScrollPercent)
        if not math.isfinite(value) or not 0 <= value <= 100:
            raise ValueError("The application does not expose a valid scroll position")
        return value

    def _find_scroll_container(self, x, y, horizontal, hwnd):
        """Find the closest scrollable UIA ancestor, staying in the target window."""
        try:
            control = auto.ControlFromPoint(int(x), int(y))
            for _ in range(24):
                if control is None:
                    break
                handle = int(control.NativeWindowHandle or 0)
                if handle and hwnd and self._root_hwnd(handle) != hwnd:
                    break
                try:
                    pattern = control.GetPattern(auto.PatternId.ScrollPattern)
                    scrollable = pattern and (pattern.HorizontallyScrollable if horizontal else pattern.VerticallyScrollable)
                    if scrollable:
                        before = self._scroll_position(pattern, horizontal)
                        return {"pattern": pattern, "control": control, "before": before,
                                "container": str(control.Name or control.ControlTypeName or "Scroll area")[:160]}
                except Exception:
                    pass  # Some providers expose a pattern but cannot read it.
                if handle and hwnd and handle == hwnd:
                    break
                control = control.GetParentControl()
        except Exception as exc:
            eprint(f"Scroll accessibility inspection unavailable: {exc}")
        return None

    def _wait_scroll_position(self, pattern, horizontal, before, require_settled=False, settle_tolerance=0.001):
        """Allow smooth scrolling to settle, with a bounded observation window."""
        last = before
        stable = 0
        for _ in range(10):
            time.sleep(0.08)
            current = self._scroll_position(pattern, horizontal)
            stable = stable + 1 if abs(current - last) < settle_tolerance else 0
            last = current
            if abs(current - before) > settle_tolerance and stable >= 2:
                break
        if require_settled and stable < 2:
            raise RuntimeError("The app's scroll position did not settle before the observation deadline")
        return last

    @staticmethod
    def _scroll_control_identity(control):
        try:
            return list(control.GetRuntimeId())
        except Exception:
            return None

    def _capture_scroll_binding(self, x, y, horizontal=False):
        """Bind newly picked markers to a live window and accessible panel."""
        user32 = ctypes.windll.user32
        user32.WindowFromPoint.argtypes = [wintypes.POINT]
        user32.WindowFromPoint.restype = wintypes.HWND
        hwnd = self._root_hwnd(user32.WindowFromPoint(wintypes.POINT(round(x), round(y))))
        if not hwnd or not self._is_automation_target_window(hwnd):
            raise RuntimeError("The scroll markers must be inside the target application")
        info = self._describe_window(hwnd)
        left, top, right, bottom = self._get_window_rect(hwnd)
        binding = {"hwnd": int(hwnd), "processId": self._get_window_process_id(hwnd),
                   "processName": info.get("processName", ""), "windowClass": self._get_window_class_name(hwnd),
                   "windowRect": {"left": left, "top": top, "right": right, "bottom": bottom},
                   "point": {"xRatio": (x - left) / max(1, right - left),
                             "yRatio": (y - top) / max(1, bottom - top)}}
        target = self._find_scroll_container(x, y, horizontal, hwnd)
        panel = target["control"] if target else None
        if panel is None:
            try:
                panel = auto.ControlFromPoint(round(x), round(y))
                for _ in range(16):
                    rect = panel.BoundingRectangle
                    if (rect.width() >= 100 and rect.height() >= 100
                            and panel.ControlTypeName in ("PaneControl", "DocumentControl", "ListControl",
                                                          "TreeControl", "DataGridControl", "WindowControl")):
                        break
                    panel = panel.GetParentControl()
                    if panel is None:
                        break
            except Exception:
                panel = None
        if panel is not None:
            try:
                rect = panel.BoundingRectangle
                binding["panel"] = {"runtimeId": self._scroll_control_identity(panel),
                                    "automationId": str(panel.AutomationId or ""),
                                    "name": str(panel.Name or ""),
                                    "controlType": str(panel.ControlTypeName or ""),
                                    "bounds": {"left": rect.left - left, "top": rect.top - top,
                                               "right": rect.right - left, "bottom": rect.bottom - top}}
            except Exception:
                pass
        return binding

    def _validate_scroll_binding(self, binding, x, y, window_rect=None):
        """Never dispatch the next batch to a replacement/covered window."""
        hwnd = int(binding["hwnd"])
        user32 = ctypes.windll.user32
        if (not user32.IsWindow(hwnd)
                or self._get_window_process_id(hwnd) != int(binding["processId"])
                or self._get_window_class_name(hwnd) != binding.get("windowClass")):
            raise RuntimeError("The selected scroll window was closed or replaced. Pick its markers again.")
        if window_rect and tuple(self._get_window_rect(hwnd)) != tuple(window_rect):
            raise RuntimeError("The scroll window moved or resized during scrolling")
        if not self._is_foreground_window(hwnd):
            raise RuntimeError("The selected scroll window lost focus")
        if self._root_hwnd(user32.WindowFromPoint(wintypes.POINT(round(x), round(y)))) != hwnd:
            raise RuntimeError("Another window covers the selected scroll point")
        saved_panel = binding.get("panel") or {}
        panel_id = saved_panel.get("runtimeId")
        if saved_panel:
            control = auto.ControlFromPoint(round(x), round(y))
            matches = []
            for _ in range(24):
                if control is None:
                    break
                current_id = self._scroll_control_identity(control)
                saved_bounds = saved_panel.get("bounds")
                bounds_match = False
                if saved_bounds and window_rect:
                    bounds = control.BoundingRectangle
                    actual = (bounds.left, bounds.top, bounds.right, bounds.bottom)
                    expected = (
                        window_rect[0] + saved_bounds["left"],
                        window_rect[1] + saved_bounds["top"],
                        window_rect[0] + saved_bounds["right"],
                        window_rect[1] + saved_bounds["bottom"],
                    )
                    bounds_match = all(abs(a - b) <= 2 for a, b in zip(actual, expected))

                if current_id == panel_id and panel_id is not None:
                    if saved_bounds and not bounds_match:
                        raise RuntimeError("The selected scroll panel moved or resized. Pick its markers again.")
                    return

                current_type = str(control.ControlTypeName or "")
                current_automation_id = str(control.AutomationId or "")
                current_name = str(control.Name or "")
                stable_identity_match = (
                    (saved_panel.get("automationId") and
                     current_automation_id == saved_panel.get("automationId")) or
                    (saved_panel.get("name") and current_name == saved_panel.get("name"))
                )
                if (stable_identity_match and bounds_match and
                        current_type == saved_panel.get("controlType")):
                    matches.append((control, current_id))
                if int(control.NativeWindowHandle or 0) == hwnd:
                    break
                control = control.GetParentControl()
            if len(matches) == 1:
                saved_panel["runtimeId"] = matches[0][1]
                eprint("Scroll panel runtime ID refreshed using its saved accessibility identity and bounds")
                return
            raise RuntimeError("The selected scroll panel changed. Pick its markers again.")

    def _prepare_scroll_target(self, payload):
        binding = payload.get("scrollTarget")
        if binding is not None:
            try:
                valid = (isinstance(binding, dict) and int(binding["hwnd"]) > 0
                         and int(binding["processId"]) > 0
                         and isinstance(binding["windowClass"], str)
                         and all(math.isfinite(float(binding["point"][key]))
                                 and 0 <= float(binding["point"][key]) <= 1
                                 for key in ("xRatio", "yRatio"))
                         and all(math.isfinite(float(binding["windowRect"][key]))
                                 for key in ("left", "top", "right", "bottom")))
            except (KeyError, TypeError, ValueError, OverflowError):
                valid = False
            if not valid:
                raise ValueError("Scroll target binding is incomplete. Pick its markers again.")
        user32 = ctypes.windll.user32
        user32.WindowFromPoint.argtypes = [wintypes.POINT]
        user32.WindowFromPoint.restype = wintypes.HWND
        if binding:
            hwnd = int(binding["hwnd"])
            if (not user32.IsWindow(hwnd)
                    or self._get_window_process_id(hwnd) != int(binding["processId"])
                    or self._get_window_class_name(hwnd) != binding.get("windowClass")):
                raise RuntimeError("The saved scroll window is no longer available. Pick its markers again.")
            if not self._activate_window(hwnd, restore_if_minimized=True, persist_topmost=False):
                raise RuntimeError("Could not focus the selected scroll window")
            rect = self._get_window_rect(hwnd)
            old = binding["windowRect"]
            if abs((rect[2] - rect[0]) - (old["right"] - old["left"])) > 2 or abs((rect[3] - rect[1]) - (old["bottom"] - old["top"])) > 2:
                raise RuntimeError("The selected scroll window was resized. Pick its markers again.")
            x = rect[0] + binding["point"]["xRatio"] * (rect[2] - rect[0])
            y = rect[1] + binding["point"]["yRatio"] * (rect[3] - rect[1])
        else:
            if self._has_start_target(payload):
                x, y = self._resolve_point(payload)
                if payload.get("targetStableId") or payload.get("targetIndex") is not None:
                    hwnd = self._action_window_handle(payload)
                else:
                    hwnd = self._root_hwnd(user32.WindowFromPoint(wintypes.POINT(round(x), round(y))))
            else:
                x, y = pyautogui.position()
                hwnd = self._root_hwnd(user32.GetForegroundWindow())
            if not hwnd or not self._activate_window(hwnd, restore_if_minimized=True, persist_topmost=False):
                raise RuntimeError("Could not focus the selected scroll window")
            if payload.get("targetStableId") or payload.get("targetIndex") is not None:
                x, y = self._resolve_point(payload)
            rect = self._get_window_rect(hwnd)
        time.sleep(0.08)
        if not self._is_foreground_window(hwnd):
            raise RuntimeError("Could not focus the selected scroll window")
        pyautogui.moveTo(x, y, duration=0.08)
        if binding is None:
            binding = self._capture_scroll_binding(x, y, str(payload.get("direction")) in ("left", "right"))
        self._validate_scroll_binding(binding, x, y, rect)
        return x, y, hwnd, binding, rect

    def _scroll_observation_rect(self, target, binding, window_rect, x, y):
        left, top, right, bottom = window_rect
        if target:
            try:
                r = target["control"].BoundingRectangle
                left, top, right, bottom = r.left, r.top, r.right, r.bottom
            except Exception:
                pass
        elif (binding.get("panel") or {}).get("bounds"):
            r = binding["panel"]["bounds"]
            left, top = window_rect[0] + r["left"], window_rect[1] + r["top"]
            right, bottom = window_rect[0] + r["right"], window_rect[1] + r["bottom"]
        # Stay away from fixed borders/scrollbars. Limit work without rescaling:
        # a reported pixel is a captured physical screen pixel.
        left, right = max(left + 12, window_rect[0], x - 550), min(right - 20, window_rect[2], x + 550)
        top, bottom = max(top + 12, window_rect[1], y - 550), min(bottom - 20, window_rect[3], y + 550)
        vl, vt, vr, vb = self._virtual_desktop_bounds()
        left, top, right, bottom = max(left, vl), max(top, vt), min(right, vr), min(bottom, vb)
        if right - left < 100 or bottom - top < 100:
            return None
        return tuple(int(v) for v in (left, top, right, bottom))

    @staticmethod
    def _capture_scroll_frame(rect):
        if not rect:
            return None
        try:
            import cv2
            import numpy as np
            left, top, right, bottom = rect
            with mss() as capture:
                shot = capture.grab({"left": left, "top": top, "width": right - left, "height": bottom - top})
                return cv2.cvtColor(np.asarray(shot), cv2.COLOR_BGRA2GRAY)
        except Exception as exc:
            eprint(f"Scroll image observation unavailable: {exc}")
            return None

    @staticmethod
    def _measure_scroll_frames(before, after, horizontal):
        """Require several unique textured patches to agree on translation.

        No screenshot hash/percentage is interpreted as physical distance. Low
        texture, periodic rows, cross-axis motion and competing motion are rejected.
        """
        if before is None or after is None or before.shape != after.shape:
            return None
        import cv2
        import numpy as np
        height, width = before.shape
        matches = []
        for row, cy in enumerate(np.linspace(32, height - 33, 6).astype(int)):
            for column, cx in enumerate(np.linspace(32, width - 33, 6).astype(int)):
                patch = before[cy - 24:cy + 24, cx - 24:cx + 24]
                if patch.shape != (48, 48) or float(patch.std()) < 12:
                    continue
                scores = cv2.matchTemplate(after, patch, cv2.TM_CCOEFF_NORMED)
                _, score, _, point = cv2.minMaxLoc(scores)
                if score < 0.94:
                    continue
                px, py = point
                # A second equally good, distant match is a repeated texture,
                # not a trustworthy anchor.
                scores[max(0, py - 8):py + 9, max(0, px - 8):px + 9] = -1
                if float(scores.max()) > score - 0.04:
                    continue
                dx, dy = px - (cx - 24), py - (cy - 24)
                if abs(dy if horizontal else dx) > 2:
                    continue
                matches.append((-(dx if horizontal else dy), score, row, column))
        if len(matches) < 3:
            return None
        # Fixed headers produce zero-motion patches; require a substantial,
        # spatially distributed consensus for either movement or no movement.
        best = max(matches, key=lambda item: sum(abs(item[0] - other[0]) <= 2 for other in matches))
        consistent = [item for item in matches if abs(item[0] - best[0]) <= 2]
        # A text list may occupy only one narrow column. Require spatial
        # separation along the scrolling axis, not texture across blank space.
        if (len(consistent) < 3 or len(consistent) < len(matches) * 0.65
                or len({item[3 if horizontal else 2] for item in consistent}) < 2):
            return None
        return {"pixels": float(np.median([item[0] for item in consistent])),
                "confidence": round(min(item[1] for item in consistent), 4),
                "anchors": len(consistent)}

    def _scroll_distance(self, target, horizontal, forward, distance, result, context=None):
        """Bounded feedback controller. Native wheel never requires ScrollPattern."""
        sign = 1 if forward else -1
        tolerance = min(max(2.0, distance * 0.03), distance * 0.1)
        result.update(requestedPx=distance, movedPx=0.0, measurement="visual_translation",
                      tolerancePx=tolerance, driverAttempts=[], measurementConfidence=None,
                      wheelSteps=0, wheelUnits=0, uiaSteps=0)
        if context is None:
            result.update(status="unverified", reason="A prepared on-screen target is required to measure native scroll distance.")
            return result
        binding, window_rect, rect = context
        pattern = target["pattern"] if target else None
        before_percent = target["before"] if target else None
        if target:
            result.update(container=target["container"], before=before_percent, after=before_percent, positionUnit="percent")
        deadline = time.monotonic() + 12
        frame = self._capture_scroll_frame(rect)
        total, pixels_per_unit = 0.0, None
        no_motion = 0
        pending_units = 0
        driver = "windows_wheel"
        for attempt in range(40):
            if time.monotonic() >= deadline:
                break
            try:
                self._validate_scroll_binding(binding, result["targetX"], result["targetY"], window_rect)
            except Exception as exc:
                result.update(status="target_lost", reason=str(exc))
                return result
            previous_percent = None
            if pattern:
                try:
                    previous_percent = self._scroll_position(pattern, horizontal)
                    if (forward and previous_percent >= 99.99999) or (not forward and previous_percent <= 0.00001):
                        result.update(status="boundary", reason="The selected panel reached its scroll boundary.")
                        return result
                except Exception:
                    pass
            remaining = distance - total * sign
            extent = (rect[2] - rect[0] if horizontal else rect[3] - rect[1]) if rect else 400
            budget = min(remaining, extent * 0.28)
            # Probe one notch; subsequent fine deltas use observed travel only.
            units = 120 if not pixels_per_unit else max(1, min(360, round(budget / pixels_per_unit)))
            signed_units = units * (-1 if (forward != horizontal) else 1)
            record = {"driver": driver, "wheelUnits": signed_units if driver == "windows_wheel" else 0}
            result["driverAttempts"].append(record)
            try:
                if driver == "windows_wheel":
                    self._send_mouse_event(0x1000 if horizontal else 0x0800, mouse_data=signed_units)
                    result["wheelUnits"] += signed_units
                    result["wheelSteps"] += units / 120
                    pending_units += units
                else:
                    step = auto.ScrollAmount.SmallIncrement if forward else auto.ScrollAmount.SmallDecrement
                    pattern.Scroll(step if horizontal else auto.ScrollAmount.NoAmount,
                                   auto.ScrollAmount.NoAmount if horizontal else step, waitTime=0.08)
                    result["uiaSteps"] += 1
                result["backend"] = driver
            except Exception as exc:
                record["error"] = str(exc)
                result.update(status="blocked_input", reason=f"Scroll input failed: {exc}")
                return result
            # Observe after motion settles. A changing frame is not itself
            # evidence of scrolling; translation must still pass the observer.
            time.sleep(0.12)
            after_frame = self._capture_scroll_frame(rect)
            settled = False
            for _ in range(5):
                time.sleep(0.08)
                next_frame = self._capture_scroll_frame(rect)
                stable = self._measure_scroll_frames(after_frame, next_frame, horizontal)
                after_frame = next_frame
                if stable is not None and abs(stable["pixels"]) <= 1:
                    settled = True
                    break
            observation = self._measure_scroll_frames(frame, after_frame, horizontal) if settled else None
            try:
                self._validate_scroll_binding(binding, result["targetX"], result["targetY"], window_rect)
            except Exception as exc:
                result.update(status="target_lost", reason=str(exc))
                return result
            after_percent = None
            if pattern:
                try:
                    after_percent = self._scroll_position(pattern, horizontal)
                    result.update(after=after_percent, moved=after_percent - before_percent)
                    record.update(beforePercent=previous_percent, afterPercent=after_percent)
                except Exception as exc:
                    record["observationError"] = str(exc)
            if observation is None:
                # Unknown travel is not zero travel. Keep the last confirmed
                # portion separately without claiming it is the final distance.
                result.update(status="unverified", movedPx=None, confirmedPx=total,
                              reason="Scroll input was sent, but visible distance could not be measured confidently. Use Wheel notches for an input-only amount.")
                return result
            moved = observation["pixels"]
            record.update(movedPx=moved, confidence=observation["confidence"])
            total += moved
            result.update(movedPx=total, measurementConfidence=observation["confidence"])
            if moved * sign < -1:
                result.update(status="wrong_direction", reason="Visible content moved opposite to the requested direction.")
                return result
            if abs(moved) <= 1:
                no_motion += 1
                if no_motion >= 2:
                    if driver == "windows_wheel" and pattern and (previous_percent is None or after_percent == previous_percent):
                        driver = "windows_uia_increment"
                        no_motion = 0
                    else:
                        result.update(status="no_movement" if abs(total) <= 1 else "partial",
                                      reason="No further movement could be observed in the selected panel.")
                        return result
            else:
                no_motion = 0
                if driver == "windows_wheel":
                    pixels_per_unit = abs(moved) / pending_units
                    if pending_units == 120 and "calibratedStepPx" not in result:
                        full_notch = pixels_per_unit * 120
                        result["calibratedStepPx"] = full_notch
                        tolerance = max(tolerance, min(full_notch / 2, distance * 0.1))
                        result["tolerancePx"] = tolerance
                    pending_units = 0
            frame = after_frame
            progress = total * sign
            if progress > 0 and abs(progress - distance) <= tolerance:
                result.update(status="verified", verified=True)
                return result
            if progress > distance + tolerance:
                result.update(status="partial", reason=f"The app's scroll increment overshot the requested distance ({progress:.0f}px observed).")
                return result
        result.update(status="partial" if abs(total) > 1 else "no_movement",
                      reason="Stopped at the bounded scroll attempt/time limit.")
        return result

    def _scroll(self, payload):
        direction = str(payload.get("direction") or "down").lower()
        if direction not in ("up", "down", "left", "right"):
            raise ValueError(f"Unsupported scroll direction: {direction}")
        horizontal = direction in ("left", "right")
        forward = direction in ("down", "right")
        distance = payload.get("scrollDistancePx")
        if distance is not None:
            if isinstance(distance, bool):
                raise ValueError("Scroll distance must be a finite number between 1 and 100000 pixels")
            distance = float(distance)
            if not math.isfinite(distance) or not 1 <= distance <= 100000:
                raise ValueError("Scroll distance must be a finite number between 1 and 100000 pixels")
        amount = int(payload.get("amount") or 600)
        wheel_clicks = max(1, min(20, round(abs(amount) / 120)))
        # Windows wheel deltas are units, with 120 units per full wheel notch.
        # PyAutoGUI 0.9.54 passes its scroll argument directly to mouse_event.
        signed_units = wheel_clicks * 120 * (-1 if direction in ("down", "left") else 1)
        hwnd, binding, window_rect = None, None, None
        if sys.platform == "win32":
            x, y, hwnd, binding, window_rect = self._prepare_scroll_target(payload)
        else:
            x, y = self._resolve_point(payload) if self._has_start_target(payload) else pyautogui.position()
            pyautogui.moveTo(x, y, duration=0.08)

        target = self._find_scroll_container(x, y, horizontal, hwnd) if sys.platform == "win32" else None
        result = {"status": "unverified", "verified": False, "backend": "windows_wheel" if sys.platform == "win32" else "wheel",
                  "direction": direction, "wheelSteps": wheel_clicks, "wheelUnits": 0,
                  "uiaSteps": 0, "targetX": x, "targetY": y}
        if binding:
            result["targetBinding"] = binding
        if distance is not None:
            result["wheelSteps"] = 0
            if sys.platform != "win32":
                result.update(requestedPx=distance, movedPx=0, reason="Measured native distance is available on Windows. Use Wheel steps on this platform.")
                return result
            rect = self._scroll_observation_rect(target, binding, window_rect, x, y)
            return self._scroll_distance(target, horizontal, forward, distance, result, (binding, window_rect, rect))
        if target:
            before = target["before"]
            result.update(container=target["container"], before=before, after=before, positionUnit="percent")

        # Wheel-count mode promises an input amount, not a measured distance.
        # An ancestor's ScrollPattern can stay at 0 while an inner editor moves.
        # Do not block or duplicate the requested input based on that metric.
        if sys.platform == "win32":
            self._send_mouse_event(0x1000 if horizontal else 0x0800, mouse_data=signed_units)
        elif horizontal:
            pyautogui.hscroll(wheel_clicks if forward else -wheel_clicks)
        else:
            pyautogui.scroll(-wheel_clicks if forward else wheel_clicks)
        result["wheelUnits"] = signed_units
        if sys.platform == "win32":
            try:
                self._validate_scroll_binding(binding, x, y, window_rect)
            except Exception as exc:
                result.update(status="target_lost", reason=str(exc))
                return result
        if not target:
            result["reason"] = "The application does not expose a readable scroll position through Windows accessibility. Input was sent; movement is unverified."
            return result

        pattern = target["pattern"]
        try:
            after = self._wait_scroll_position(pattern, horizontal, before)
            result.update(after=after)
            if (after - before) * (1 if forward else -1) > 0.001:
                result.update(status="verified", verified=True, moved=after - before)
            else:
                result.update(status="unverified", reason="Requested wheel input was sent. The accessibility position did not confirm movement; it may describe a different or stationary parent panel.")
        except Exception as exc:
            result.update(status="unverified", reason=f"Scroll position could not be verified after input: {exc}")
        return result

    def _take_screenshot(self, payload):
        """Capture full screen via mss and save to Pictures/Autonion Screenshots/."""
        from PIL import Image
        import datetime

        with mss() as sct:
            monitor = sct.monitors[0]  # full virtual desktop
            shot = sct.grab(monitor)
            img = Image.frombytes("RGB", shot.size, shot.bgra, "raw", "BGRX")

        save_dir = os.path.join(os.path.expanduser("~"), "Pictures", "Autonion Screenshots")
        os.makedirs(save_dir, exist_ok=True)
        filename = f"screenshot_{datetime.datetime.now().strftime('%Y%m%d_%H%M%S_%f')}.png"
        filepath = os.path.join(save_dir, filename)
        img.save(filepath, "PNG")
        with Image.open(filepath) as saved:
            saved.verify()
        digest = hashlib.sha256(Path(filepath).read_bytes()).hexdigest()
        eprint(f"Screenshot saved: {filepath}")
        return {"filepath": filepath, "verified": True, "sha256": digest}

    def _type_notepad_text(self, text, focus_id):
        # Replace just the selection in one undoable edit. This avoids races
        # with clipboard sync and with queued Unicode key events in Notepad.
        control = self.node_cache.get(focus_id)
        hwnd = self._coerce_hwnd(self._safe_attr(control, "NativeWindowHandle", 0))
        if not hwnd or self._root_hwnd(hwnd) != self.active_window_info.get("handle"):
            raise RuntimeError("Could not confirm the focused Notepad editor window.")
        kind = self._get_window_class_name(hwnd).lower()
        if kind != "edit" and not kind.startswith("richedit"):
            raise RuntimeError("The focused Notepad control is not a text editor.")
        if "\x00" in text:
            raise ValueError("A text edit cannot contain a null character.")
        value = text.replace("\r\n", "\n").replace("\r", "\n").replace("\n", "\r\n")
        self._require_input_focus(focus_id)
        result = ctypes.c_size_t()
        # EM_REPLACESEL, wParam=TRUE, SMTO_ABORTIFHUNG. A timeout leaves
        # delivery uncertain, so never fall back to pasting a second time.
        sent = ctypes.windll.user32.SendMessageTimeoutW(
            wintypes.HWND(hwnd), 0x00C2, 1, ctypes.c_wchar_p(value),
            0x0002, 1500, ctypes.byref(result))
        if not sent:
            raise RuntimeError("Notepad did not confirm the text edit.")

    def _type_text(self, text):
        if not text:
            return

        # Always prefer clipboard paste — pyautogui.write() sends individual
        # key events which deselect highlighted text instead of replacing it.
        # Clipboard paste (Ctrl+V) properly replaces any selected text.
        if pyperclip is not None:
            previous = None
            try:
                previous = pyperclip.paste()
                pyperclip.copy(text)
                pyautogui.hotkey("ctrl", "v")
                time.sleep(0.05)
            finally:
                if previous is not None:
                    try:
                        pyperclip.copy(previous)
                    except Exception:
                        pass
            return

        # Fallback when pyperclip is unavailable — note: this does NOT
        # respect text selection (selected text will be deselected, not replaced).
        pyautogui.write(text, interval=0.01)

    def _prepare_mouse_action_window(self, payload, end=False):
        if sys.platform != "win32":
            return
        hwnd = self._action_window_handle(payload, end=end)
        if not hwnd:
            return
        # Clicking a control must not pin the app over the next task.
        activated = self._activate_window(hwnd, restore_if_minimized=True, persist_topmost=False)
        if activated:
            time.sleep(0.08)
        else:
            eprint(f"mouse_action: could not raise target hwnd={hwnd}")

    def _action_window_handle(self, payload, end=False):
        stable_key = "endTargetStableId" if end else "targetStableId"
        index_key = "endTargetIndex" if end else "targetIndex"

        stable_id = payload.get(stable_key)
        if stable_id:
            control = self.node_cache.get(stable_id)
            hwnd = self._control_top_level_hwnd(control) if control else 0
            if hwnd:
                return hwnd

        target_index = payload.get(index_key)
        if target_index is not None:
            control = self.node_cache.get(f"node_{int(target_index)}")
            hwnd = self._control_top_level_hwnd(control) if control else 0
            if hwnd:
                return hwnd

        hwnd = self._coerce_hwnd(payload.get("windowHandle") or payload.get("hwnd"))
        if hwnd:
            return self._root_hwnd(hwnd)

        if self.last_target_window_handle:
            return self._root_hwnd(self.last_target_window_handle)
        return 0

    def _control_top_level_hwnd(self, control):
        if not control or sys.platform != "win32":
            return 0
        candidates = []
        try:
            top = control.GetTopLevelControl()
            if top:
                candidates.append(top)
        except Exception:
            pass
        candidates.append(control)

        for candidate in candidates:
            hwnd = self._coerce_hwnd(self._safe_attr(candidate, "NativeWindowHandle", 0))
            if hwnd:
                return self._root_hwnd(hwnd)
        return 0

    def _resolve_point(self, payload, end=False):
        stable_key = "endTargetStableId" if end else "targetStableId"
        index_key = "endTargetIndex" if end else "targetIndex"
        x_key = "endX" if end else "x"
        y_key = "endY" if end else "y"

        stable_id = payload.get(stable_key)
        target_index = payload.get(index_key)

        if stable_id:
            control = self.node_cache.get(stable_id)
            if not control:
                raise KeyError(f"Element {stable_id} not found in cache")
            return self._control_center(control)

        if target_index is not None:
            node_id = f"node_{int(target_index)}"
            control = self.node_cache.get(node_id)
            if not control:
                raise KeyError(f"Element {node_id} not found in cache")
            return self._control_center(control)

        x = payload.get(x_key)
        y = payload.get(y_key)
        if x is None or y is None:
            label = "end point" if end else "start point"
            raise ValueError(f"Missing {label}: provide element target or coordinates")

        x = int(round(float(x)))
        y = int(round(float(y)))
        # Skip screenshot-to-screen remapping when coordinates are already in
        # absolute screen space (e.g. from the swipe point picker overlay).
        coord_space = payload.get("coordinateSpace", "")
        if coord_space != "screen":
            x, y = self._map_screenshot_point_if_needed(x, y)
        self._assert_point_in_virtual_desktop(x, y)
        return x, y

    def _resolve_drag_path(self, payload):
        raw_path = payload.get("path")
        if raw_path is not None:
            points = []
            if not isinstance(raw_path, list):
                raise ValueError("drag path must be a list of points")
            for raw_point in raw_path:
                if isinstance(raw_point, dict):
                    x = raw_point.get("x")
                    y = raw_point.get("y")
                elif isinstance(raw_point, (list, tuple)) and len(raw_point) >= 2:
                    x, y = raw_point[0], raw_point[1]
                else:
                    raise ValueError("drag path points must be {x, y} objects or [x, y] pairs")
                if x is None or y is None:
                    raise ValueError("drag path point is missing x or y")
                x = int(round(float(x)))
                y = int(round(float(y)))
                if payload.get("coordinateSpace") != "screen":
                    x, y = self._map_screenshot_point_if_needed(x, y)
                self._assert_point_in_virtual_desktop(x, y)
                points.append((x, y))
            if len(points) < 2:
                raise ValueError("drag path requires at least two points")
            return points

        return [self._resolve_point(payload), self._resolve_point(payload, end=True)]

    def _native_drag(self, points, button, duration, mode, check):
        # Use absolute deadlines to avoid accumulating per-frame sleep overhead.
        x0, y0 = points[0]
        dx, dy = points[-1][0] - x0, points[-1][1] - y0
        wheel = mode == "wheel_swipe"
        touch = mode == "touch_swipe"
        frames = max(2, len(points) - 1, round(duration * 100))
        horizontal = abs(dx) > abs(dy)
        delta = -dx if horizontal else dy
        units = (1 if delta > 0 else -1) * max(1, round(abs(delta) / 120)) * 120
        sent = 0
        last = points[0]
        if touch:
            inject = self._touch_injector()
            check()
            inject(last, 0x10006)  # DOWN | INRANGE | INCONTACT
        else:
            down, up = self._native_button_flags(button)
            self._send_mouse_move(x0, y0)
            check()
            if not wheel:
                self._send_mouse_event(down)
        completed = False
        try:
            start = time.monotonic()
            for i in range(1, frames + 1):
                check()
                remaining = start + duration * i / frames - time.monotonic()
                if remaining > 0:
                    time.sleep(remaining)
                check()
                if wheel:
                    target = round(units * i / frames)
                    if target != sent:
                        self._send_mouse_event(0x1000 if horizontal else 0x0800,
                                               mouse_data=target - sent)
                        sent = target
                    continue
                pos = (len(points) - 1) * i / frames
                j = min(int(pos), len(points) - 2)
                point = tuple(round(a + (b - a) * (pos - j))
                              for a, b in zip(points[j], points[j + 1]))
                if touch:
                    inject(point, 0x20006)  # UPDATE
                elif point != last:
                    self._send_mouse_move(*point)
                last = point
            completed = True
        finally:
            if touch:
                inject(last, 0x40000 if completed else 0x48000)  # UP, optionally CANCELED
            elif not wheel:
                self._send_mouse_event(up)

    def _touch_injector(self):
        # POINTER_INFO followed by the touch-specific POINTER_TOUCH_INFO fields.
        uint = wintypes.UINT
        class Contact(ctypes.Structure):
            _fields_ = [
                ("kind", uint), ("id", uint), ("frame", uint), ("flags", uint),
                ("device", wintypes.HANDLE), ("window", wintypes.HWND),
                ("pixel", wintypes.POINT), ("metric", wintypes.POINT),
                ("raw", wintypes.POINT), ("raw_metric", wintypes.POINT),
                ("time", uint), ("history", uint), ("data", wintypes.INT),
                ("keys", uint), ("counter", ctypes.c_uint64), ("button", uint),
                ("padding", uint),  # POINTER_INFO is aligned to 8 bytes
                ("touch_flags", uint), ("mask", uint), ("area", wintypes.RECT),
                ("area_raw", wintypes.RECT), ("orientation", uint), ("pressure", uint)]
        user = ctypes.WinDLL("user32", use_last_error=True)
        if not getattr(self, "_touch_ready", False):
            if not user.InitializeTouchInjection(1, 3):
                raise ctypes.WinError(ctypes.get_last_error(), 'InitializeTouchInjection failed')
            self._touch_ready = True

        def inject(point, flags):
            x, y = point
            contact = Contact(kind=2, id=0, flags=flags, pixel=wintypes.POINT(x, y),
                              mask=7, area=wintypes.RECT(x-2, y-2, x+2, y+2),
                              orientation=90, pressure=512)
            for attempt in range(5):
                if user.InjectTouchInput(1, ctypes.byref(contact)):
                    return
                error = ctypes.get_last_error()
                if error != 21 or attempt == 4:  # ERROR_NOT_READY
                    raise ctypes.WinError(error, f'InjectTouchInput failed at {flags:#x} ({ctypes.sizeof(contact)} bytes)')
                time.sleep(.002)
        return inject

    def _native_button_flags(self, button):
        normalized = str(button or "left").lower()
        if normalized == "left":
            return 0x0002, 0x0004
        if normalized == "right":
            return 0x0008, 0x0010
        if normalized == "middle":
            return 0x0020, 0x0040
        raise ValueError(f"unsupported mouse button: {button}")

    def _send_mouse_move(self, x, y):
        left, top, right, bottom = self._virtual_desktop_bounds()
        width = max(1, right - left)
        height = max(1, bottom - top)
        normalized_x = int(round(((x - left) * 65535) / width))
        normalized_y = int(round(((y - top) * 65535) / height))
        self._send_mouse_event(
            0x0001 | 0x8000 | 0x4000,
            dx=normalized_x,
            dy=normalized_y,
        )

    def _send_mouse_event(self, flags, dx=0, dy=0, mouse_data=0):
        ulong_ptr = ctypes.c_ulonglong if ctypes.sizeof(ctypes.c_void_p) == 8 else ctypes.c_ulong

        class MOUSEINPUT(ctypes.Structure):
            _fields_ = [
                ("dx", wintypes.LONG),
                ("dy", wintypes.LONG),
                ("mouseData", wintypes.DWORD),
                ("dwFlags", wintypes.DWORD),
                ("time", wintypes.DWORD),
                ("dwExtraInfo", ulong_ptr),
            ]

        class INPUT_UNION(ctypes.Union):
            _fields_ = [("mi", MOUSEINPUT)]

        class INPUT(ctypes.Structure):
            _fields_ = [
                ("type", wintypes.DWORD),
                ("union", INPUT_UNION),
            ]

        event = INPUT()
        event.type = 0
        event.union.mi = MOUSEINPUT(dx, dy, mouse_data, flags, 0, 0)

        sent = ctypes.windll.user32.SendInput(1, ctypes.byref(event), ctypes.sizeof(INPUT))
        if sent != 1:
            raise ctypes.WinError(ctypes.windll.kernel32.GetLastError())

    def _control_center(self, control):
        rect = control.BoundingRectangle
        x = rect.left + (rect.width() // 2)
        y = rect.top + (rect.height() // 2)
        self._assert_point_in_virtual_desktop(x, y)
        return x, y

    def _map_screenshot_point_if_needed(self, x, y):
        info = self.last_screenshot_info or {}
        screenshot_width = info.get("width")
        screenshot_height = info.get("height")
        virtual_left = info.get("virtualLeft")
        virtual_top = info.get("virtualTop")
        virtual_width = info.get("virtualWidth")
        virtual_height = info.get("virtualHeight")

        if not all([
            screenshot_width,
            screenshot_height,
            virtual_width,
            virtual_height,
        ]):
            return x, y

        if x < 0 or y < 0 or x > screenshot_width or y > screenshot_height:
            return x, y

        if screenshot_width == virtual_width and screenshot_height == virtual_height:
            return x + int(virtual_left or 0), y + int(virtual_top or 0)

        mapped_x = int(round((x / screenshot_width) * virtual_width)) + int(virtual_left or 0)
        mapped_y = int(round((y / screenshot_height) * virtual_height)) + int(virtual_top or 0)
        return mapped_x, mapped_y

    def _has_start_target(self, payload):
        return (
            payload.get("targetStableId")
            or payload.get("targetIndex") is not None
            or (payload.get("x") is not None and payload.get("y") is not None)
        )

    def _assert_point_in_virtual_desktop(self, x, y):
        left, top, right, bottom = self._virtual_desktop_bounds()
        if x < left or x > right or y < top or y > bottom:
            raise ValueError(
                f"Point ({x}, {y}) is outside virtual desktop "
                f"({left}, {top})-({right}, {bottom})"
            )

    def _virtual_desktop_bounds(self):
        try:
            with mss() as sct:
                monitor = sct.monitors[0]
                left = int(monitor.get("left", 0))
                top = int(monitor.get("top", 0))
                width = int(monitor.get("width", 0))
                height = int(monitor.get("height", 0))
                return left, top, left + width - 1, top + height - 1
        except Exception:
            width, height = pyautogui.size()
            return 0, 0, width - 1, height - 1

    def handle_select_screen_region(self, command):
        """Two-phase screen region selection.

        Phase 1 -- Transparent overlay: the user can see and arrange their
        desktop.  Click, Space, or Enter captures the screenshot.
        Phase 2 -- Frozen screenshot overlay: the user drags to select a region.
        """
        cmd_id = command.get("id")
        payload = command.get("payload", {})
        require_area = bool(payload.get("requireArea", False))

        try:
            from PIL import Image, ImageTk
            import tkinter as tk

            # -- helpers ------------------------------------------------
            def clamp(value, lower, upper):
                return max(lower, min(upper, int(round(value))))

            # -- discover virtual-desktop geometry (all monitors) --------
            with mss() as sct:
                monitor = sct.monitors[0] if sct.monitors else {
                    "left": 0, "top": 0, "width": 0, "height": 0,
                }
                screen_left = int(monitor.get("left", 0))
                screen_top = int(monitor.get("top", 0))
                screen_width = int(monitor.get("width", 0))
                screen_height = int(monitor.get("height", 0))

            # ===========================================================
            #  PHASE 1 -- floating toolbar (no fullscreen overlay)
            #  The user can freely interact with their desktop.
            #  Click the Capture button or press Space/Enter to snap.
            # ===========================================================
            phase1_cancelled = False
            phase1_done = False

            p1_root = tk.Tk()
            p1_root.withdraw()
            p1_root.overrideredirect(True)
            p1_root.attributes("-topmost", True)
            try:
                p1_root.attributes("-alpha", 0.94)
            except Exception:
                pass
            toolbar_w, toolbar_h = 420, 52
            toolbar_x = screen_left + (screen_width - toolbar_w) // 2
            toolbar_y = screen_top + 28
            p1_root.geometry(f"{toolbar_w}x{toolbar_h}{toolbar_x:+d}{toolbar_y:+d}")
            p1_root.configure(background="#111827")

            # -- outer frame with border --------------------------------
            outer = tk.Frame(
                p1_root, bg="#111827",
                highlightbackground="#38bdf8", highlightthickness=1,
            )
            outer.pack(fill="both", expand=True)

            inner = tk.Frame(outer, bg="#111827")
            inner.pack(fill="both", expand=True, padx=8, pady=6)

            # -- camera icon + label ------------------------------------
            tk.Label(
                inner,
                text="\U0001f4f7  Arrange your screen, then:",
                fg="#94a3b8", bg="#111827",
                font=("Segoe UI", 10), anchor="w",
            ).pack(side="left", padx=(4, 8))

            # -- Capture button -----------------------------------------
            def p1_trigger(event=None):
                nonlocal phase1_done
                if phase1_done:
                    return
                phase1_done = True
                p1_root.quit()

            def p1_cancel(event=None):
                nonlocal phase1_cancelled, phase1_done
                if phase1_done:
                    return
                phase1_cancelled = True
                phase1_done = True
                p1_root.quit()

            capture_btn = tk.Button(
                inner, text="\u2318 Capture", fg="white", bg="#0ea5e9",
                activeforeground="white", activebackground="#0284c7",
                font=("Segoe UI", 10, "bold"), bd=0,
                padx=14, pady=2, cursor="hand2",
                command=p1_trigger,
            )
            capture_btn.pack(side="left", padx=(0, 6))

            cancel_btn = tk.Button(
                inner, text="Cancel", fg="#94a3b8", bg="#1e293b",
                activeforeground="white", activebackground="#334155",
                font=("Segoe UI", 10), bd=0,
                padx=10, pady=2, cursor="hand2",
                command=p1_cancel,
            )
            cancel_btn.pack(side="left")

            # -- keyboard shortcuts (when toolbar has focus) ------------
            p1_root.bind("<space>", p1_trigger)
            p1_root.bind("<Return>", p1_trigger)
            p1_root.bind("<Escape>", p1_cancel)

            p1_root.deiconify()
            p1_root.focus_force()

            p1_root.mainloop()
            try:
                p1_root.destroy()
            except Exception:
                pass

            if phase1_cancelled:
                self.send_response(cmd_id, success=True, data={"cancelled": True})
                return

            # Brief pause so the toolbar disappears before capture
            time.sleep(0.15)


            # ===========================================================
            #  PHASE 2 -- capture screenshot & region selection
            # ===========================================================
            with mss() as sct:
                monitor = sct.monitors[0] if sct.monitors else {
                    "left": 0, "top": 0, "width": 0, "height": 0,
                }
                shot = sct.grab(monitor)
                image = Image.frombytes("RGB", shot.size, shot.bgra, "raw", "BGRX")

            with io.BytesIO() as buf:
                image.save(buf, format="PNG", optimize=True)
                screenshot_base64 = base64.b64encode(buf.getvalue()).decode("utf-8")

            result = {"cancelled": True}
            root = tk.Tk()
            root.withdraw()
            root.overrideredirect(True)
            root.attributes("-topmost", True)
            try:
                root.attributes("-alpha", 0.98)
            except Exception:
                pass
            root.geometry(
                f"{screen_width}x{screen_height}{screen_left:+d}{screen_top:+d}"
            )
            root.deiconify()
            root.focus_force()

            canvas = tk.Canvas(
                root, width=screen_width, height=screen_height,
                highlightthickness=0, cursor="crosshair",
            )
            canvas.pack(fill="both", expand=True)
            photo = ImageTk.PhotoImage(image)
            canvas.create_image(0, 0, image=photo, anchor="nw")
            canvas.create_rectangle(
                0, 0, screen_width, screen_height,
                fill="black", stipple="gray25", outline="",
            )
            canvas.create_rectangle(
                18, 18, 530, 58,
                fill="#111827", outline="#38bdf8", width=1,
            )
            hint_text = "Drag to select an area. Esc/right-click cancels."
            if not require_area:
                hint_text = "Click a point or drag an area. Esc/right-click cancels."
            canvas.create_text(
                32, 38, text=hint_text, fill="white", anchor="w",
                font=("Segoe UI", 12, "bold"),
            )
            rect_id = None
            start = {"x": 0, "y": 0}

            def on_press(event):
                nonlocal rect_id
                start["x"] = clamp(event.x, 0, screen_width)
                start["y"] = clamp(event.y, 0, screen_height)
                if rect_id is not None:
                    canvas.delete(rect_id)
                rect_id = canvas.create_rectangle(
                    start["x"], start["y"], start["x"], start["y"],
                    outline="#38bdf8", width=3, fill="#38bdf8", stipple="gray25",
                )

            def on_drag(event):
                if rect_id is None:
                    return
                x = clamp(event.x, 0, screen_width)
                y = clamp(event.y, 0, screen_height)
                canvas.coords(rect_id, start["x"], start["y"], x, y)

            def on_release(event):
                nonlocal result
                end_x = clamp(event.x, 0, screen_width)
                end_y = clamp(event.y, 0, screen_height)
                left = min(start["x"], end_x)
                top = min(start["y"], end_y)
                right = max(start["x"], end_x)
                bottom = max(start["y"], end_y)
                width = right - left
                height = bottom - top
                if require_area and (width <= 3 or height <= 3):
                    return
                if width <= 3 or height <= 3:
                    left = start["x"]
                    top = start["y"]
                    width = 0
                    height = 0
                result = {
                    "cancelled": False,
                    "x": screen_left + left,
                    "y": screen_top + top,
                    "width": width,
                    "height": height,
                    "imageX": left,
                    "imageY": top,
                    "imageWidth": width,
                    "imageHeight": height,
                    "screenLeft": screen_left,
                    "screenTop": screen_top,
                    "screenWidth": screen_width,
                    "screenHeight": screen_height,
                    "imageWidthFull": image.width,
                    "imageHeightFull": image.height,
                    "screenshotBase64": screenshot_base64,
                }
                root.quit()

            def cancel(event=None):
                root.quit()

            canvas.bind("<ButtonPress-1>", on_press)
            canvas.bind("<B1-Motion>", on_drag)
            canvas.bind("<ButtonRelease-1>", on_release)
            canvas.bind("<ButtonPress-3>", cancel)
            root.bind("<Escape>", cancel)
            root.mainloop()
            try:
                root.destroy()
            except Exception:
                pass

            self.send_response(cmd_id, success=True, data=result)
        except Exception as exc:
            self.send_response(cmd_id, success=False, error=str(exc))

    def handle_select_swipe_points(self, command):
        """Full-screen overlay with two draggable markers (Start & End) connected by an arrow.

        The user clicks to place the start point, then clicks again to place
        the end point.  Both markers are draggable afterwards.  Confirm with
        Enter/Space or the Confirm button.  Esc or right-click cancels.
        """
        cmd_id = command.get("id")
        is_scroll = command.get("action") == "select_scroll_points"
        action_label = "SCROLL" if is_scroll else "SWIPE"
        initial = (command.get("payload") or {}).get("initialPoints")

        try:
            from PIL import Image, ImageTk
            import tkinter as tk
            import math

            # -- discover virtual-desktop geometry --------------------------
            with mss() as sct:
                monitor = sct.monitors[0] if sct.monitors else {
                    "left": 0, "top": 0, "width": 0, "height": 0,
                }
                screen_left = int(monitor.get("left", 0))
                screen_top = int(monitor.get("top", 0))
                screen_width = int(monitor.get("width", 0))
                screen_height = int(monitor.get("height", 0))
                shot = sct.grab(monitor)
                image = Image.frombytes("RGB", shot.size, shot.bgra, "raw", "BGRX")

            # -- state ------------------------------------------------------
            result = {"cancelled": True}
            phase = {"value": "start"}  # "start" -> "end" -> "adjust"
            start_pt = {"x": 0, "y": 0}
            end_pt = {"x": 0, "y": 0}
            if is_scroll and isinstance(initial, dict):
                try:
                    sx, sy, ex, ey = (float(initial[k]) for k in ("startX", "startY", "endX", "endY"))
                    if (all(math.isfinite(v) for v in (sx, sy, ex, ey))
                            and screen_left <= sx < screen_left + screen_width
                            and screen_left <= ex < screen_left + screen_width
                            and screen_top <= sy < screen_top + screen_height
                            and screen_top <= ey < screen_top + screen_height):
                        start_pt.update(x=round(sx - screen_left), y=round(sy - screen_top))
                        end_pt.update(x=round(ex - screen_left), y=round(ey - screen_top))
                        phase["value"] = "adjust"
                except (KeyError, TypeError, ValueError, OverflowError):
                    pass  # A changed monitor layout or invalid points starts a fresh pick.
            marker_radius = 18
            dragging = {"item": None, "which": None}

            # -- tkinter root -----------------------------------------------
            root = tk.Tk()
            root.withdraw()
            root.overrideredirect(True)
            root.attributes("-topmost", True)
            try:
                root.attributes("-alpha", 0.98)
            except Exception:
                pass
            root.geometry(
                f"{screen_width}x{screen_height}{screen_left:+d}{screen_top:+d}"
            )

            canvas = tk.Canvas(
                root, width=screen_width, height=screen_height,
                highlightthickness=0, cursor="crosshair",
            )
            canvas.pack(fill="both", expand=True)

            # background screenshot with dim overlay
            photo = ImageTk.PhotoImage(image)
            canvas.create_image(0, 0, image=photo, anchor="nw")
            canvas.create_rectangle(
                0, 0, screen_width, screen_height,
                fill="black", stipple="gray25", outline="",
            )

            # -- hint banner ------------------------------------------------
            hint_bg = canvas.create_rectangle(18, 18, min(700, screen_width - 260), 78, fill="#111827", outline="#38bdf8", width=1)
            hint_text_id = canvas.create_text(
                32, 48, text=f"Click to place {action_label} START point. Esc cancels.",
                fill="white", anchor="w", font=("Segoe UI", 12, "bold"), width=max(200, min(650, screen_width - 310)),
            )

            # -- drawing helpers --------------------------------------------
            line_id = None
            arrow_ids = []
            start_marker_ids = []
            end_marker_ids = []
            confirm_btn_ids = []

            def draw_marker(cx, cy, label, color, tag):
                """Draw a circular marker with label."""
                ids = []
                # outer ring
                ids.append(canvas.create_oval(
                    cx - marker_radius, cy - marker_radius,
                    cx + marker_radius, cy + marker_radius,
                    outline=color, width=3, fill="", tags=(tag,),
                ))
                # inner dot
                ids.append(canvas.create_oval(
                    cx - 5, cy - 5, cx + 5, cy + 5,
                    outline=color, fill=color, tags=(tag,),
                ))
                # label
                ids.append(canvas.create_text(
                    cx, cy - marker_radius - 14, text=label,
                    fill=color, font=("Segoe UI", 10, "bold"), tags=(tag,),
                ))
                return ids

            def draw_arrow_line():
                """Draw a line with arrow from start to end."""
                nonlocal line_id, arrow_ids
                # clear old
                if line_id:
                    canvas.delete(line_id)
                for aid in arrow_ids:
                    canvas.delete(aid)
                arrow_ids = []

                sx, sy = start_pt["x"], start_pt["y"]
                ex, ey = end_pt["x"], end_pt["y"]

                # main line
                line_id = canvas.create_line(
                    sx, sy, ex, ey,
                    fill="#38bdf8", width=3, dash=(8, 4),
                )

                # Wheel input is aimed at the midpoint; this is not a mouse drag.
                if is_scroll:
                    mx, my = (sx + ex) / 2, (sy + ey) / 2
                    dx, dy = ex - sx, ey - sy
                    if dx == 0 and dy == 0:
                        direction = "MOVE MARKERS APART"
                    elif abs(dx) > abs(dy):
                        direction = "RIGHT" if dx > 0 else "LEFT"
                    else:
                        direction = "DOWN" if dy > 0 else "UP"
                    arrow_ids.append(canvas.create_oval(
                        mx - 7, my - 7, mx + 7, my + 7,
                        outline="#fbbf24", fill="#fbbf24", width=2,
                    ))
                    arrow_ids.append(canvas.create_text(
                        mx + 16, my, text=f"WHEEL TARGET · {direction}", anchor="w",
                        fill="#fbbf24", font=("Segoe UI", 11, "bold"),
                    ))

                # arrowhead
                dx = ex - sx
                dy = ey - sy
                length = math.sqrt(dx * dx + dy * dy)
                if length > 20:
                    ux, uy = dx / length, dy / length
                    # perpendicular
                    px, py = -uy, ux
                    arrow_size = 16
                    tip_x, tip_y = ex, ey
                    left_x = tip_x - arrow_size * ux + arrow_size * 0.5 * px
                    left_y = tip_y - arrow_size * uy + arrow_size * 0.5 * py
                    right_x = tip_x - arrow_size * ux - arrow_size * 0.5 * px
                    right_y = tip_y - arrow_size * uy - arrow_size * 0.5 * py
                    arrow_ids.append(canvas.create_polygon(
                        tip_x, tip_y, left_x, left_y, right_x, right_y,
                        fill="#38bdf8", outline="#38bdf8",
                    ))

            def update_markers():
                """Redraw markers and line after drag."""
                for mid in start_marker_ids:
                    canvas.delete(mid)
                for mid in end_marker_ids:
                    canvas.delete(mid)
                start_marker_ids.clear()
                end_marker_ids.clear()

                start_marker_ids.extend(
                    draw_marker(start_pt["x"], start_pt["y"], "START", "#22c55e", "start_marker")
                )
                if phase["value"] == "adjust":
                    end_marker_ids.extend(
                        draw_marker(end_pt["x"], end_pt["y"], "END", "#ef4444", "end_marker")
                    )
                    draw_arrow_line()

            def show_confirm_ui():
                """Show confirm/cancel buttons after both points are placed."""
                for cid in confirm_btn_ids:
                    canvas.delete(cid)
                confirm_btn_ids.clear()

                canvas.itemconfig(hint_text_id,
                    text=("Drag Start/End. Yellow dot aims the wheel. Enter to confirm; Esc cancels."
                          if is_scroll else "Drag markers to adjust. Enter/Space to confirm. Esc cancels."))

                # confirm button
                bx, by = screen_width - 240, 28
                confirm_btn_ids.append(canvas.create_rectangle(
                    bx, by, bx + 100, by + 34,
                    fill="#0ea5e9", outline="#0ea5e9", tags=("confirm_btn",),
                ))
                confirm_btn_ids.append(canvas.create_text(
                    bx + 50, by + 17, text="Confirm",
                    fill="white", font=("Segoe UI", 11, "bold"), tags=("confirm_btn",),
                ))

                # cancel button
                cx = bx + 115
                confirm_btn_ids.append(canvas.create_rectangle(
                    cx, by, cx + 80, by + 34,
                    fill="#1e293b", outline="#475569", tags=("cancel_btn",),
                ))
                confirm_btn_ids.append(canvas.create_text(
                    cx + 40, by + 17, text="Cancel",
                    fill="#94a3b8", font=("Segoe UI", 11), tags=("cancel_btn",),
                ))

            # -- event handlers ---------------------------------------------
            def on_click(event):
                nonlocal dragging
                x, y = event.x, event.y

                # check for button clicks
                items = canvas.find_overlapping(x - 2, y - 2, x + 2, y + 2)
                tags_at = set()
                for item in items:
                    tags_at.update(canvas.gettags(item))

                if "confirm_btn" in tags_at:
                    confirm()
                    return
                if "cancel_btn" in tags_at:
                    cancel()
                    return

                # check for marker drag
                if phase["value"] == "adjust":
                    if "start_marker" in tags_at:
                        dragging["item"] = "start"
                        return
                    if "end_marker" in tags_at:
                        dragging["item"] = "end"
                        return

                # placement
                if phase["value"] == "start":
                    start_pt["x"] = x
                    start_pt["y"] = y
                    phase["value"] = "end"
                    canvas.itemconfig(hint_text_id,
                        text=f"Click to place {action_label} END point.")
                    update_markers()
                elif phase["value"] == "end":
                    end_pt["x"] = x
                    end_pt["y"] = y
                    phase["value"] = "adjust"
                    update_markers()
                    show_confirm_ui()

            def on_drag(event):
                if dragging["item"] == "start":
                    start_pt["x"] = max(0, min(event.x, screen_width - 1))
                    start_pt["y"] = max(0, min(event.y, screen_height - 1))
                    update_markers()
                elif dragging["item"] == "end":
                    end_pt["x"] = max(0, min(event.x, screen_width - 1))
                    end_pt["y"] = max(0, min(event.y, screen_height - 1))
                    update_markers()

            def on_release(event):
                dragging["item"] = None

            def confirm(event=None):
                nonlocal result
                if phase["value"] != "adjust":
                    return
                if start_pt == end_pt:
                    canvas.itemconfig(hint_text_id, text="Move Start and End apart to choose a direction.")
                    return
                result = {
                    "cancelled": False,
                    "startX": screen_left + start_pt["x"],
                    "startY": screen_top + start_pt["y"],
                    "endX": screen_left + end_pt["x"],
                    "endY": screen_top + end_pt["y"],
                }
                root.quit()

            def cancel(event=None):
                root.quit()

            canvas.bind("<ButtonPress-1>", on_click)
            canvas.bind("<B1-Motion>", on_drag)
            canvas.bind("<ButtonRelease-1>", on_release)
            canvas.bind("<ButtonPress-3>", cancel)
            root.bind("<Escape>", cancel)
            root.bind("<Return>", confirm)
            root.bind("<space>", confirm)

            if phase["value"] == "adjust":
                update_markers()
                show_confirm_ui()

            root.deiconify()
            if sys.platform == "win32":
                # Tk negative geometry offsets are relative to the right/bottom
                # edge. Use absolute virtual-desktop coordinates on Windows.
                root.update_idletasks()
                hwnd = ctypes.windll.user32.GetAncestor(root.winfo_id(), 2) or root.winfo_id()
                ctypes.windll.user32.SetWindowPos(
                    hwnd, -1, screen_left, screen_top, screen_width, screen_height, 0x0010,
                )
            root.focus_force()
            root.mainloop()
            try:
                root.destroy()
            except Exception:
                pass

            if (is_scroll and command.get("payload", {}).get("bindTarget", True)
                    and not result.get("cancelled") and sys.platform == "win32"):
                # Resolve the underlying app only after the picker has gone.
                time.sleep(0.1)
                sx, sy = result["startX"], result["startY"]
                ex, ey = result["endX"], result["endY"]
                result["targetBinding"] = self._capture_scroll_binding(
                    (sx + ex) / 2, (sy + ey) / 2, abs(ex - sx) > abs(ey - sy))

            self.send_response(cmd_id, success=True, data=result)
        except Exception as exc:
            self.send_response(cmd_id, success=False, error=str(exc))

    def handle_select_click_point(self, command):
        """Full-screen overlay with a single draggable marker for click-point selection.

        Phase 1 -- Toolbar: the user arranges their desktop, then captures.
        Phase 2 -- Screenshot overlay: click to place a draggable marker point.
        Confirm with Enter/Space or the Confirm button.  Esc/right-click cancels.
        """
        cmd_id = command.get("id")

        try:
            from PIL import Image, ImageTk
            import tkinter as tk

            # -- helpers ------------------------------------------------
            def clamp(value, lower, upper):
                return max(lower, min(upper, int(round(value))))

            # -- discover virtual-desktop geometry ----------------------
            with mss() as sct:
                monitor = sct.monitors[0] if sct.monitors else {
                    "left": 0, "top": 0, "width": 0, "height": 0,
                }
                screen_left = int(monitor.get("left", 0))
                screen_top = int(monitor.get("top", 0))
                screen_width = int(monitor.get("width", 0))
                screen_height = int(monitor.get("height", 0))

            # ===========================================================
            #  PHASE 1 -- floating toolbar (user arranges desktop)
            # ===========================================================
            phase1_cancelled = False
            phase1_done = False

            p1_root = tk.Tk()
            p1_root.withdraw()
            p1_root.overrideredirect(True)
            p1_root.attributes("-topmost", True)
            try:
                p1_root.attributes("-alpha", 0.94)
            except Exception:
                pass
            toolbar_w, toolbar_h = 420, 52
            toolbar_x = screen_left + (screen_width - toolbar_w) // 2
            toolbar_y = screen_top + 28
            p1_root.geometry(f"{toolbar_w}x{toolbar_h}{toolbar_x:+d}{toolbar_y:+d}")
            p1_root.configure(background="#111827")

            outer = tk.Frame(
                p1_root, bg="#111827",
                highlightbackground="#38bdf8", highlightthickness=1,
            )
            outer.pack(fill="both", expand=True)

            inner = tk.Frame(outer, bg="#111827")
            inner.pack(fill="both", expand=True, padx=8, pady=6)

            tk.Label(
                inner,
                text="\U0001f4f7  Arrange your screen, then:",
                fg="#94a3b8", bg="#111827",
                font=("Segoe UI", 10), anchor="w",
            ).pack(side="left", padx=(4, 8))

            def p1_trigger(event=None):
                nonlocal phase1_done
                if phase1_done:
                    return
                phase1_done = True
                p1_root.quit()

            def p1_cancel(event=None):
                nonlocal phase1_cancelled, phase1_done
                if phase1_done:
                    return
                phase1_cancelled = True
                phase1_done = True
                p1_root.quit()

            capture_btn = tk.Button(
                inner, text="\u2318 Capture", fg="white", bg="#0ea5e9",
                activeforeground="white", activebackground="#0284c7",
                font=("Segoe UI", 10, "bold"), bd=0,
                padx=14, pady=2, cursor="hand2",
                command=p1_trigger,
            )
            capture_btn.pack(side="left", padx=(0, 6))

            cancel_btn = tk.Button(
                inner, text="Cancel", fg="#94a3b8", bg="#1e293b",
                activeforeground="white", activebackground="#334155",
                font=("Segoe UI", 10), bd=0,
                padx=10, pady=2, cursor="hand2",
                command=p1_cancel,
            )
            cancel_btn.pack(side="left")

            p1_root.bind("<space>", p1_trigger)
            p1_root.bind("<Return>", p1_trigger)
            p1_root.bind("<Escape>", p1_cancel)

            p1_root.deiconify()
            p1_root.focus_force()
            p1_root.mainloop()
            try:
                p1_root.destroy()
            except Exception:
                pass

            if phase1_cancelled:
                self.send_response(cmd_id, success=True, data={"cancelled": True})
                return

            # Brief pause so the toolbar disappears before capture
            time.sleep(0.15)

            # ===========================================================
            #  PHASE 2 -- screenshot overlay with single marker
            # ===========================================================
            with mss() as sct:
                monitor = sct.monitors[0] if sct.monitors else {
                    "left": 0, "top": 0, "width": 0, "height": 0,
                }
                shot = sct.grab(monitor)
                image = Image.frombytes("RGB", shot.size, shot.bgra, "raw", "BGRX")

            with io.BytesIO() as buf:
                image.save(buf, format="PNG", optimize=True)
                screenshot_base64 = base64.b64encode(buf.getvalue()).decode("utf-8")

            # -- state --------------------------------------------------
            result = {"cancelled": True}
            phase = {"value": "place"}  # "place" -> "adjust"
            click_pt = {"x": 0, "y": 0}
            marker_radius = 18
            dragging = {"active": False}

            root = tk.Tk()
            root.withdraw()
            root.overrideredirect(True)
            root.attributes("-topmost", True)
            try:
                root.attributes("-alpha", 0.98)
            except Exception:
                pass
            root.geometry(
                f"{screen_width}x{screen_height}{screen_left:+d}{screen_top:+d}"
            )

            canvas = tk.Canvas(
                root, width=screen_width, height=screen_height,
                highlightthickness=0, cursor="crosshair",
            )
            canvas.pack(fill="both", expand=True)

            # background screenshot with dim overlay
            photo = ImageTk.PhotoImage(image)
            canvas.create_image(0, 0, image=photo, anchor="nw")
            canvas.create_rectangle(
                0, 0, screen_width, screen_height,
                fill="black", stipple="gray25", outline="",
            )

            # -- hint banner --------------------------------------------
            canvas.create_rectangle(18, 18, 530, 58, fill="#111827", outline="#38bdf8", width=1)
            hint_text_id = canvas.create_text(
                32, 38, text="Click to place target point. Esc cancels.",
                fill="white", anchor="w", font=("Segoe UI", 12, "bold"),
            )

            # -- drawing helpers ----------------------------------------
            marker_ids = []
            confirm_btn_ids = []

            def draw_marker(cx, cy):
                """Draw a circular marker with crosshair and label."""
                ids = []
                # outer ring
                ids.append(canvas.create_oval(
                    cx - marker_radius, cy - marker_radius,
                    cx + marker_radius, cy + marker_radius,
                    outline="#22c55e", width=3, fill="", tags=("marker",),
                ))
                # inner dot
                ids.append(canvas.create_oval(
                    cx - 5, cy - 5, cx + 5, cy + 5,
                    outline="#22c55e", fill="#22c55e", tags=("marker",),
                ))
                # crosshair lines
                ch = marker_radius + 8
                ids.append(canvas.create_line(
                    cx - ch, cy, cx - marker_radius - 2, cy,
                    fill="#22c55e", width=2, tags=("marker",),
                ))
                ids.append(canvas.create_line(
                    cx + marker_radius + 2, cy, cx + ch, cy,
                    fill="#22c55e", width=2, tags=("marker",),
                ))
                ids.append(canvas.create_line(
                    cx, cy - ch, cx, cy - marker_radius - 2,
                    fill="#22c55e", width=2, tags=("marker",),
                ))
                ids.append(canvas.create_line(
                    cx, cy + marker_radius + 2, cx, cy + ch,
                    fill="#22c55e", width=2, tags=("marker",),
                ))
                # label
                ids.append(canvas.create_text(
                    cx, cy - marker_radius - 14, text="CLICK",
                    fill="#22c55e", font=("Segoe UI", 10, "bold"), tags=("marker",),
                ))
                return ids

            def update_marker():
                """Redraw marker at current position."""
                for mid in marker_ids:
                    canvas.delete(mid)
                marker_ids.clear()
                marker_ids.extend(draw_marker(click_pt["x"], click_pt["y"]))

            def show_confirm_ui():
                """Show confirm/cancel buttons after marker is placed."""
                for cid in confirm_btn_ids:
                    canvas.delete(cid)
                confirm_btn_ids.clear()

                canvas.itemconfig(hint_text_id,
                    text="Drag marker to adjust. Enter/Space to confirm. Esc cancels.")

                # confirm button
                bx, by = screen_width - 240, 28
                confirm_btn_ids.append(canvas.create_rectangle(
                    bx, by, bx + 100, by + 34,
                    fill="#0ea5e9", outline="#0ea5e9", tags=("confirm_btn",),
                ))
                confirm_btn_ids.append(canvas.create_text(
                    bx + 50, by + 17, text="Confirm",
                    fill="white", font=("Segoe UI", 11, "bold"), tags=("confirm_btn",),
                ))

                # cancel button
                cx = bx + 115
                confirm_btn_ids.append(canvas.create_rectangle(
                    cx, by, cx + 80, by + 34,
                    fill="#1e293b", outline="#475569", tags=("cancel_btn",),
                ))
                confirm_btn_ids.append(canvas.create_text(
                    cx + 40, by + 17, text="Cancel",
                    fill="#94a3b8", font=("Segoe UI", 11), tags=("cancel_btn",),
                ))

            # -- event handlers -----------------------------------------
            def on_click(event):
                x, y = event.x, event.y

                # check for button clicks
                items = canvas.find_overlapping(x - 2, y - 2, x + 2, y + 2)
                tags_at = set()
                for item in items:
                    tags_at.update(canvas.gettags(item))

                if "confirm_btn" in tags_at:
                    confirm()
                    return
                if "cancel_btn" in tags_at:
                    cancel()
                    return

                # check for marker drag start
                if phase["value"] == "adjust" and "marker" in tags_at:
                    dragging["active"] = True
                    return

                # placement / re-placement
                click_pt["x"] = clamp(x, 0, screen_width)
                click_pt["y"] = clamp(y, 0, screen_height)
                phase["value"] = "adjust"
                update_marker()
                show_confirm_ui()

            def on_drag(event):
                if dragging["active"]:
                    click_pt["x"] = max(0, min(event.x, screen_width))
                    click_pt["y"] = max(0, min(event.y, screen_height))
                    update_marker()

            def on_release(event):
                dragging["active"] = False

            def confirm(event=None):
                nonlocal result
                if phase["value"] != "adjust":
                    return
                result = {
                    "cancelled": False,
                    "x": screen_left + click_pt["x"],
                    "y": screen_top + click_pt["y"],
                    "screenLeft": screen_left,
                    "screenTop": screen_top,
                    "screenWidth": screen_width,
                    "screenHeight": screen_height,
                    "imageWidthFull": image.width,
                    "imageHeightFull": image.height,
                    "screenshotBase64": screenshot_base64,
                }
                root.quit()

            def cancel(event=None):
                root.quit()

            canvas.bind("<ButtonPress-1>", on_click)
            canvas.bind("<B1-Motion>", on_drag)
            canvas.bind("<ButtonRelease-1>", on_release)
            canvas.bind("<ButtonPress-3>", cancel)
            root.bind("<Escape>", cancel)
            root.bind("<Return>", confirm)
            root.bind("<space>", confirm)

            root.deiconify()
            root.focus_force()
            root.mainloop()
            try:
                root.destroy()
            except Exception:
                pass

            self.send_response(cmd_id, success=True, data=result)
        except Exception as exc:
            self.send_response(cmd_id, success=False, error=str(exc))

    def handle_template_match(self, command):
        """Template matching: find a template image on screen using OpenCV."""
        cmd_id = command.get("id")
        payload = command.get("payload", {})
        template_path = payload.get("templatePath", "")
        threshold = payload.get("threshold", 0.8)
        search_region = payload.get("searchRegion")

        try:
            if type(threshold) not in (int, float) or not 0.5 <= threshold <= 1.0:
                raise ValueError("Visual match threshold must be between 0.5 and 1.0")
            import cv2
            import numpy as np

            # Capture the screen
            with mss() as sct:
                monitor = sct.monitors[0]
                screenshot = sct.grab(monitor)
                screen_img = np.array(screenshot)
                screen_img = cv2.cvtColor(screen_img, cv2.COLOR_BGRA2BGR)

            # MSS returns pixels relative to the virtual desktop. UIA, flow
            # search regions and clicks use absolute screen coordinates.
            rx, ry = monitor["left"], monitor["top"]
            if search_region:
                height, width = screen_img.shape[:2]
                x = int(search_region.get("x", rx)) - rx
                y = int(search_region.get("y", ry)) - ry
                right = min(width, x + int(search_region.get("width", width)))
                bottom = min(height, y + int(search_region.get("height", height)))
                x, y = max(0, x), max(0, y)
                if right <= x or bottom <= y:
                    raise ValueError("Visual search region is outside the desktop or empty")
                screen_img = screen_img[y:bottom, x:right]
                rx += x
                ry += y

            # Load template
            if not os.path.exists(template_path):
                self.send_response(cmd_id, success=False,
                                   error=f"Template file not found: {template_path}")
                return

            template = cv2.imread(template_path)
            if template is None:
                self.send_response(cmd_id, success=False,
                                   error=f"Failed to read template: {template_path}")
                return

            if any(t > s for t, s in zip(template.shape[:2], screen_img.shape[:2])):
                raise ValueError("Visual template is larger than the search region")
            # Normalized correlation is undefined when every channel is
            # constant. OpenCV may return a perfect match at every location.
            if not np.any(np.ptp(template, axis=(0, 1))):
                raise ValueError("Template has no contrast. Capture an area with distinct features.")
            # Run template matching
            result = cv2.matchTemplate(screen_img, template, cv2.TM_CCOEFF_NORMED)
            _, max_val, _, max_loc = cv2.minMaxLoc(result)

            if max_val >= threshold:
                # Calculate center of the match
                th, tw = template.shape[:2]
                center_x = max_loc[0] + tw // 2 + rx
                center_y = max_loc[1] + th // 2 + ry

                self.send_response(cmd_id, success=True, data={
                    "found": True,
                    "x": center_x,
                    "y": center_y,
                    "confidence": round(float(max_val), 4),
                    "matchWidth": tw,
                    "matchHeight": th,
                })
            else:
                self.send_response(cmd_id, success=True, data={
                    "found": False,
                    "confidence": round(float(max_val), 4),
                })

        except ImportError:
            self.send_response(cmd_id, success=False,
                               error="OpenCV (cv2) is not installed. Install with: pip install opencv-python")
        except Exception as exc:
            self.send_response(cmd_id, success=False, error=str(exc))

    def handle_select_ui_element(self, command):
        """Interactive UI element picker with bounding-box overlay.

        Phase 1 -- Floating toolbar: user arranges their screen / switches
                   monitor.  Click Capture or press Space/Enter.
        Phase 2 -- After capture: enumerate UIA tree, take screenshot,
                   show fullscreen overlay with bounding boxes.
        Fallback -- If screenshot fails, show searchable list dialog.

        Debug: saves full_dom.json and detected_dom.json under
               ~/.autonion/debug/ for missing-element analysis.
        """
        cmd_id = command.get("id")

        try:
            import tkinter as tk
            from PIL import Image, ImageTk

            # -- helpers ------------------------------------------------
            def clamp(value, lower, upper):
                return max(lower, min(upper, int(round(value))))

            # -- Discover virtual-desktop geometry (all monitors) -------
            with mss() as sct:
                monitor = sct.monitors[0] if sct.monitors else {
                    "left": 0, "top": 0, "width": 0, "height": 0,
                }
                screen_left = int(monitor.get("left", 0))
                screen_top = int(monitor.get("top", 0))
                screen_width = int(monitor.get("width", 0))
                screen_height = int(monitor.get("height", 0))

            # ===========================================================
            #  PHASE 1 -- floating toolbar (no fullscreen overlay)
            #  The user can freely interact with their desktop, switch
            #  monitors, navigate to the target app, etc.
            # ===========================================================
            phase1_cancelled = False
            phase1_done = False

            p1_root = tk.Tk()
            p1_root.withdraw()
            p1_root.overrideredirect(True)
            p1_root.attributes("-topmost", True)
            try:
                p1_root.attributes("-alpha", 0.94)
            except Exception:
                pass
            toolbar_w, toolbar_h = 480, 52
            toolbar_x = screen_left + (screen_width - toolbar_w) // 2
            toolbar_y = screen_top + 28
            p1_root.geometry(f"{toolbar_w}x{toolbar_h}{toolbar_x:+d}{toolbar_y:+d}")
            p1_root.configure(background="#111827")

            # -- outer frame with border --------------------------------
            outer = tk.Frame(
                p1_root, bg="#111827",
                highlightbackground="#38bdf8", highlightthickness=1,
            )
            outer.pack(fill="both", expand=True)

            inner = tk.Frame(outer, bg="#111827")
            inner.pack(fill="both", expand=True, padx=8, pady=6)

            # -- camera icon + label ------------------------------------
            tk.Label(
                inner,
                text="\U0001f50d  Navigate to your target, then:",
                fg="#94a3b8", bg="#111827",
                font=("Segoe UI", 10), anchor="w",
            ).pack(side="left", padx=(4, 8))

            # -- Capture button -----------------------------------------
            def p1_trigger(event=None):
                nonlocal phase1_done
                if phase1_done:
                    return
                phase1_done = True
                p1_root.quit()

            def p1_cancel(event=None):
                nonlocal phase1_cancelled, phase1_done
                if phase1_done:
                    return
                phase1_cancelled = True
                phase1_done = True
                p1_root.quit()

            capture_btn = tk.Button(
                inner, text="\u2318 Capture Elements", fg="white", bg="#0ea5e9",
                activeforeground="white", activebackground="#0284c7",
                font=("Segoe UI", 10, "bold"), bd=0,
                padx=14, pady=2, cursor="hand2",
                command=p1_trigger,
            )
            capture_btn.pack(side="left", padx=(0, 6))

            cancel_btn_p1 = tk.Button(
                inner, text="Cancel", fg="#94a3b8", bg="#1e293b",
                activeforeground="white", activebackground="#334155",
                font=("Segoe UI", 10), bd=0,
                padx=10, pady=2, cursor="hand2",
                command=p1_cancel,
            )
            cancel_btn_p1.pack(side="left")

            # -- keyboard shortcuts -------------------------------------
            p1_root.bind("<space>", p1_trigger)
            p1_root.bind("<Return>", p1_trigger)
            p1_root.bind("<Escape>", p1_cancel)

            p1_root.deiconify()
            p1_root.focus_force()
            p1_root.mainloop()
            try:
                p1_root.destroy()
            except Exception:
                pass

            if phase1_cancelled:
                self.send_response(cmd_id, success=True, data={"cancelled": True})
                return

            # Brief pause so the toolbar disappears before capture
            time.sleep(0.15)

            # ===========================================================
            #  PHASE 2 -- Enumerate UIA tree + screenshot + overlay
            # ===========================================================

            # -- 1. Enumerate UIA tree NOW (after user arranged screen) --
            elements = self._get_accessibility_tree()
            clickable = [
                el for el in elements
                if el.get("isClickable")
                and not el.get("isOffscreen", False)
                and el.get("isEnabled", True)
                and el.get("boundingBox", {}).get("width", 0) > 2
                and el.get("boundingBox", {}).get("height", 0) > 2
            ]

            # -- 2. Debug dump: save full & filtered DOM to files --------
            try:
                debug_dir = os.path.join(
                    os.environ.get("USERPROFILE") or os.environ.get("HOME") or ".",
                    ".autonion", "debug",
                )
                os.makedirs(debug_dir, exist_ok=True)

                full_path = os.path.join(debug_dir, "full_dom.json")
                detected_path = os.path.join(debug_dir, "detected_dom.json")

                with open(full_path, "w", encoding="utf-8") as f:
                    json.dump({
                        "timestamp": time.strftime("%Y-%m-%d %H:%M:%S"),
                        "total_elements": len(elements),
                        "elements": elements,
                    }, f, indent=2, ensure_ascii=False, default=str)

                with open(detected_path, "w", encoding="utf-8") as f:
                    json.dump({
                        "timestamp": time.strftime("%Y-%m-%d %H:%M:%S"),
                        "total_elements": len(elements),
                        "clickable_count": len(clickable),
                        "filter_criteria": {
                            "isClickable": True,
                            "isOffscreen": False,
                            "isEnabled": True,
                            "min_width": 3,
                            "min_height": 3,
                        },
                        "elements": clickable,
                    }, f, indent=2, ensure_ascii=False, default=str)

                eprint(f"[DEBUG] DOM dumps saved: {full_path} ({len(elements)} total), "
                       f"{detected_path} ({len(clickable)} clickable)")
            except Exception as dump_exc:
                eprint(f"[DEBUG] Failed to save DOM dumps: {dump_exc}")

            if not clickable:
                self.send_response(cmd_id, success=True, data={
                    "cancelled": True,
                    "error": "No clickable elements found",
                })
                return

            # -- 3. Re-read virtual-desktop geometry (monitors may have
            #       changed if user switched display config) -------------
            with mss() as sct:
                monitor = sct.monitors[0] if sct.monitors else {
                    "left": 0, "top": 0, "width": 0, "height": 0,
                }
                screen_left = int(monitor.get("left", 0))
                screen_top = int(monitor.get("top", 0))
                screen_width = int(monitor.get("width", 0))
                screen_height = int(monitor.get("height", 0))

            # -- 4. Attempt screenshot ----------------------------------
            screenshot_ok = False
            image = None
            try:
                with mss() as sct:
                    monitor = sct.monitors[0]
                    shot = sct.grab(monitor)
                    image = Image.frombytes("RGB", shot.size, shot.bgra, "raw", "BGRX")
                screenshot_ok = True
            except Exception as exc:
                eprint(f"Screenshot failed for element picker, using list fallback: {exc}")

            if screenshot_ok and image is not None:
                # =======================================================
                #  OVERLAY MODE: bounding boxes on screenshot
                # =======================================================
                result = {"cancelled": True}
                hover_index = {"value": -1}

                root = tk.Tk()
                root.withdraw()
                root.overrideredirect(True)
                root.attributes("-topmost", True)
                try:
                    root.attributes("-alpha", 0.97)
                except Exception:
                    pass
                root.geometry(
                    f"{screen_width}x{screen_height}{screen_left:+d}{screen_top:+d}"
                )

                canvas = tk.Canvas(
                    root, width=screen_width, height=screen_height,
                    highlightthickness=0, cursor="hand2",
                )
                canvas.pack(fill="both", expand=True)
                photo = ImageTk.PhotoImage(image)
                canvas.create_image(0, 0, image=photo, anchor="nw")

                # Dim overlay
                canvas.create_rectangle(
                    0, 0, screen_width, screen_height,
                    fill="black", stipple="gray25", outline="",
                )

                # -- Draw bounding boxes --------------------------------
                box_ids = []  # (canvas_rect_id, element_dict, bx, by, bw, bh)
                BLUE = "#38bdf8"
                GREEN = "#22c55e"
                HOVER_FILL = "#38bdf8"

                for el in clickable:
                    bb = el.get("boundingBox", {})
                    bx = int(bb.get("x", 0)) - screen_left
                    by = int(bb.get("y", 0)) - screen_top
                    bw = int(bb.get("width", 0))
                    bh = int(bb.get("height", 0))

                    # Skip elements fully outside the virtual screen
                    if bx + bw <= 0 or by + bh <= 0 or bx >= screen_width or by >= screen_height:
                        continue

                    is_input = el.get("isKeyboardFocusable", False)
                    color = GREEN if is_input else BLUE

                    rect_id = canvas.create_rectangle(
                        bx, by, bx + bw, by + bh,
                        outline=color, width=2, fill="", tags="bbox",
                    )
                    box_ids.append((rect_id, el, bx, by, bw, bh))

                # -- Header bar -----------------------------------------
                canvas.create_rectangle(
                    14, 14, 620, 58,
                    fill="#111827", outline="#38bdf8", width=1,
                )
                canvas.create_text(
                    28, 36,
                    text=f"\u2318 Click an element to select it  |  {len(box_ids)} elements  |  Esc to cancel",
                    fill="white", anchor="w",
                    font=("Segoe UI", 12, "bold"),
                )

                # -- Tooltip label (hidden until hover) -----------------
                tooltip_bg = canvas.create_rectangle(0, 0, 0, 0, fill="#1e293b", outline="#38bdf8", width=1, state="hidden")
                tooltip_text = canvas.create_text(0, 0, text="", fill="white", anchor="nw", font=("Segoe UI", 10), state="hidden")

                # -- Hover tracking -------------------------------------
                prev_highlight = {"rect_id": None, "original_outline": None}

                def on_motion(event):
                    mx, my = event.x, event.y
                    best_idx = -1
                    best_area = float("inf")

                    for idx, (rid, el, bx, by, bw, bh) in enumerate(box_ids):
                        if bx <= mx <= bx + bw and by <= my <= by + bh:
                            area = bw * bh
                            if area < best_area:
                                best_area = area
                                best_idx = idx

                    if best_idx == hover_index["value"]:
                        return
                    hover_index["value"] = best_idx

                    # Restore previous highlight
                    if prev_highlight["rect_id"] is not None:
                        canvas.itemconfigure(
                            prev_highlight["rect_id"],
                            outline=prev_highlight["original_outline"],
                            width=2, fill="",
                        )
                        prev_highlight["rect_id"] = None

                    if best_idx < 0:
                        canvas.itemconfigure(tooltip_bg, state="hidden")
                        canvas.itemconfigure(tooltip_text, state="hidden")
                        return

                    rid, el, bx, by, bw, bh = box_ids[best_idx]
                    is_input = el.get("isKeyboardFocusable", False)
                    original_color = GREEN if is_input else BLUE
                    prev_highlight["rect_id"] = rid
                    prev_highlight["original_outline"] = original_color

                    canvas.itemconfigure(
                        rid, outline="#facc15", width=3,
                        fill=HOVER_FILL, stipple="gray25",
                    )

                    # Update tooltip
                    name = el.get("name", "") or ""
                    role = el.get("role", "") or ""
                    auto_id = el.get("automationId", "") or ""
                    tip_parts = []
                    if name:
                        tip_parts.append(f"Name: {name[:60]}")
                    if role:
                        tip_parts.append(f"Role: {role}")
                    if auto_id:
                        tip_parts.append(f"ID: {auto_id[:40]}")
                    tip_parts.append(f"Bounds: {bx},{by} {bw}x{bh}")
                    tip_text = "\n".join(tip_parts)

                    tx = clamp(bx, 10, screen_width - 350)
                    ty = clamp(by - 70, 10, screen_height - 80)
                    if ty >= by - 5:
                        ty = clamp(by + bh + 8, 10, screen_height - 80)

                    canvas.coords(tooltip_text, tx + 8, ty + 6)
                    canvas.itemconfigure(tooltip_text, text=tip_text, state="normal")
                    # Measure text bbox for background
                    tbbox = canvas.bbox(tooltip_text)
                    if tbbox:
                        canvas.coords(tooltip_bg, tbbox[0] - 6, tbbox[1] - 4, tbbox[2] + 6, tbbox[3] + 4)
                        canvas.itemconfigure(tooltip_bg, state="normal")
                    canvas.tag_raise(tooltip_bg)
                    canvas.tag_raise(tooltip_text)

                def on_click(event):
                    nonlocal result
                    idx = hover_index["value"]
                    if idx < 0:
                        return
                    _, el, _, _, _, _ = box_ids[idx]
                    result = {
                        "cancelled": False,
                        "element": el,
                        "screenshotAvailable": True,
                    }
                    root.quit()

                def cancel(event=None):
                    root.quit()

                canvas.bind("<Motion>", on_motion)
                canvas.bind("<ButtonRelease-1>", on_click)
                canvas.bind("<ButtonPress-3>", cancel)
                root.bind("<Escape>", cancel)

                root.deiconify()
                root.focus_force()
                root.mainloop()
                try:
                    root.destroy()
                except Exception:
                    pass

                self.send_response(cmd_id, success=True, data=result)
            else:
                # =======================================================
                #  LIST FALLBACK MODE: searchable list dialog
                # =======================================================
                result = {"cancelled": True}

                root = tk.Tk()
                root.withdraw()
                root.title("Select UI Element")
                root.attributes("-topmost", True)

                dialog_w, dialog_h = 700, 600
                dialog_x = screen_left + (screen_width - dialog_w) // 2
                dialog_y = screen_top + (screen_height - dialog_h) // 2
                root.geometry(f"{dialog_w}x{dialog_h}{dialog_x:+d}{dialog_y:+d}")
                root.configure(bg="#111827")

                # -- Header
                header = tk.Frame(root, bg="#111827")
                header.pack(fill="x", padx=16, pady=(16, 8))

                tk.Label(
                    header, text="\u2318 Select UI Element",
                    fg="white", bg="#111827",
                    font=("Segoe UI", 14, "bold"),
                ).pack(side="left")

                tk.Label(
                    header,
                    text="(Screenshot unavailable \u2014 showing element list)",
                    fg="#94a3b8", bg="#111827",
                    font=("Segoe UI", 10),
                ).pack(side="left", padx=(12, 0))

                # -- Search field
                search_frame = tk.Frame(root, bg="#111827")
                search_frame.pack(fill="x", padx=16, pady=(0, 8))

                search_var = tk.StringVar()
                search_entry = tk.Entry(
                    search_frame, textvariable=search_var,
                    bg="#1e293b", fg="white", insertbackground="white",
                    font=("Segoe UI", 11), relief="flat", bd=0,
                )
                search_entry.pack(fill="x", ipady=6, ipadx=8)
                search_entry.insert(0, "")
                search_entry.focus_set()

                # -- Element listbox
                list_frame = tk.Frame(root, bg="#111827")
                list_frame.pack(fill="both", expand=True, padx=16, pady=(0, 8))

                scrollbar = tk.Scrollbar(list_frame)
                scrollbar.pack(side="right", fill="y")

                listbox = tk.Listbox(
                    list_frame, bg="#1e293b", fg="white",
                    selectbackground="#38bdf8", selectforeground="#111827",
                    font=("Consolas", 10), relief="flat", bd=0,
                    yscrollcommand=scrollbar.set,
                    activestyle="none",
                )
                listbox.pack(fill="both", expand=True)
                scrollbar.config(command=listbox.yview)

                # -- Detail panel at bottom
                detail_var = tk.StringVar(value="Click an element to see details")
                detail_label = tk.Label(
                    root, textvariable=detail_var,
                    fg="#94a3b8", bg="#1e293b",
                    font=("Consolas", 9), anchor="w", justify="left",
                    wraplength=dialog_w - 40,
                )
                detail_label.pack(fill="x", padx=16, pady=(0, 8), ipady=6, ipadx=8)

                # -- Buttons
                btn_frame = tk.Frame(root, bg="#111827")
                btn_frame.pack(fill="x", padx=16, pady=(0, 16))

                # Track filtered elements
                filtered_elements = {"data": list(clickable)}

                def format_element_line(el):
                    name = (el.get("name") or "")[:45]
                    role = el.get("role") or "?"
                    auto_id = (el.get("automationId") or "")[:20]
                    bb = el.get("boundingBox", {})
                    bx, by = bb.get("x", 0), bb.get("y", 0)
                    return f"[{role:12s}]  {name:45s}  {auto_id:20s}  ({bx},{by})"

                def refresh_list(*_args):
                    query = search_var.get().strip().lower()
                    listbox.delete(0, "end")
                    filtered = []
                    for el in clickable:
                        if query:
                            searchable = " ".join([
                                el.get("name") or "",
                                el.get("role") or "",
                                el.get("automationId") or "",
                                el.get("className") or "",
                            ]).lower()
                            if query not in searchable:
                                continue
                        filtered.append(el)
                        listbox.insert("end", format_element_line(el))
                    filtered_elements["data"] = filtered

                def on_select(event):
                    sel = listbox.curselection()
                    if not sel:
                        return
                    idx = sel[0]
                    el = filtered_elements["data"][idx]
                    bb = el.get("boundingBox", {})
                    details = (
                        f"Name: {el.get('name', '')}  |  Role: {el.get('role', '')}  |  "
                        f"AutomationId: {el.get('automationId', '')}  |  "
                        f"Class: {el.get('className', '')}  |  "
                        f"Bounds: {bb.get('x',0)},{bb.get('y',0)} {bb.get('width',0)}x{bb.get('height',0)}"
                    )
                    detail_var.set(details)

                def confirm(event=None):
                    nonlocal result
                    sel = listbox.curselection()
                    if not sel:
                        return
                    idx = sel[0]
                    el = filtered_elements["data"][idx]
                    result = {
                        "cancelled": False,
                        "element": el,
                        "screenshotAvailable": False,
                    }
                    root.quit()

                def cancel(event=None):
                    root.quit()

                search_var.trace_add("write", refresh_list)
                listbox.bind("<<ListboxSelect>>", on_select)
                listbox.bind("<Double-Button-1>", confirm)
                root.bind("<Return>", confirm)
                root.bind("<Escape>", cancel)

                select_btn = tk.Button(
                    btn_frame, text="Select", fg="white", bg="#0ea5e9",
                    activeforeground="white", activebackground="#0284c7",
                    font=("Segoe UI", 10, "bold"), bd=0,
                    padx=20, pady=4, cursor="hand2",
                    command=confirm,
                )
                select_btn.pack(side="right", padx=(8, 0))

                cancel_btn = tk.Button(
                    btn_frame, text="Cancel", fg="#94a3b8", bg="#1e293b",
                    activeforeground="white", activebackground="#334155",
                    font=("Segoe UI", 10), bd=0,
                    padx=14, pady=4, cursor="hand2",
                    command=cancel,
                )
                cancel_btn.pack(side="right")

                refresh_list()
                root.deiconify()
                root.mainloop()
                try:
                    root.destroy()
                except Exception:
                    pass

                self.send_response(cmd_id, success=True, data=result)

        except Exception as exc:
            eprint(f"select_ui_element error: {exc}")
            self.send_response(cmd_id, success=False, error=str(exc))

    def _find_unlock_helper_exe(self):
        """Locate autonion_unlock_helper.exe relative to this script.

        Layout when installed:  {app}/python/desktop_agent.py
                                {app}/autonion_unlock_helper.exe
        Layout in dev build:    python/desktop_agent.py
                                build/windows/x64/runner/Release/autonion_unlock_helper.exe
        """
        script_dir = Path(__file__).resolve().parent  # …/python/
        app_dir = script_dir.parent                   # …/{app} or project root

        # Installed layout: helper is in the parent of the python/ folder
        candidate = app_dir / "autonion_unlock_helper.exe"
        if candidate.is_file():
            return candidate

        # Dev layout: helper is in build/windows/x64/runner/Release/
        candidate = app_dir / "build" / "windows" / "x64" / "runner" / "Release" / "autonion_unlock_helper.exe"
        if candidate.is_file():
            return candidate

        return None

    def _ensure_unlock_task_registered(self):
        """Register the 'Autonion Unlock Helper' scheduled task if missing.

        Returns True if the task is now registered, False otherwise.
        Requires admin privileges to create the task.
        """
        if os.name != "nt":
            return False

        # Check if already registered
        check = subprocess.run(
            ["schtasks", "/Query", "/TN", "Autonion Unlock Helper"],
            capture_output=True, text=True, timeout=10,
        )
        if check.returncode == 0:
            return True  # Already exists

        helper_exe = self._find_unlock_helper_exe()
        if helper_exe is None:
            eprint("  [unlock-setup] autonion_unlock_helper.exe not found")
            return False

        program_data = os.environ.get("ProgramData", r"C:\ProgramData")
        request_path = Path(program_data) / "Autonion Agent" / "Unlock" / "request.json"
        status_path = Path(program_data) / "Autonion Agent" / "Unlock" / "status.json"

        # Ensure the Unlock directory exists with proper permissions
        unlock_dir = request_path.parent
        try:
            unlock_dir.mkdir(parents=True, exist_ok=True)
        except Exception as exc:
            eprint(f"  [unlock-setup] Could not create unlock dir: {exc}")

        # Use XML task import to avoid cmd.exe / schtasks quoting
        # nightmares with paths that contain spaces (e.g. "Program Files").
        import tempfile
        task_xml = (
            '<?xml version="1.0" encoding="UTF-16"?>\n'
            '<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">\n'
            '  <RegistrationInfo>\n'
            '    <Description>Autonion Unlock Helper</Description>\n'
            '  </RegistrationInfo>\n'
            '  <Principals>\n'
            '    <Principal id="Author">\n'
            '      <UserId>S-1-5-18</UserId>\n'
            '      <RunLevel>HighestAvailable</RunLevel>\n'
            '    </Principal>\n'
            '  </Principals>\n'
            '  <Settings>\n'
            '    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>\n'
            '    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>\n'
            '    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>\n'
            '    <AllowHardTerminate>true</AllowHardTerminate>\n'
            '    <AllowStartOnDemand>true</AllowStartOnDemand>\n'
            '    <Enabled>true</Enabled>\n'
            '  </Settings>\n'
            '  <Actions Context="Author">\n'
            '    <Exec>\n'
            f'      <Command>{helper_exe}</Command>\n'
            f'      <Arguments>--request "{request_path}" --status "{status_path}"</Arguments>\n'
            '    </Exec>\n'
            '  </Actions>\n'
            '</Task>\n'
        )

        xml_fd, xml_path = tempfile.mkstemp(suffix=".xml", prefix="autonion_task_")
        try:
            with os.fdopen(xml_fd, "w", encoding="utf-16") as f:
                f.write(task_xml)
            eprint(f"  [unlock-setup] Importing task XML from {xml_path}")
            create_result = subprocess.run(
                [
                    "schtasks", "/Create",
                    "/TN", "Autonion Unlock Helper",
                    "/XML", xml_path,
                    "/F",
                ],
                capture_output=True, text=True, timeout=10,
            )
        finally:
            try:
                os.unlink(xml_path)
            except Exception:
                pass

        if create_result.returncode == 0:
            eprint("  [unlock-setup] Scheduled task registered successfully")
            return True

        eprint(
            f"  [unlock-setup] Failed to register task: "
            f"{(create_result.stderr or create_result.stdout or '').strip()}"
        )
        return False

    def _ensure_unlock_service_installed(self):
        """Ensure the LocalSystem unlock service is installed.

        Non-admin runs can only detect an existing service. Elevated runs can
        install it by asking the helper executable to register itself with the
        Windows Service Control Manager.
        """
        if os.name != "nt":
            return False

        service_name = "AutonionUnlockHelper"
        query = subprocess.run(
            ["sc.exe", "query", service_name],
            capture_output=True, text=True, timeout=10,
        )
        if query.returncode == 0:
            output = f"{query.stdout}\n{query.stderr}"
            if "RUNNING" not in output.upper():
                start = subprocess.run(
                    ["sc.exe", "start", service_name],
                    capture_output=True, text=True, timeout=10,
                )
                start_output = (start.stderr or start.stdout or "").strip()
                if start.returncode != 0 and "already" not in start_output.lower():
                    eprint(f"  [unlock-service] Service exists but could not be started: {start_output}")
                    return False
            return True

        if not ctypes.windll.shell32.IsUserAnAdmin():
            return False

        helper_exe = self._find_unlock_helper_exe()
        if helper_exe is None:
            eprint("  [unlock-service] autonion_unlock_helper.exe not found")
            return False

        result = subprocess.run(
            [str(helper_exe), "--install-service"],
            capture_output=True, text=True, timeout=30,
        )
        if result.returncode == 0:
            eprint("  [unlock-service] Service installed and started")
            return True

        output = (result.stderr or result.stdout or "").strip()
        eprint(f"  [unlock-service] Failed to install service: {output}")
        return False

    def _send_unlock_service_request(self, payload):
        """Send a JSON unlock request to the LocalSystem helper service."""
        pipe_name = r"\\.\pipe\AutonionUnlockHelper"
        kernel32 = ctypes.windll.kernel32
        kernel32.WaitNamedPipeW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD]
        kernel32.WaitNamedPipeW.restype = wintypes.BOOL

        if not kernel32.WaitNamedPipeW(pipe_name, 5000):
            return None

        request_bytes = json.dumps(payload).encode("utf-8")
        try:
            with open(pipe_name, "r+b", buffering=0) as pipe:
                pipe.write(request_bytes)
                pipe.flush()
                chunks = []
                while True:
                    chunk = pipe.read(65536)
                    if not chunk:
                        break
                    chunks.append(chunk)
                    if len(chunk) < 65536:
                        break
        except FileNotFoundError:
            return None
        except OSError as exc:
            if getattr(exc, "winerror", None) in (2, 3, 231):
                return None
            raise RuntimeError(f"Unlock service pipe failed: {exc}")

        if not chunks:
            raise RuntimeError("Unlock service returned no response")

        try:
            return json.loads(b"".join(chunks).decode("utf-8"))
        except json.JSONDecodeError as exc:
            raise RuntimeError(f"Unlock service returned invalid JSON: {exc}")

    def _try_unlock_via_service(self, password):
        """Use the installed LocalSystem Windows service helper when available."""
        if os.name != "nt":
            return None

        if not self._ensure_unlock_service_installed():
            return None

        request_id = uuid.uuid4().hex
        payload = {
            "requestId": request_id,
            "passwordB64": base64.b64encode(
                password.encode("utf-8")
            ).decode("ascii"),
            "createdAt": time.time(),
        }

        response = self._send_unlock_service_request(payload)
        if response is None:
            return None

        data = response.get("data") if isinstance(response, dict) else None
        if response.get("success") is True:
            if isinstance(data, dict):
                log = data.get("log") or ""
                for line in log.splitlines():
                    if line:
                        eprint(f"  [unlock-service] {line}")
                return data
            return {
                "status": "unlock_input_sent",
                "via": "windows_service_helper",
            }

        error = response.get("error") or "Unlock service failed"
        if isinstance(data, dict):
            log = data.get("log") or ""
            detail = "; ".join([line for line in log.splitlines() if line][-8:])
            if detail:
                error = f"{error}. Helper log: {detail}"
        raise RuntimeError(error)

    def _send_unlock_service_control(self, payload):
        if os.name != "nt":
            raise RuntimeError("Pre-login unlock service is only available on Windows")
        if not self._ensure_unlock_service_installed():
            raise RuntimeError("Autonion Unlock Helper service is not installed or running")

        response = self._send_unlock_service_request(payload)
        if response is None:
            raise RuntimeError("Autonion Unlock Helper service pipe is not available")
        if response.get("success") is True:
            return response.get("data") or {}
        raise RuntimeError(response.get("error") or "Unlock service request failed")

    def handle_provision_prelogin_identity(self, command):
        cmd_id = command.get("id")
        payload = command.get("payload", {})
        device_id = (payload.get("deviceId") or "").strip()
        device_name = (payload.get("deviceName") or "").strip()
        if not device_id or not device_name:
            self.send_response(
                cmd_id,
                success=False,
                error="Pre-login identity provisioning requires deviceId and deviceName",
            )
            return

        try:
            result = self._send_unlock_service_control({
                "action": "storePreloginIdentity",
                "requestId": uuid.uuid4().hex,
                "deviceId": device_id,
                "deviceName": device_name,
                "createdAt": time.time(),
            })
            self.send_response(cmd_id, success=True, data=result)
        except Exception as exc:
            self.send_response(cmd_id, success=False, error=str(exc))

    def handle_provision_prelogin_unlock(self, command):
        cmd_id = command.get("id")
        payload = command.get("payload", {})
        flow_id = (payload.get("flowId") or "").strip()
        node_id = (payload.get("nodeId") or "").strip()
        flow_name = (payload.get("flowName") or "").strip()
        password = payload.get("password") or ""
        if not flow_id or not node_id or not password:
            self.send_response(
                cmd_id,
                success=False,
                error="Pre-login unlock provisioning requires flowId, nodeId, and password",
            )
            return

        try:
            result = self._send_unlock_service_control({
                "action": "storePreloginCredential",
                "requestId": uuid.uuid4().hex,
                "flowId": flow_id,
                "nodeId": node_id,
                "flowName": flow_name,
                "passwordB64": base64.b64encode(
                    password.encode("utf-8")
                ).decode("ascii"),
                "createdAt": time.time(),
            })
            self.send_response(cmd_id, success=True, data=result)
        except Exception as exc:
            self.send_response(cmd_id, success=False, error=str(exc))
        finally:
            password = None  # noqa: F841

    def handle_delete_prelogin_unlock(self, command):
        cmd_id = command.get("id")
        payload = command.get("payload", {})
        flow_id = (payload.get("flowId") or "").strip()
        if not flow_id:
            self.send_response(
                cmd_id,
                success=False,
                error="Pre-login unlock delete requires flowId",
            )
            return

        try:
            result = self._send_unlock_service_control({
                "action": "deletePreloginCredential",
                "requestId": uuid.uuid4().hex,
                "flowId": flow_id,
                "createdAt": time.time(),
            })
            self.send_response(cmd_id, success=True, data=result)
        except Exception as exc:
            self.send_response(cmd_id, success=False, error=str(exc))

    def _try_unlock_via_installed_helper(self, password):
        """Use the legacy SYSTEM scheduled task helper when available."""
        if os.name != "nt":
            return None

        program_data = os.environ.get("ProgramData", r"C:\ProgramData")
        unlock_dir = Path(program_data) / "Autonion Agent" / "Unlock"
        request_path = unlock_dir / "request.json"
        status_path = unlock_dir / "status.json"

        if not unlock_dir.exists():
            return None


        request_id = uuid.uuid4().hex
        payload = {
            "requestId": request_id,
            "passwordB64": base64.b64encode(
                password.encode("utf-8")
            ).decode("ascii"),
            "createdAt": time.time(),
        }

        try:
            status_path.unlink(missing_ok=True)
        except Exception:
            pass

        try:
            unlock_dir.mkdir(parents=True, exist_ok=True)
            request_path.write_text(json.dumps(payload), encoding="utf-8")
        except Exception as exc:
            raise RuntimeError(f"Could not write unlock helper request: {exc}")

        result = subprocess.run(
            ["schtasks", "/Run", "/TN", "Autonion Unlock Helper"],
            capture_output=True,
            text=True,
            timeout=10,
        )
        if result.returncode != 0:
            output = (result.stderr or result.stdout or "").strip()
            task_missing = (
                "cannot find" in output.lower()
                or "does not exist" in output.lower()
            )
            if task_missing:
                try:
                    request_path.unlink(missing_ok=True)
                except Exception:
                    pass
                return None

            try:
                request_path.unlink(missing_ok=True)
            except Exception:
                pass
            raise RuntimeError(output or "Failed to start unlock helper task")

        deadline = time.time() + 25
        last_status = None
        while time.time() < deadline:
            if status_path.exists():
                try:
                    status = json.loads(status_path.read_text(encoding="utf-8"))
                    if status.get("requestId") == request_id:
                        if status.get("success") is True:
                            log = status.get("log") or ""
                            for line in log.splitlines():
                                if line:
                                    eprint(f"  [unlock-helper] {line}")
                            return {
                                "status": "unlock_input_sent",
                                "via": "scheduled_task_helper",
                                "message": status.get("message"),
                            }
                        raise RuntimeError(
                            status.get("message") or "Unlock helper failed"
                        )
                    last_status = status
                except json.JSONDecodeError:
                    pass
            time.sleep(0.25)

        raise RuntimeError(
            f"Timed out waiting for unlock helper status "
            f"(last status: {last_status})"
        )

    # ═══════════════════════════════════════════════════════════════
    #  UNLOCK DESKTOP
    # ═══════════════════════════════════════════════════════════════

    def handle_unlock_desktop(self, command):
        """Unlock the Windows lock-screen by typing a password.

        The password arrives via the local stdin JSON pipe (never over the
        network).  It is used once, then discarded from all variables.
        """
        cmd_id = command.get("id")
        payload = command.get("payload", {})
        password = payload.get("password")

        if not password:
            self.send_response(cmd_id, success=False, error="No password provided")
            return

        expected_session = query_console_session().session_id
        helper_errors = []
        try:
            helper_result = self._try_unlock_via_service(password)
            if helper_result is not None:
                self.send_response(cmd_id, success=True, data=confirm_unlock_result(helper_result, expected_session))
                return
        except Exception as exc:
            helper_errors.append(f"service: {exc}")
            eprint(f"Unlock service helper failed: {exc}")
            # A handled request may already have sent the password. Do not submit it again.
            self.send_response(cmd_id, success=False, error=str(exc))
            return

        try:
            helper_result = self._try_unlock_via_installed_helper(password)
            if helper_result is not None:
                self.send_response(cmd_id, success=True, data=confirm_unlock_result(helper_result, expected_session))
                return
        except Exception as exc:
            helper_errors.append(f"legacy task: {exc}")
            eprint(f"Legacy unlock helper failed: {exc}")
            self.send_response(cmd_id, success=False, error=str(exc))
            return

        helper_error = "; ".join(helper_errors)

        if os.name == "nt" and not ctypes.windll.shell32.IsUserAnAdmin():
            message = "Unlock support is not installed or failed to start."
            if helper_error:
                message += f" Helper error: {helper_error}"
            message += (
                " Install or repair Autonion Agent as administrator so the"
                " Autonion Unlock Helper Windows service can be installed."
            )
            self.send_response(cmd_id, success=False, error=message)
            return

        try:
            import tempfile
            import ctypes.wintypes as wt

            # ═══════════════════════════════════════════════════════
            # Launch helper as SYSTEM in the USER'S session via
            # CreateProcessAsUser with a token stolen from
            # winlogon.exe.
            #
            # WHY: SendInput requires SYSTEM integrity to bypass
            # UIPI for the lock screen (LogonUI.exe runs as
            # SYSTEM). But schtasks /RU SYSTEM runs in session 0
            # which has no desktop. We need SYSTEM + user's session.
            #
            # HOW: As admin, enable SeDebugPrivilege → open
            # winlogon.exe in user's session → duplicate its
            # SYSTEM token → CreateProcessAsUser on the Winlogon
            # desktop.
            # ═══════════════════════════════════════════════════════

            # Check admin
            is_admin = ctypes.windll.shell32.IsUserAnAdmin()
            eprint(f"  Running as admin: {bool(is_admin)}")
            if not is_admin:
                raise RuntimeError(
                    "Unlock requires administrator privileges. "
                    "Please run the app from an elevated (admin) terminal."
                )

            advapi32 = ctypes.windll.advapi32
            kernel32 = ctypes.windll.kernel32

            # ── Enable SeDebugPrivilege + SeImpersonatePrivilege ──
            TOKEN_ADJUST_PRIVILEGES = 0x0020
            TOKEN_QUERY = 0x0008
            SE_PRIVILEGE_ENABLED = 0x0002

            class LUID(ctypes.Structure):
                _fields_ = [("LowPart", wt.DWORD), ("HighPart", wt.LONG)]

            class LUID_AND_ATTRIBUTES(ctypes.Structure):
                _fields_ = [("Luid", LUID), ("Attributes", wt.DWORD)]

            class TOKEN_PRIVILEGES(ctypes.Structure):
                _fields_ = [
                    ("PrivilegeCount", wt.DWORD),
                    ("Privileges", LUID_AND_ATTRIBUTES * 1),
                ]

            # Set proper return types for Win32 calls
            kernel32.GetCurrentProcess.restype = wt.HANDLE
            advapi32.OpenProcessToken.argtypes = [
                wt.HANDLE, wt.DWORD, ctypes.POINTER(wt.HANDLE)
            ]
            advapi32.OpenProcessToken.restype = wt.BOOL

            def _enable_privilege(token_handle, priv_name):
                luid = LUID()
                advapi32.LookupPrivilegeValueW(
                    None, priv_name, ctypes.byref(luid)
                )
                tp = TOKEN_PRIVILEGES()
                tp.PrivilegeCount = 1
                tp.Privileges[0].Luid = luid
                tp.Privileges[0].Attributes = SE_PRIVILEGE_ENABLED
                advapi32.AdjustTokenPrivileges(
                    token_handle, False, ctypes.byref(tp), 0, None, None
                )
                return kernel32.GetLastError()

            h_proc_token = wt.HANDLE()
            ok = advapi32.OpenProcessToken(
                kernel32.GetCurrentProcess(),
                TOKEN_ADJUST_PRIVILEGES | TOKEN_QUERY,
                ctypes.byref(h_proc_token),
            )
            eprint(f"  OpenProcessToken: ok={ok}, handle={h_proc_token.value}")

            err1 = _enable_privilege(h_proc_token, "SeDebugPrivilege")
            err2 = _enable_privilege(h_proc_token, "SeImpersonatePrivilege")
            kernel32.CloseHandle(h_proc_token)
            eprint(f"  SeDebugPrivilege: err={err1} (0=OK)")
            eprint(f"  SeImpersonatePrivilege: err={err2} (0=OK)")

            # ── Find winlogon.exe in user's session ──────────────
            TH32CS_SNAPPROCESS = 0x00000002

            class PROCESSENTRY32W(ctypes.Structure):
                _fields_ = [
                    ("dwSize", wt.DWORD),
                    ("cntUsage", wt.DWORD),
                    ("th32ProcessID", wt.DWORD),
                    ("th32DefaultHeapID", ctypes.POINTER(ctypes.c_ulong)),
                    ("th32ModuleID", wt.DWORD),
                    ("cntThreads", wt.DWORD),
                    ("th32ParentProcessID", wt.DWORD),
                    ("pcPriClassBase", wt.LONG),
                    ("dwFlags", wt.DWORD),
                    ("szExeFile", wt.WCHAR * 260),
                ]

            user_session = kernel32.WTSGetActiveConsoleSessionId()
            eprint(f"  User session: {user_session}")

            snap = kernel32.CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0)
            pe = PROCESSENTRY32W()
            pe.dwSize = ctypes.sizeof(PROCESSENTRY32W)

            winlogon_pid = None
            if kernel32.Process32FirstW(snap, ctypes.byref(pe)):
                while True:
                    if pe.szExeFile.lower() == "winlogon.exe":
                        # Check session
                        sess_id = wt.DWORD()
                        kernel32.ProcessIdToSessionId(
                            pe.th32ProcessID, ctypes.byref(sess_id)
                        )
                        if sess_id.value == user_session:
                            winlogon_pid = pe.th32ProcessID
                            break
                    if not kernel32.Process32NextW(snap, ctypes.byref(pe)):
                        break
            kernel32.CloseHandle(snap)

            if not winlogon_pid:
                raise RuntimeError(
                    f"Could not find winlogon.exe in session {user_session}"
                )
            eprint(f"  Found winlogon.exe: PID={winlogon_pid}")

            # ── Duplicate winlogon's SYSTEM token ────────────────
            PROCESS_QUERY_INFORMATION = 0x0400
            TOKEN_DUPLICATE = 0x0002
            TOKEN_ASSIGN_PRIMARY = 0x0001
            TOKEN_ALL_ACCESS = 0x000F01FF
            SecurityImpersonation = 2
            TokenPrimary = 1

            h_winlogon = kernel32.OpenProcess(
                PROCESS_QUERY_INFORMATION, False, winlogon_pid
            )
            if not h_winlogon:
                raise RuntimeError(
                    f"OpenProcess(winlogon) failed: {kernel32.GetLastError()}"
                )

            h_token = wt.HANDLE()
            if not advapi32.OpenProcessToken(
                h_winlogon, TOKEN_DUPLICATE, ctypes.byref(h_token)
            ):
                kernel32.CloseHandle(h_winlogon)
                raise RuntimeError(
                    f"OpenProcessToken(winlogon) failed: {kernel32.GetLastError()}"
                )

            h_dup_token = wt.HANDLE()
            if not advapi32.DuplicateTokenEx(
                h_token,
                TOKEN_ALL_ACCESS,
                None,
                SecurityImpersonation,
                TokenPrimary,
                ctypes.byref(h_dup_token),
            ):
                kernel32.CloseHandle(h_token)
                kernel32.CloseHandle(h_winlogon)
                raise RuntimeError(
                    f"DuplicateTokenEx failed: {kernel32.GetLastError()}"
                )
            kernel32.CloseHandle(h_token)
            kernel32.CloseHandle(h_winlogon)
            eprint("  SYSTEM token duplicated OK")

            # ── Prepare temp files ───────────────────────────────
            tmp_dir = tempfile.gettempdir()
            script_path = os.path.join(tmp_dir, f"_au_{uuid.uuid4().hex[:12]}.py")
            pwd_path = os.path.join(tmp_dir, f"_au_{uuid.uuid4().hex[:12]}.dat")
            log_path = os.path.join(tmp_dir, f"_au_{uuid.uuid4().hex[:12]}.log")
            bat_path = os.path.join(tmp_dir, f"_au_{uuid.uuid4().hex[:12]}.cmd")

            def _cleanup_temp_files():
                for temp_path in [script_path, pwd_path, bat_path]:
                    try:
                        if temp_path == pwd_path and os.path.exists(temp_path):
                            with open(temp_path, "w") as f:
                                f.write("X" * 256)
                        os.remove(temp_path)
                    except FileNotFoundError:
                        pass
                    except Exception:
                        pass

            helper_code = (
                "import ctypes, ctypes.wintypes as wt, sys, os, time\n"
                "\n"
                f'PWD_FILE = r"{pwd_path}"\n'
                f'LOG_FILE = r"{log_path}"\n'
                f'SCRIPT_FILE = r"{script_path}"\n'
                "\n"
                "def log(msg):\n"
                "    print(msg, flush=True)\n"
                "log('OK: helper started')\n"
                "\n"
                "\n"
                "try:\n"
                "    with open(PWD_FILE, 'r') as f:\n"
                "        password = f.read().strip()\n"
                "    with open(PWD_FILE, 'w') as f:\n"
                "        f.write('X' * 256)\n"
                "    os.remove(PWD_FILE)\n"
                "    log('OK: password read and file shredded')\n"
                "except Exception as e:\n"
                "    log(f'ERROR reading password: {e}')\n"
                "    sys.exit(1)\n"
                "\n"
                "if not password:\n"
                "    log('ERROR: empty password')\n"
                "    sys.exit(1)\n"
                "\n"
                "user32 = ctypes.windll.user32\n"
                "kernel32 = ctypes.windll.kernel32\n"
                "\n"
                "INPUT_KEYBOARD = 1\n"
                "KEYEVENTF_UNICODE = 0x0004\n"
                "KEYEVENTF_KEYUP = 0x0002\n"
                "VK_RETURN = 0x0D\n"
                "VK_ESCAPE = 0x1B\n"
                "DESKTOP_ALL_ACCESS = 0x01FF\n"
                "\n"
                "class KEYBDINPUT(ctypes.Structure):\n"
                "    _fields_ = [('wVk', wt.WORD), ('wScan', wt.WORD),\n"
                "                ('dwFlags', wt.DWORD), ('time', wt.DWORD),\n"
                "                ('dwExtraInfo', ctypes.POINTER(ctypes.c_ulong))]\n"
                "class MOUSEINPUT(ctypes.Structure):\n"
                "    _fields_ = [('dx', wt.LONG), ('dy', wt.LONG),\n"
                "                ('mouseData', wt.DWORD), ('dwFlags', wt.DWORD),\n"
                "                ('time', wt.DWORD),\n"
                "                ('dwExtraInfo', ctypes.POINTER(ctypes.c_ulong))]\n"
                "class HARDWAREINPUT(ctypes.Structure):\n"
                "    _fields_ = [('uMsg', wt.DWORD), ('wParamL', wt.WORD), ('wParamH', wt.WORD)]\n"
                "class _U(ctypes.Union):\n"
                "    _fields_ = [('mi', MOUSEINPUT), ('ki', KEYBDINPUT), ('hi', HARDWAREINPUT)]\n"
                "class INPUT(ctypes.Structure):\n"
                "    _fields_ = [('type', wt.DWORD), ('union', _U)]\n"
                "user32.OpenInputDesktop.argtypes = [wt.DWORD, wt.BOOL, wt.DWORD]\n"
                "user32.OpenInputDesktop.restype = wt.HANDLE\n"
                "user32.OpenDesktopW.argtypes = [wt.LPCWSTR, wt.DWORD, wt.BOOL, wt.DWORD]\n"
                "user32.OpenDesktopW.restype = wt.HANDLE\n"
                "user32.SetThreadDesktop.argtypes = [wt.HANDLE]\n"
                "user32.SetThreadDesktop.restype = wt.BOOL\n"
                "user32.CloseDesktop.argtypes = [wt.HANDLE]\n"
                "user32.CloseDesktop.restype = wt.BOOL\n"
                "user32.SendInput.argtypes = [wt.UINT, ctypes.POINTER(INPUT), ctypes.c_int]\n"
                "user32.SendInput.restype = wt.UINT\n"
                "\n"
                "\n"
                "def send_vk(vk):\n"
                "    inp = (INPUT * 2)()\n"
                "    inp[0].type = INPUT_KEYBOARD; inp[0].union.ki.wVk = vk; inp[0].union.ki.dwFlags = 0\n"
                "    inp[1].type = INPUT_KEYBOARD; inp[1].union.ki.wVk = vk; inp[1].union.ki.dwFlags = KEYEVENTF_KEYUP\n"
                "    n = user32.SendInput(2, inp, ctypes.sizeof(INPUT))\n"
                "    log(f'  send_vk(0x{vk:02X}) -> {n}')\n"
                "    return n\n"
                "\n"
                "def send_char(ch):\n"
                "    sc = ord(ch)\n"
                "    inp = (INPUT * 2)()\n"
                "    inp[0].type = INPUT_KEYBOARD; inp[0].union.ki.wVk = 0; inp[0].union.ki.wScan = sc; inp[0].union.ki.dwFlags = KEYEVENTF_UNICODE\n"
                "    inp[1].type = INPUT_KEYBOARD; inp[1].union.ki.wVk = 0; inp[1].union.ki.wScan = sc; inp[1].union.ki.dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP\n"
                "    n = user32.SendInput(2, inp, ctypes.sizeof(INPUT))\n"
                "    return n\n"
                "\n"
                "desktop_ready = False\n"
                "h_desktop = user32.OpenInputDesktop(0, True, DESKTOP_ALL_ACCESS)\n"
                "if h_desktop:\n"
                "    if user32.SetThreadDesktop(h_desktop):\n"
                "        log('OK: switched to input desktop')\n"
                "        desktop_ready = True\n"
                "    else:\n"
                "        log(f'WARN: SetThreadDesktop err={kernel32.GetLastError()}')\n"
                "else:\n"
                "    log(f'WARN: OpenInputDesktop err={kernel32.GetLastError()}')\n"
                "    h_desktop = user32.OpenDesktopW('Winlogon', 0, True, DESKTOP_ALL_ACCESS)\n"
                "    if h_desktop and user32.SetThreadDesktop(h_desktop):\n"
                "        log('OK: switched to Winlogon desktop')\n"
                "        desktop_ready = True\n"
                "if not desktop_ready:\n"
                "    log('ERROR: could not switch to lock-screen input desktop')\n"
                "    sys.exit(4)\n"
                "\n"
                "log('Step 1: dismissing lock overlay...')\n"
                "if send_vk(VK_ESCAPE) != 2:\n"
                "    log('WARN: Escape key was not accepted by SendInput')\n"
                "time.sleep(2.0)\n"
                "\n"
                "# Re-acquire the input desktop after transition.\n"
                "# Pressing Escape switches the input desktop from\n"
                "# LockApp overlay to LogonUI credential screen.\n"
                "# Our thread is still on the OLD desktop - must switch.\n"
                "if h_desktop:\n"
                "    user32.CloseDesktop(h_desktop)\n"
                "    h_desktop = None\n"
                "desktop_ready = False\n"
                "h_desktop = user32.OpenInputDesktop(0, True, DESKTOP_ALL_ACCESS)\n"
                "if h_desktop:\n"
                "    if user32.SetThreadDesktop(h_desktop):\n"
                "        log('OK: re-acquired input desktop after transition')\n"
                "        desktop_ready = True\n"
                "    else:\n"
                "        log(f'WARN: SetThreadDesktop(2) err={kernel32.GetLastError()}')\n"
                "else:\n"
                "    err = kernel32.GetLastError()\n"
                "    log(f'WARN: OpenInputDesktop(2) err={err}')\n"
                "    # Try explicit Winlogon desktop\n"
                "    h_desktop = user32.OpenDesktopW('Winlogon', 0, True, DESKTOP_ALL_ACCESS)\n"
                "    if h_desktop and user32.SetThreadDesktop(h_desktop):\n"
                "        log('OK: re-acquired Winlogon desktop after transition')\n"
                "        desktop_ready = True\n"
                "if not desktop_ready:\n"
                "    log('ERROR: could not re-acquire lock-screen input desktop')\n"
                "    sys.exit(5)\n"
                "\n"
                "log(f'Step 2: typing password ({len(password)} chars)...')\n"
                "typed = 0\n"
                "for idx, ch in enumerate(password, 1):\n"
                "    n = send_char(ch)\n"
                "    if n == 2:\n"
                "        typed += 1\n"
                "    else:\n"
                "        log(f'ERROR: char {idx} SendInput returned {n}')\n"
                "    time.sleep(0.05)\n"
                "log(f'  chars sent: {typed}/{len(password)}')\n"
                "if typed != len(password):\n"
                "    sys.exit(6)\n"
                "time.sleep(0.3)\n"
                "\n"
                "log('Step 3: pressing Enter...')\n"
                "enter_sent = send_vk(VK_RETURN)\n"
                "if enter_sent != 2:\n"
                "    log(f'WARN: Enter key returned {enter_sent}; continuing because password characters were sent')\n"
                "time.sleep(3.0)\n"
                "\n"
                "if h_desktop:\n"
                "    user32.CloseDesktop(h_desktop)\n"
                "password = None\n"
                "log('OK: unlock finished')\n"
                "\n"
                "try:\n"
                "    os.remove(SCRIPT_FILE)\n"
                "except Exception:\n"
                "    pass\n"
            )
            python_exe = sys.executable

            with open(script_path, "w", encoding="utf-8") as f:
                f.write(helper_code)
            with open(pwd_path, "w") as f:
                f.write(password)
            with open(bat_path, "w") as f:
                f.write("@echo off\r\n")
                f.write(f'"{python_exe}" "{script_path}" >> "{log_path}" 2>&1\r\n')
                f.write("exit /b %ERRORLEVEL%\r\n")

            # ── Launch as SYSTEM via CreateProcessAsUser ──────────
            CREATE_NO_WINDOW = 0x08000000
            CREATE_UNICODE_ENVIRONMENT = 0x00000400

            class STARTUPINFOW(ctypes.Structure):
                _fields_ = [
                    ("cb", wt.DWORD), ("lpReserved", wt.LPWSTR),
                    ("lpDesktop", wt.LPWSTR), ("lpTitle", wt.LPWSTR),
                    ("dwX", wt.DWORD), ("dwY", wt.DWORD),
                    ("dwXSize", wt.DWORD), ("dwYSize", wt.DWORD),
                    ("dwXCountChars", wt.DWORD), ("dwYCountChars", wt.DWORD),
                    ("dwFillAttribute", wt.DWORD), ("dwFlags", wt.DWORD),
                    ("wShowWindow", wt.WORD), ("cbReserved2", wt.WORD),
                    ("lpReserved2", ctypes.POINTER(ctypes.c_byte)),
                    ("hStdInput", wt.HANDLE), ("hStdOutput", wt.HANDLE),
                    ("hStdError", wt.HANDLE),
                ]

            class PROCESS_INFORMATION(ctypes.Structure):
                _fields_ = [
                    ("hProcess", wt.HANDLE), ("hThread", wt.HANDLE),
                    ("dwProcessId", wt.DWORD), ("dwThreadId", wt.DWORD),
                ]

            cmd_exe = os.path.join(
                os.environ.get("SystemRoot", r"C:\Windows"),
                "System32",
                "cmd.exe",
            )
            cmd_line = f'"{cmd_exe}" /d /c "{bat_path}"'
            cmd_buffer = ctypes.create_unicode_buffer(cmd_line)

            si = STARTUPINFOW()
            si.cb = ctypes.sizeof(STARTUPINFOW)
            si.lpDesktop = "winsta0\\Winlogon"
            pi = PROCESS_INFORMATION()

            # Use CreateProcessWithTokenW instead of CreateProcessAsUserW.
            # CreateProcessAsUserW requires SeAssignPrimaryTokenPrivilege
            # (only SYSTEM has it). CreateProcessWithTokenW only needs
            # SeImpersonatePrivilege which admin accounts have.
            LOGON_WITH_PROFILE = 0x00000001

            advapi32.CreateProcessWithTokenW.restype = wt.BOOL
            advapi32.CreateProcessWithTokenW.argtypes = [
                wt.HANDLE,      # hToken
                wt.DWORD,       # dwLogonFlags
                wt.LPCWSTR,     # lpApplicationName
                wt.LPWSTR,      # lpCommandLine
                wt.DWORD,       # dwCreationFlags
                ctypes.c_void_p,  # lpEnvironment
                wt.LPCWSTR,     # lpCurrentDirectory
                ctypes.POINTER(STARTUPINFOW),   # lpStartupInfo
                ctypes.POINTER(PROCESS_INFORMATION),  # lpProcessInformation
            ]

            kernel32.WaitForSingleObject.argtypes = [wt.HANDLE, wt.DWORD]
            kernel32.WaitForSingleObject.restype = wt.DWORD
            kernel32.GetExitCodeProcess.argtypes = [wt.HANDLE, ctypes.POINTER(wt.DWORD)]
            kernel32.GetExitCodeProcess.restype = wt.BOOL
            kernel32.TerminateProcess.argtypes = [wt.HANDLE, wt.UINT]
            kernel32.TerminateProcess.restype = wt.BOOL

            eprint("  Launching SYSTEM process via CreateProcessWithTokenW...")
            ok = advapi32.CreateProcessWithTokenW(
                h_dup_token,
                LOGON_WITH_PROFILE,
                cmd_exe,
                cmd_buffer,
                CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT,
                None,
                None,
                ctypes.byref(si),
                ctypes.byref(pi),
            )

            if not ok:
                err = kernel32.GetLastError()
                kernel32.CloseHandle(h_dup_token)
                _cleanup_temp_files()
                raise RuntimeError(f"CreateProcessWithTokenW failed: err={err}")

            eprint(f"  SYSTEM child PID={pi.dwProcessId}")
            kernel32.CloseHandle(h_dup_token)

            # Wait for the child to finish and verify that it really sent input.
            WAIT_TIMEOUT = 0x00000102
            WAIT_FAILED = 0xFFFFFFFF
            STILL_ACTIVE = 259

            wait_result = kernel32.WaitForSingleObject(pi.hProcess, 15000)
            if wait_result == WAIT_TIMEOUT:
                kernel32.TerminateProcess(pi.hProcess, 1)
                kernel32.WaitForSingleObject(pi.hProcess, 2000)

            exit_code = wt.DWORD(STILL_ACTIVE)
            if not kernel32.GetExitCodeProcess(pi.hProcess, ctypes.byref(exit_code)):
                exit_code.value = STILL_ACTIVE

            kernel32.CloseHandle(pi.hProcess)
            kernel32.CloseHandle(pi.hThread)

            time.sleep(0.5)
            log_lines = []
            if os.path.exists(log_path):
                with open(log_path, "r", errors="replace") as f:
                    log_lines = [line.rstrip() for line in f.read().splitlines()]
                for line in log_lines:
                    if line:
                        eprint(f"  [unlock-sys] {line}")
                os.remove(log_path)
            else:
                eprint("  [unlock-sys] No log file found")

            chars_line = next((
                line for line in log_lines if "chars sent:" in line
            ), None)
            typed_ok = False
            if chars_line:
                try:
                    sent_text = chars_line.split("chars sent:", 1)[1].strip()
                    sent, total = sent_text.split("/", 1)
                    typed_ok = int(sent) == int(total) and int(total) > 0
                except Exception:
                    typed_ok = False

            helper_error = None
            if wait_result == WAIT_TIMEOUT:
                helper_error = "Unlock helper timed out before sending input"
            elif wait_result == WAIT_FAILED:
                helper_error = f"Unlock helper wait failed: {kernel32.GetLastError()}"
            elif exit_code.value != 0:
                helper_error = f"Unlock helper exited with code {exit_code.value}"
            elif not log_lines:
                helper_error = "Unlock helper produced no log output"
            elif not any("OK: unlock finished" in line for line in log_lines):
                helper_error = "Unlock helper did not finish"
            elif not typed_ok:
                helper_error = "Unlock helper did not send all password characters"

            detail = "; ".join(log_lines[-8:])
            _cleanup_temp_files()

            if helper_error:
                if detail:
                    raise RuntimeError(f"{helper_error}. Helper log: {detail}")
                raise RuntimeError(helper_error)

            # While elevated, install the LocalSystem unlock service so
            # future non-admin runs can call the helper without UAC.
            try:
                self._ensure_unlock_service_installed()
            except Exception as reg_exc:
                eprint(f"  [unlock-service] Post-unlock service setup failed: {reg_exc}")

            self.send_response(cmd_id, success=True, data=confirm_unlock_result({
                "status": "unlock_input_sent",
                "helperExitCode": exit_code.value,
            }, expected_session))
        except Exception as exc:
            eprint(f"Unlock error: {exc}")
            import traceback; traceback.print_exc(file=sys.stderr)
            self.send_response(cmd_id, success=False, error=str(exc))
        finally:
            # Scrub password from local scope
            password = None  # noqa: F841

    # ═══════════════════════════════════════════════════════════════
    #  ENUMERATE CHILDREN (for Data Iterator node)
    # ═══════════════════════════════════════════════════════════════

    def _iterator_items_for_mode(self, child_elements, sort_by, item_mode, has_child_filter):
        """Return logical iterator items without losing explicit leaf iteration."""
        if has_child_filter or item_mode == "directChildren" or len(child_elements) < 4:
            return child_elements, "directChildren"

        grouped = self._infer_visual_iterator_items(child_elements, sort_by)
        if item_mode == "visualGroups":
            return (grouped, "visualGroups") if grouped else (child_elements, "directChildren")

        if grouped and 1 < len(grouped) < len(child_elements):
            return grouped, "visualGroups"
        return child_elements, "directChildren"

    def _infer_visual_iterator_items(self, child_elements, sort_by):
        visible = [
            e for e in child_elements
            if not e.get("isOffscreen") and e.get("boundingBox", {}).get("width", 0) > 0
            and e.get("boundingBox", {}).get("height", 0) > 0
        ]
        if len(visible) < 4:
            return []

        rows = self._cluster_iterator_rows(visible)
        groups = []
        for row in rows:
            cells = self._cluster_iterator_columns(row)
            if len(cells) == 1 and len(row) <= 1:
                continue
            groups.extend(cells)

        logical_items = []
        for index, group in enumerate(groups):
            if len(group) <= 1:
                logical_items.extend(group)
                continue
            logical_items.append(self._make_visual_iterator_item(group, index))

        if len(logical_items) >= len(child_elements):
            return []
        if sort_by == "horizontal":
            logical_items.sort(key=lambda e: (e["boundingBox"]["x"], e["boundingBox"]["y"]))
        else:
            logical_items.sort(key=lambda e: (e["boundingBox"]["y"], e["boundingBox"]["x"]))
        return logical_items

    def _cluster_iterator_rows(self, elements):
        ordered = sorted(elements, key=lambda e: (e["boundingBox"]["y"], e["boundingBox"]["x"]))
        heights = [max(1, e["boundingBox"]["height"]) for e in ordered]
        gap_threshold = max(48, self._median(heights) * 2.0)
        rows = []
        current = []
        current_bottom = None

        for element in ordered:
            box = element["boundingBox"]
            top = box["y"]
            bottom = top + box["height"]
            if current and current_bottom is not None and top - current_bottom > gap_threshold:
                rows.append(current)
                current = [element]
                current_bottom = bottom
            else:
                current.append(element)
                current_bottom = bottom if current_bottom is None else max(current_bottom, bottom)

        if current:
            rows.append(current)
        return rows

    def _cluster_iterator_columns(self, row):
        if len(row) <= 2:
            return [row]

        ordered = sorted(row, key=lambda e: self._center_x(e))
        centers = [self._center_x(e) for e in ordered]
        gaps = [centers[i + 1] - centers[i] for i in range(len(centers) - 1)]
        positive_gaps = [gap for gap in gaps if gap > 0]
        if not positive_gaps:
            return [row]

        threshold = max(96, self._median(positive_gaps) * 2.5)
        cells = []
        current = [ordered[0]]
        for index, gap in enumerate(gaps):
            if gap > threshold:
                cells.append(current)
                current = [ordered[index + 1]]
            else:
                current.append(ordered[index + 1])
        if current:
            cells.append(current)
        return cells

    def _make_visual_iterator_item(self, group, index):
        left = min(e["boundingBox"]["x"] for e in group)
        top = min(e["boundingBox"]["y"] for e in group)
        right = max(e["boundingBox"]["x"] + e["boundingBox"]["width"] for e in group)
        bottom = max(e["boundingBox"]["y"] + e["boundingBox"]["height"] for e in group)
        text_parts = []
        seen = set()
        for element in sorted(group, key=lambda e: (e["boundingBox"]["y"], e["boundingBox"]["x"])):
            value = (element.get("name") or element.get("value") or "").strip()
            if value and value not in seen:
                text_parts.append(value)
                seen.add(value)
        name = self._truncate(" | ".join(text_parts)) if text_parts else ""
        stable_seed = "|".join(str(e.get("stableId") or e.get("index") or "") for e in group)
        stable_seed += f"|{left},{top},{right},{bottom}"
        stable_id = "iter_group_" + hashlib.sha1(stable_seed.encode("utf-8", errors="ignore")).hexdigest()[:16]
        width = right - left
        height = bottom - top
        return {
            "index": index,
            "name": name,
            "value": name,
            "role": "visual_group",
            "type": "visual_group",
            "automationId": "",
            "className": "AutonionVisualItem",
            "stableId": stable_id,
            "boundingBox": {
                "x": left,
                "y": top,
                "width": width,
                "height": height,
            },
            "centerX": left + width // 2,
            "centerY": top + height // 2,
            "isEnabled": any(e.get("isEnabled", True) for e in group),
            "isOffscreen": all(e.get("isOffscreen", False) for e in group),
            "sourceChildCount": len(group),
        }

    def _center_x(self, element):
        box = element["boundingBox"]
        return box["x"] + box["width"] / 2

    def _median(self, values):
        if not values:
            return 0
        ordered = sorted(values)
        mid = len(ordered) // 2
        if len(ordered) % 2:
            return ordered[mid]
        return (ordered[mid - 1] + ordered[mid]) / 2

    def handle_get_foreground_hwnd(self, command):
        """Return the foreground HWND only when it is a real app window."""
        cmd_id = command.get("id")
        try:
            raw_hwnd = ctypes.windll.user32.GetForegroundWindow()
            hwnd = self._root_hwnd(raw_hwnd)
            if not self._is_automation_target_window(hwnd):
                info = self._describe_window(hwnd) if hwnd else None
                self.send_response(cmd_id, success=True, data={
                    "hwnd": 0,
                    "ignoredHwnd": int(hwnd or 0),
                    "ignoredClassName": (info or {}).get("className"),
                    "ignoredTitle": (info or {}).get("title"),
                    "ignoredReason": "system_or_non_app_window",
                })
                return
            info = self._describe_window(hwnd) or {}
            self.send_response(cmd_id, success=True, data={
                "hwnd": int(hwnd),
                "title": info.get("title"),
                "className": info.get("className"),
                "processId": info.get("processId"),
            })
        except Exception as exc:
            self.send_response(cmd_id, success=False, error=str(exc))

    def handle_focus_window(self, command):
        """Set the foreground window without restoring shell/taskbar windows."""
        cmd_id = command.get("id")
        payload = command.get("payload", {})
        hwnd = self._coerce_hwnd(payload.get("hwnd", 0))
        restore_if_minimized = bool(payload.get("restoreIfMinimized", False))
        try:
            if not hwnd:
                self.send_response(cmd_id, success=False, error="No HWND provided")
                return
            hwnd = self._root_hwnd(hwnd)
            if self._is_system_surface_window(hwnd):
                self.send_response(cmd_id, success=True, data={
                    "hwnd": int(hwnd),
                    "skipped": True,
                    "reason": "system_surface",
                })
                return
            if ctypes.windll.user32.IsIconic(int(hwnd)) and not restore_if_minimized:
                self.send_response(cmd_id, success=True, data={
                    "hwnd": int(hwnd),
                    "skipped": True,
                    "reason": "minimized",
                })
                return
            result = self._activate_window(hwnd, restore_if_minimized=restore_if_minimized)
            self.send_response(cmd_id, success=bool(result), data={"hwnd": int(hwnd)})
        except Exception as exc:
            self.send_response(cmd_id, success=False, error=str(exc))

    def handle_enumerate_children(self, command):
        """Find a UIA container element and return its direct children.

        The container is identified by matching attributes (automationId,
        className, name, role, stableId) against the live UIA tree.  The
        returned children include bounding boxes and text for each item.
        """
        cmd_id = command.get("id")
        payload = command.get("payload", {})
        sort_by = payload.get("sortBy", "auto")  # "auto", "vertical", "horizontal"
        item_mode = payload.get("itemMode", "auto")

        # Identification attributes for the container
        match_stable_id = payload.get("stableId")
        match_automation_id = payload.get("automationId")
        match_class_name = payload.get("className")
        match_name = payload.get("name")
        match_role = payload.get("role")

        # Optional child filters (only iterate children matching these)
        child_role_filter = payload.get("childRoleFilter")  # e.g. "50006"
        child_class_filter = payload.get("childClassNameFilter")  # e.g. "Image"

        try:
            # Refresh the accessibility tree so node_cache is populated
            self._get_accessibility_tree()

            # Step 1: find the container control
            container = None

            # Try stableId first (most reliable)
            if match_stable_id and match_stable_id in self.node_cache:
                container = self.node_cache[match_stable_id]

            # Fallback: scan all cached controls for matching attributes
            if container is None:
                for key, control in self.node_cache.items():
                    if not isinstance(key, str) or key.startswith("node_"):
                        continue  # skip node_id entries, use stableId entries
                    try:
                        matches = True
                        if match_automation_id:
                            if self._safe_attr(control, "AutomationId", "") != match_automation_id:
                                matches = False
                        if match_class_name and matches:
                            if self._safe_attr(control, "ClassName", "") != match_class_name:
                                matches = False
                        if match_name and matches:
                            if self._safe_attr(control, "Name", "") != match_name:
                                matches = False
                        if match_role and matches:
                            ctrl_role = self._get_role_name(self._safe_attr(control, "ControlType"))
                            if ctrl_role != match_role:
                                matches = False
                        if matches:
                            container = control
                            break
                    except Exception:
                        continue

            # Fallback: search from the desktop root by walking the UIA tree.
            # This handles the case where the target app is not the
            # foreground window (e.g. the Autonion overlay is on top).
            if container is None:
                try:
                    root = auto.GetRootControl()

                    def _find_container(control, depth=0):
                        """DFS to find a control matching the target attributes."""
                        if depth > 12 or not control:
                            return None
                        try:
                            ok = True
                            if match_class_name and ok:
                                if self._safe_attr(control, "ClassName", "") != match_class_name:
                                    ok = False
                            if match_automation_id and ok:
                                if self._safe_attr(control, "AutomationId", "") != match_automation_id:
                                    ok = False
                            if match_name and ok:
                                if self._safe_attr(control, "Name", "") != match_name:
                                    ok = False
                            if match_role and ok:
                                ctrl_role = self._get_role_name(self._safe_attr(control, "ControlType"))
                                if ctrl_role != match_role:
                                    ok = False
                            if ok:
                                return control
                        except Exception:
                            pass
                        try:
                            for child in control.GetChildren():
                                result = _find_container(child, depth + 1)
                                if result is not None:
                                    return result
                        except Exception:
                            pass
                        return None

                    found = _find_container(root)
                    if found:
                        container = found
                except Exception as root_err:
                    eprint(f"enumerate_children root fallback error: {root_err}")

            if container is None:
                self.send_response(cmd_id, success=False,
                                   error="Container element not found in the UIA tree")
                return

            # Step 2: enumerate direct children
            try:
                children = container.GetChildren()
            except Exception as child_err:
                self.send_response(cmd_id, success=False,
                                   error=f"Failed to get children: {child_err}")
                return

            child_elements = []
            for idx, child in enumerate(children):
                try:
                    rect = child.BoundingRectangle
                    if rect.width() <= 0 or rect.height() <= 0:
                        continue  # skip invisible/zero-size children

                    name = self._truncate(self._safe_attr(child, "Name", ""))
                    value = ""
                    try:
                        vp = child.GetValuePattern()
                        if vp:
                            value = self._truncate(vp.Value)
                    except Exception:
                        pass

                    automation_id = self._safe_attr(child, "AutomationId", "")
                    class_name = self._safe_attr(child, "ClassName", "")
                    control_type = self._safe_attr(child, "ControlType")
                    stable_id = self._stable_id(
                        control=child, rect=rect, path=f"iter/{idx}",
                        name=name, automation_id=automation_id,
                        class_name=class_name,
                    )

                    child_elements.append({
                        "index": idx,
                        "name": name,
                        "value": value,
                        "role": self._get_role_name(control_type),
                        "type": str(control_type),
                        "automationId": automation_id,
                        "className": class_name,
                        "stableId": stable_id,
                        "boundingBox": {
                            "x": rect.left,
                            "y": rect.top,
                            "width": rect.width(),
                            "height": rect.height(),
                        },
                        "centerX": rect.left + rect.width() // 2,
                        "centerY": rect.top + rect.height() // 2,
                        "isEnabled": bool(self._safe_attr(child, "IsEnabled", True)),
                        "isOffscreen": bool(self._safe_attr(child, "IsOffscreen", False)),
                    })
                except Exception:
                    continue

            # Step 3: apply child filters (if any)
            unfiltered_count = len(child_elements)
            if child_role_filter:
                child_elements = [
                    e for e in child_elements
                    if e["role"] == child_role_filter
                ]
            if child_class_filter:
                child_elements = [
                    e for e in child_elements
                    if e["className"] == child_class_filter
                ]

            # Step 4: infer logical visual items unless direct leaf mode was requested.
            direct_child_count = len(child_elements)
            child_elements, item_mode_used = self._iterator_items_for_mode(
                child_elements, sort_by, item_mode, bool(child_role_filter or child_class_filter)
            )

            # Step 5: sort by the requested direction
            if sort_by == "vertical":
                child_elements.sort(key=lambda e: e["boundingBox"]["y"])
            elif sort_by == "horizontal":
                child_elements.sort(key=lambda e: e["boundingBox"]["x"])
            # "auto" keeps tree order (already the order from GetChildren)

            # Step 6: auto-recurse if container is a Pane with 0 items
            # Common mistake: user picks a parent wrapper (e.g. CtrlNotifySink)
            # instead of the inner list (e.g. DUIListView). Check children
            # for a List/Grid/Tree and use that instead.
            if len(child_elements) == 0 and container is not None:
                inner = self._find_inner_iterable_container(container)
                if inner is not None:
                    eprint("enumerate_children: auto-correcting to inner iterable container")
                    try:
                        inner_children = inner.GetChildren()
                        child_elements = []
                        for idx2, ch in enumerate(inner_children):
                            try:
                                rect2 = ch.BoundingRectangle
                                if rect2.width() <= 0 or rect2.height() <= 0:
                                    continue
                                name2 = self._truncate(self._safe_attr(ch, "Name", ""))
                                value2 = ""
                                try:
                                    vp2 = ch.GetValuePattern()
                                    if vp2:
                                        value2 = self._truncate(vp2.Value)
                                except Exception:
                                    pass
                                aid2 = self._safe_attr(ch, "AutomationId", "")
                                cn2 = self._safe_attr(ch, "ClassName", "")
                                ct2 = self._safe_attr(ch, "ControlType")
                                sid2 = self._stable_id(
                                    control=ch, rect=rect2, path=f"iter/{idx2}",
                                    name=name2, automation_id=aid2, class_name=cn2,
                                )
                                child_elements.append({
                                    "index": idx2,
                                    "name": name2,
                                    "value": value2,
                                    "role": self._get_role_name(ct2),
                                    "type": str(ct2),
                                    "automationId": aid2,
                                    "className": cn2,
                                    "stableId": sid2,
                                    "boundingBox": {
                                        "x": rect2.left,
                                        "y": rect2.top,
                                        "width": rect2.width(),
                                        "height": rect2.height(),
                                    },
                                    "centerX": rect2.left + rect2.width() // 2,
                                    "centerY": rect2.top + rect2.height() // 2,
                                    "isEnabled": bool(self._safe_attr(ch, "IsEnabled", True)),
                                    "isOffscreen": bool(self._safe_attr(ch, "IsOffscreen", False)),
                                })
                            except Exception:
                                continue
                        unfiltered_count = len(child_elements)
                        direct_child_count = len(child_elements)
                        item_mode_used = "directChildren"
                    except Exception:
                        pass

            # Step 7: determine container suitability
            suitability = self._container_suitability(container)

            self.send_response(cmd_id, success=True, data={
                "children": child_elements,
                "count": len(child_elements),
                "unfilteredCount": unfiltered_count,
                "directChildCount": direct_child_count,
                "itemModeUsed": item_mode_used,
                "containerSuitability": suitability,
            })
        except Exception as exc:
            eprint(f"enumerate_children error: {exc}")
            self.send_response(cmd_id, success=False, error=str(exc))


    # ═══════════════════════════════════════════════════════════════
    #  CONTAINER SUITABILITY & AUTO-RECURSE HELPERS
    # ═══════════════════════════════════════════════════════════════

    # UIA control type IDs for iterable containers
    _ITERABLE_CONTROL_TYPES = {
        50008,   # List
        50012,   # DataGrid
        50023,   # Tree
        50025,   # Tab
    }

    # ClassNames that typically indicate iterable containers
    _ITERABLE_CLASS_HINTS = {
        "listview", "duilistview", "syslistview32", "listbox",
        "datagridview", "treeview", "systreeview32", "tabcontrol",
        "gridview", "itemscontrol", "scrollviewer",
    }

    def _container_suitability(self, container):
        """Return a suitability label for the container element.

        Returns one of: "list", "tree", "grid", "tab", "pane", "unknown".
        """
        if container is None:
            return "unknown"
        try:
            ct = self._safe_attr(container, "ControlType")
            ct_int = int(ct) if ct else 0
        except (ValueError, TypeError):
            ct_int = 0

        if ct_int == 50008:
            return "list"
        if ct_int == 50023:
            return "tree"
        if ct_int == 50012:
            return "grid"
        if ct_int == 50025:
            return "tab"

        # Check className as a hint
        cn = self._safe_attr(container, "ClassName", "").lower()
        aid = self._safe_attr(container, "AutomationId", "").lower()
        for hint in self._ITERABLE_CLASS_HINTS:
            if hint in cn or hint in aid:
                return "list"

        if ct_int == 50033:  # Pane
            return "pane"
        return "unknown"

    def _find_inner_iterable_container(self, container, depth=0):
        """Recursively search immediate children for an iterable container.

        If the selected element is a generic Pane, look up to 3 levels deep
        for a child that is a List, Grid, Tree, etc.
        """
        if depth > 3 or container is None:
            return None
        try:
            for child in container.GetChildren():
                try:
                    ct = self._safe_attr(child, "ControlType")
                    ct_int = int(ct) if ct else 0
                except (ValueError, TypeError):
                    ct_int = 0

                if ct_int in self._ITERABLE_CONTROL_TYPES:
                    return child

                cn = self._safe_attr(child, "ClassName", "").lower()
                aid = self._safe_attr(child, "AutomationId", "").lower()
                for hint in self._ITERABLE_CLASS_HINTS:
                    if hint in cn or hint in aid:
                        return child

                # Recurse into Pane children
                if ct_int == 50033:
                    inner = self._find_inner_iterable_container(child, depth + 1)
                    if inner is not None:
                        return inner
        except Exception:
            pass
        return None

    def handle_preview_children(self, command):
        """Lightweight preview: returns count and first 10 items.

        Uses the same container-finding logic as enumerate_children but
        returns only summaries for the UI preview dialog.
        """
        cmd_id = command.get("id")
        payload = command.get("payload", {})

        match_stable_id = payload.get("stableId")
        match_automation_id = payload.get("automationId")
        match_class_name = payload.get("className")
        match_name = payload.get("name")
        match_role = payload.get("role")

        try:
            self._get_accessibility_tree()

            container = None
            if match_stable_id and match_stable_id in self.node_cache:
                container = self.node_cache[match_stable_id]

            if container is None:
                for key, control in self.node_cache.items():
                    if not isinstance(key, str) or key.startswith("node_"):
                        continue
                    try:
                        matches = True
                        if match_automation_id:
                            if self._safe_attr(control, "AutomationId", "") != match_automation_id:
                                matches = False
                        if match_class_name and matches:
                            if self._safe_attr(control, "ClassName", "") != match_class_name:
                                matches = False
                        if match_name and matches:
                            if self._safe_attr(control, "Name", "") != match_name:
                                matches = False
                        if match_role and matches:
                            ctrl_role = self._get_role_name(self._safe_attr(control, "ControlType"))
                            if ctrl_role != match_role:
                                matches = False
                        if matches:
                            container = control
                            break
                    except Exception:
                        continue

            if container is None:
                self.send_response(cmd_id, success=True, data={
                    "count": 0,
                    "items": [],
                    "containerSuitability": "unknown",
                    "error": "Container not found in the accessibility tree",
                })
                return

            suitability = self._container_suitability(container)
            children = container.GetChildren()

            items = []
            total = 0
            for idx, child in enumerate(children):
                try:
                    rect = child.BoundingRectangle
                    if rect.width() <= 0 or rect.height() <= 0:
                        continue
                    total += 1
                    if len(items) < 10:
                        name = self._truncate(self._safe_attr(child, "Name", ""), 60)
                        cn = self._safe_attr(child, "ClassName", "")
                        ct = self._safe_attr(child, "ControlType")
                        items.append({
                            "name": name,
                            "className": cn,
                            "role": self._get_role_name(ct),
                        })
                except Exception:
                    continue

            # If zero children but has inner iterable, report that
            auto_corrected = False
            if total == 0:
                inner = self._find_inner_iterable_container(container)
                if inner is not None:
                    auto_corrected = True
                    suitability = self._container_suitability(inner)
                    try:
                        for idx, ch in enumerate(inner.GetChildren()):
                            try:
                                rect = ch.BoundingRectangle
                                if rect.width() <= 0 or rect.height() <= 0:
                                    continue
                                total += 1
                                if len(items) < 10:
                                    name = self._truncate(self._safe_attr(ch, "Name", ""), 60)
                                    cn = self._safe_attr(ch, "ClassName", "")
                                    ct = self._safe_attr(ch, "ControlType")
                                    items.append({
                                        "name": name,
                                        "className": cn,
                                        "role": self._get_role_name(ct),
                                    })
                            except Exception:
                                continue
                    except Exception:
                        pass

            self.send_response(cmd_id, success=True, data={
                "count": total,
                "items": items,
                "containerSuitability": suitability,
                "autoCorrected": auto_corrected,
            })
        except Exception as exc:
            eprint(f"preview_children error: {exc}")
            self.send_response(cmd_id, success=False, error=str(exc))

    def _capture_screenshot(self, tier):
        self.last_screenshot_info = {}
        self.pending_capture_bounds = None
        if tier not in ("treeWithThumbnail", "treeWithFullScreenshot"):
            return {}

        errors = []
        for source, capture in (
            ("mss", self._capture_with_mss),
            ("pyautogui", self._capture_with_pyautogui),
            ("imagegrab", self._capture_with_imagegrab),
            ("printwindow", self._capture_with_printwindow),
        ):
            try:
                image = capture()
                return self._encode_screenshot(image, tier=tier, source=source)
            except Exception as exc:
                errors.append(f"{source}: {exc}")
                eprint(f"Screenshot capture failed via {source}: {exc}")

        return {"error": "; ".join(errors)}

    def _capture_with_mss(self):
        from PIL import Image

        with mss() as sct:
            monitor = sct.monitors[0] if sct.monitors else {"left": 0, "top": 0, "width": 0, "height": 0}
            left = int(monitor.get("left", 0))
            top = int(monitor.get("top", 0))
            width = int(monitor.get("width", 0))
            height = int(monitor.get("height", 0))
            self.pending_capture_bounds = (left, top, left + width - 1, top + height - 1)
            shot = sct.grab(monitor)
            return Image.frombytes("RGB", shot.size, shot.bgra, "raw", "BGRX")

    def _capture_with_pyautogui(self):
        image = pyautogui.screenshot()
        self.pending_capture_bounds = (0, 0, image.width - 1, image.height - 1)
        return image

    def _capture_with_imagegrab(self):
        from PIL import ImageGrab

        self.pending_capture_bounds = self.last_virtual_bounds
        return ImageGrab.grab(all_screens=True)

    def _capture_with_printwindow(self):
        import ctypes
        from ctypes import wintypes
        from PIL import Image

        hwnd = int(self.active_window_info.get("handle") or 0)
        if not hwnd:
            raise RuntimeError("active window handle is unavailable")

        user32 = ctypes.windll.user32
        gdi32 = ctypes.windll.gdi32

        class RECT(ctypes.Structure):
            _fields_ = [
                ("left", wintypes.LONG),
                ("top", wintypes.LONG),
                ("right", wintypes.LONG),
                ("bottom", wintypes.LONG),
            ]

        class BITMAPINFOHEADER(ctypes.Structure):
            _fields_ = [
                ("biSize", wintypes.DWORD),
                ("biWidth", wintypes.LONG),
                ("biHeight", wintypes.LONG),
                ("biPlanes", wintypes.WORD),
                ("biBitCount", wintypes.WORD),
                ("biCompression", wintypes.DWORD),
                ("biSizeImage", wintypes.DWORD),
                ("biXPelsPerMeter", wintypes.LONG),
                ("biYPelsPerMeter", wintypes.LONG),
                ("biClrUsed", wintypes.DWORD),
                ("biClrImportant", wintypes.DWORD),
            ]

        class BITMAPINFO(ctypes.Structure):
            _fields_ = [
                ("bmiHeader", BITMAPINFOHEADER),
                ("bmiColors", wintypes.DWORD * 3),
            ]

        rect = RECT()
        if not user32.GetWindowRect(hwnd, ctypes.byref(rect)):
            raise RuntimeError("GetWindowRect failed")

        width = rect.right - rect.left
        height = rect.bottom - rect.top
        if width <= 0 or height <= 0:
            raise RuntimeError(f"invalid active window size: {width}x{height}")
        self.pending_capture_bounds = (rect.left, rect.top, rect.right - 1, rect.bottom - 1)

        window_dc = user32.GetWindowDC(hwnd)
        if not window_dc:
            raise RuntimeError("GetWindowDC failed")

        memory_dc = gdi32.CreateCompatibleDC(window_dc)
        bitmap = gdi32.CreateCompatibleBitmap(window_dc, width, height)
        old_object = gdi32.SelectObject(memory_dc, bitmap)

        try:
            captured = user32.PrintWindow(hwnd, memory_dc, 2)
            if not captured:
                captured = user32.PrintWindow(hwnd, memory_dc, 0)
            if not captured:
                raise RuntimeError("PrintWindow failed")

            bmi = BITMAPINFO()
            bmi.bmiHeader.biSize = ctypes.sizeof(BITMAPINFOHEADER)
            bmi.bmiHeader.biWidth = width
            bmi.bmiHeader.biHeight = -height
            bmi.bmiHeader.biPlanes = 1
            bmi.bmiHeader.biBitCount = 32
            bmi.bmiHeader.biCompression = 0

            buffer = ctypes.create_string_buffer(width * height * 4)
            result = gdi32.GetDIBits(
                memory_dc,
                bitmap,
                0,
                height,
                buffer,
                ctypes.byref(bmi),
                0,
            )
            if result == 0:
                raise RuntimeError("GetDIBits failed")

            return Image.frombuffer(
                "RGB",
                (width, height),
                buffer,
                "raw",
                "BGRX",
                0,
                1,
            )
        finally:
            if old_object:
                gdi32.SelectObject(memory_dc, old_object)
            if bitmap:
                gdi32.DeleteObject(bitmap)
            if memory_dc:
                gdi32.DeleteDC(memory_dc)
            user32.ReleaseDC(hwnd, window_dc)

    def _encode_screenshot(self, image, tier, source):
        if image.mode != "RGB":
            image = image.convert("RGB")

        left, top, right, bottom = self.pending_capture_bounds or self.last_virtual_bounds
        capture_width = right - left + 1
        capture_height = bottom - top + 1

        max_size = (1280, 720) if tier == "treeWithThumbnail" else (1920, 1080)
        image.thumbnail(max_size)

        with io.BytesIO() as buf:
            image.save(buf, format="PNG", optimize=True)
            raw = buf.getvalue()

        self.last_screenshot_info = {
            "width": image.width,
            "height": image.height,
            "virtualLeft": left,
            "virtualTop": top,
            "virtualWidth": capture_width,
            "virtualHeight": capture_height,
        }

        return {
            "base64": base64.b64encode(raw).decode("utf-8"),
            "hash": hashlib.sha1(raw).hexdigest()[:16],
            "width": image.width,
            "height": image.height,
            "source": source,
        }

    def _get_role_name(self, control_type):
        type_str = str(control_type)
        return type_str.replace("ControlType", "").replace("Control", "")

    def _control_type_set(self, names):
        values = set()
        for name in names:
            value = getattr(auto.ControlType, name, None)
            if value is not None:
                values.add(value)
        return values

    def _safe_attr(self, control, attr_name, default=""):
        try:
            value = getattr(control, attr_name)
            if value is None:
                return default
            return value
        except Exception:
            return default

    def _stable_id(self, control, rect, path, name, automation_id, class_name):
        control_type = self._safe_attr(control, "ControlType")
        framework_id = self._safe_attr(control, "FrameworkId", "")
        # NOTE: process_id and bucketed_bounds are intentionally excluded.
        # process_id changes on every app restart; bucketed_bounds shift when
        # the window is moved or resized.  Excluding them makes the stable ID
        # truly persistent across sessions so saved flows remain valid.
        raw = "|".join([
            str(framework_id),
            str(automation_id),
            str(class_name),
            str(control_type),
            str(name or ""),
            path,
        ])
        return "uia_" + hashlib.sha1(raw.encode("utf-8", errors="ignore")).hexdigest()[:16]

    def _truncate(self, value, limit=100):
        value = "" if value is None else str(value)
        return value if len(value) <= limit else value[: limit - 3] + "..."

    def _hash_json(self, value):
        raw = json.dumps(value, sort_keys=True, ensure_ascii=True, separators=(",", ":"))
        return hashlib.sha1(raw.encode("utf-8", errors="ignore")).hexdigest()[:16]


if __name__ == "__main__":
    agent = DesktopAgent()
    agent.run()
