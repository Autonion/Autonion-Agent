"""Bounded, conditional edits on the foreground Windows Notepad document."""
import ctypes
from ctypes import wintypes
import time

_MAX_UNITS = 4096  # EM_GETSEL packs two 16-bit offsets.
_WM_GETTEXT, _WM_GETTEXTLENGTH = 0x000D, 0x000E
_EM_GETSEL, _EM_SETSEL, _EM_REPLACESEL = 0x00B0, 0x00B1, 0x00C2


def _message(hwnd, msg, wp=0, lp=0):
    result = ctypes.c_size_t()
    if not ctypes.windll.user32.SendMessageTimeoutW(
        wintypes.HWND(hwnd), msg, wp, lp, 0x0002, 1200, ctypes.byref(result)
    ):
        raise RuntimeError("Notepad did not respond. The operation was not retried.")
    return result.value


def _units(text):
    return len(text.encode("utf-16-le")) // 2


def _offset(text, pos, native_newlines):
    # Dart strings, RichEdit and EM_GETSEL count UTF-16 code units.
    if not 0 <= pos <= _units(text):
        raise ValueError("Selection is outside the document.")
    prefix = text.encode("utf-16-le")[:pos * 2].decode("utf-16-le")
    return pos + prefix.count("\n") if native_newlines else pos


def _snapshot(root, hwnd, classic):
    if _message(hwnd, _WM_GETTEXTLENGTH) > _MAX_UNITS:
        raise ValueError("The document is too large for a verified short edit.")
    buf = ctypes.create_unicode_buffer(_MAX_UNITS + 2)
    n = _message(hwnd, _WM_GETTEXT, len(buf), buf)
    if n > _MAX_UNITS or _units(buf.value) != n:
        raise RuntimeError("Notepad returned incomplete document text.")
    raw = buf.value
    text = raw.replace("\r\n", "\n").replace("\r", "\n")
    packed = _message(hwnd, _EM_GETSEL)
    start, end = packed & 0xffff, (packed >> 16) & 0xffff
    if classic:
        # Classic Edit counts CR+LF as two units. RichEdit uses a single CR.
        data = raw.encode("utf-16-le")
        start, end = [p - data[:p*2].decode("utf-16-le").count("\r\n") for p in (start, end)]
    if not 0 <= start <= end <= _units(text):
        raise RuntimeError("Notepad returned an invalid selection.")
    return dict(window=root, editor=hwnd, text=text, start=start, end=end)


def _focused(agent, auto):
    root = agent._get_foreground_top_level_hwnd()
    if not root or agent._get_window_class_name(root).lower() != "notepad":
        return None
    info = agent._describe_window(root) or {}
    if str(info.get("processName", "")).lower() != "notepad.exe":
        raise RuntimeError("Could not verify the Notepad process.")
    # Ask UI Automation for the focused control directly. Walking every tab
    # and toolbar can exhaust the general screen scan before it sees the editor.
    control = auto.GetFocusedControl()
    hwnd = agent._coerce_hwnd(agent._safe_attr(control, "NativeWindowHandle", 0))
    kind = agent._get_window_class_name(hwnd).lower() if hwnd else ""
    if (not hwnd or agent._root_hwnd(hwnd) != root
            or (kind != "edit" and not kind.startswith("richedit"))
            or agent._safe_attr(control, "ControlType", 0) not in (50004, 50030)
            or not agent._safe_attr(control, "HasKeyboardFocus", False)
            or not agent._safe_attr(control, "IsEnabled", False)
            or agent._safe_attr(control, "IsOffscreen", True)
            or agent._safe_attr(control, "IsPassword", False)
            or not agent._is_foreground_window(root)):
        raise RuntimeError("The Notepad document does not have keyboard focus.")
    return root, hwnd, kind == "edit"


def notepad_request(agent, auto, payload):
    target = _focused(agent, auto)
    if target is None:
        if payload.get("before") is None:
            return {"available": False}
        raise RuntimeError("Notepad lost focus before the edit.")
    root, hwnd, classic = target
    current = _snapshot(*target)
    before = payload.get("before")
    if before is None:
        return current
    if current != before or _focused(agent, auto) != target:
        raise RuntimeError("Notepad changed while planning the edit. No input sent.")
    text = current["text"]
    start, end = payload["start"], payload["end"]
    if type(start) is not int or type(end) is not int or start > end:
        raise ValueError("Invalid selection.")
    left, right = [_offset(text, p, classic) for p in (start, end)]
    replacement = payload.get("insert")
    if replacement is not None:
        if (not isinstance(replacement, str) or not replacement or "\x00" in replacement
                or "\r" in replacement or _units(text) + _units(replacement) - (end-start) > _MAX_UNITS):
            raise ValueError("Invalid or oversized Notepad edit.")
    selected = dict(current, start=start, end=end)
    if current != selected:
        _message(hwnd, _EM_SETSEL, left, right)
        if _snapshot(*target) != selected:
            raise RuntimeError("The requested text range could not be selected.")
    if replacement is not None:
        if _focused(agent, auto) != target:
            raise RuntimeError("Notepad lost focus before insertion.")
        value = replacement.replace("\n", "\r\n")
        _message(hwnd, _EM_REPLACESEL, 1, ctypes.c_wchar_p(value))
    # Re-read only. A delayed observation must never duplicate a write.
    for _ in range(3):
        if _focused(agent, auto) != target:
            raise RuntimeError("Notepad changed during verification.")
        result = _snapshot(*target)
        if replacement is None or result != selected:
            return result
        time.sleep(0.055)
    return result
