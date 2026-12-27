"""Small verified operations on a foreground Explorer view or Paint canvas."""
import ctypes
from ctypes import wintypes
import ntpath
import re
import time


def _foreground(agent, exe):
    hwnd = agent._get_foreground_top_level_hwnd()
    window = agent._describe_window(hwnd) if hwnd else None
    if (not window or window.get("processName", "").lower() != exe
            or window.get("isCloaked") or window.get("isMinimized")
            or not window.get("isVisible") or not agent._is_foreground_window(hwnd)):
        raise RuntimeError(f"Bring {exe} to the foreground before this operation.")
    return hwnd


def _items(collection):
    # FolderItems is a COM collection with zero-based Item indexes.
    count = int(collection.Count)
    if not 0 <= count <= 500:
        raise ValueError("The folder is too large for a verified selection.")
    return [collection.Item(i) for i in range(count)]


def _select_matches(view, prefix, expected, check, stem=None):
    if stem is not None:
        if (prefix is not None or expected != 1 or not isinstance(stem, str)
                or not re.fullmatch(r"[\w '-]{1,80}", stem)):
            raise ValueError("Expected a single plain file name.")
    elif not isinstance(prefix, str) or not re.fullmatch(r"[a-z0-9]+", prefix):
        raise ValueError("A file name prefix is required.")
    if expected is not None and (type(expected) is not int or not 1 <= expected <= 100):
        raise ValueError("Invalid file count.")
    folder = view.Folder.Self.Path
    matches = [item for item in _items(view.Folder.Items())
               if item.IsFileSystem and not item.IsFolder
               and (ntpath.splitext(ntpath.basename(item.Path))[0].casefold() == stem.casefold()
                    if stem else item.Name.casefold().startswith(prefix))]
    paths = {item.Path for item in matches}
    if (not paths or len(paths) != len(matches) or len(paths) > 100
            or (expected is not None and len(paths) != expected)):
        raise RuntimeError("The folder does not contain the requested number of matching files.")

    def verify_view():
        check()
        if view.Folder.Self.Path != folder:
            raise RuntimeError("The Explorer folder changed during selection.")

    for index, item in enumerate(matches):
        verify_view()
        # SVSI_SELECT plus DESELECTOTHERS, ENSUREVISIBLE and FOCUSED on the
        # first item only. Later items extend rather than replace the set.
        view.SelectItem(item, 1 if index else 1 | 4 | 8 | 16)
    for _ in range(5):
        verify_view()
        selected = {item.Path for item in _items(view.SelectedItems())}
        if selected == paths:
            return {"status": "executed", "verified": True, "selectedCount": len(paths)}
        time.sleep(0.1)
    raise RuntimeError("Explorer did not confirm the complete selection.")


def _explorer(agent):
    from comtypes.client import CreateObject

    hwnd = _foreground(agent, "explorer.exe")
    if agent._get_window_class_name(hwnd) not in ("CabinetWClass", "ExploreWClass"):
        raise RuntimeError("The current window is not a File Explorer folder.")
    shell = CreateObject("Shell.Application", dynamic=True)
    windows = shell.Windows()

    def active_tab():
        candidates = [item for item in _items(windows) if int(item.HWND) == hwnd]
        if len(candidates) != 1 or not agent._is_foreground_window(hwnd):
            raise RuntimeError("Cannot identify a unique foreground Explorer tab.")
        return candidates[0]

    return hwnd, shell, active_tab


def _navigate_computer(agent, auto, mouse, hwnd):
    root = auto.ControlFromHandle(hwnd)
    item = root.TreeItemControl(Name="This PC")
    if not item.Exists(2, 0.1) or item.IsOffscreen or not item.IsEnabled:
        raise RuntimeError("This PC is not visible in the Explorer navigation pane.")
    r = item.BoundingRectangle
    x, y = (r.left + r.right) // 2, (r.top + r.bottom) // 2
    user = ctypes.windll.user32
    user.WindowFromPoint.argtypes = [wintypes.POINT]
    user.WindowFromPoint.restype = wintypes.HWND
    if (not agent._is_foreground_window(hwnd)
            or agent._root_hwnd(user.WindowFromPoint(wintypes.POINT(x, y))) != hwnd):
        raise RuntimeError("The Explorer navigation pane is covered.")
    mouse.click(x, y)


def explorer_location(agent, auto, keyboard, payload):
    hwnd, _, active_tab = _explorer(agent)
    # Verify the Computer shell folder's identity, not a folder with a similar name.
    target = "::{20d04fe0-3aea-1069-a2d8-08002b30309d}"

    def at_computer(tab):
        return tab.Document.Folder.Self.Path.casefold() == target

    tab = active_tab()
    operation = payload.get("operation")
    if operation == "computer":
        if not at_computer(tab):
            _navigate_computer(agent, auto, keyboard, hwnd)
        for _ in range(25):
            time.sleep(0.12)
            tab = active_tab()
            if at_computer(tab):
                break
        else:
            raise RuntimeError("Explorer did not reach This PC.")
    elif operation == "address":
        if payload.get("window") != hwnd or not at_computer(tab):
            raise RuntimeError("Explorer changed before selecting the address bar.")
        keyboard.hotkey("ctrl", "l")
        for _ in range(10):
            time.sleep(0.12)
            if not at_computer(active_tab()):
                raise RuntimeError("The active Explorer location changed.")
            control = auto.GetFocusedControl()
            if (control and control.HasKeyboardFocus
                    and control.ControlType == auto.ControlType.EditControl
                    and "address" in control.Name.lower()
                    and agent._selection_state(control) == "all"):
                break
        else:
            raise RuntimeError("Explorer did not confirm the address selection.")
    else:
        raise ValueError("Unsupported Explorer operation.")
    return {"verified": True, "status": "executed", "window": hwnd}


def select_files(agent, payload):
    _, _, active_tab = _explorer(agent)

    def active_view():
        return active_tab().Document

    view = active_view()
    def check():
        if active_view().Folder.Self.Path != view.Folder.Self.Path:
            raise RuntimeError("The active Explorer tab changed.")
    return _select_matches(view, payload.get("prefix"), payload.get("count"), check,
                           payload.get("stem"))


_PALETTE = {"blue": "Indigo", "green": "Green", "red": "Red",
            "orange": "Orange", "purple": "Purple", "black": "Black"}
_SIZES = {"small": 0.28, "medium": 0.48, "large": 0.70}


def _rectangle_bounds(width, height, size):
    if min(width, height) < 100:
        raise RuntimeError("The visible Paint canvas is too small.")
    margin = (1 - _SIZES[size]) / 2
    x, y = round(width * margin), round(height * margin)
    return x, y, width - x, height - y


def _rectangle_visible(image, bounds, rgb):
    """Require color across each edge, allowing for zoom and anti-aliasing."""
    x, y, right, bottom = bounds
    # At fit-to-window zoom, narrow strokes blend with the white canvas.
    # Reject white and wrong hues even if an edge is only partially covered.
    contrast = 255 - min(rgb)
    if contrast < 80:
        return False

    def near(px, py, vertical):
        for delta in range(-5, 6):
            point = (px + delta, py) if vertical else (px, py + delta)
            color = image.getpixel(point)
            coverage = min(1.0, (255 - min(color)) / contrast)
            if coverage < 0.32:
                continue
            if max(abs(a - (255 - (255 - b) * coverage)) for a, b in zip(color, rgb)) <= 35:
                return True
        return False

    for vertical in (False, True):
        start, end = (y, bottom) if vertical else (x, right)
        for fixed in ((x, right) if vertical else (y, bottom)):
            points = [round(start + (end - start) * i / 20) for i in range(1, 20)]
            hits = sum(near(fixed, v, True) if vertical else near(v, fixed, False)
                       for v in points)
            if hits < 14:
                return False
    return True


def _screen(box):
    from PIL import Image
    from mss import mss
    with mss() as capture:
        frame = capture.grab(box)
        return Image.frombytes("RGB", frame.size, frame.bgra, "raw", "BGRX")


def paint_rectangle(agent, auto, mouse, payload):
    color, size = payload.get("color"), payload.get("size")
    if color not in _PALETTE or size not in _SIZES:
        raise ValueError("Unsupported color or size.")
    hwnd = _foreground(agent, "mspaint.exe")
    root = auto.ControlFromHandle(hwnd)
    user = ctypes.windll.user32
    user.WindowFromPoint.argtypes = [wintypes.POINT]
    user.WindowFromPoint.restype = wintypes.HWND

    def check():
        if not agent._is_foreground_window(hwnd):
            raise RuntimeError("Paint lost focus. Drawing stopped.")

    def verify_point(x, y):
        check()
        if agent._root_hwnd(user.WindowFromPoint(wintypes.POINT(x, y))) != hwnd:
            raise RuntimeError("The Paint control or canvas is covered.")

    def find(control, name):
        check()
        if not control.Exists(1.0, 0.1) or control.IsOffscreen or not control.IsEnabled:
            raise RuntimeError(f"Paint did not expose {name}.")
        return control

    def click(control, name):
        r = find(control, name).BoundingRectangle
        x, y = (r.left + r.right) // 2, (r.top + r.bottom) // 2
        verify_point(x, y)
        mouse.click(x, y)
        time.sleep(0.18)
        return x, y

    def canvas():
        surface = find(root.GroupControl(AutomationId="image"), "the drawing canvas")
        r = surface.BoundingRectangle
        return surface.Name, (r.left, r.top, r.right, r.bottom)

    click(root.ButtonControl(Name="Fit to window"), "Fit to window")
    click(root.ButtonControl(Name="Rectangle"), "the rectangle tool")
    swatch = _PALETTE[color]
    sx, sy = click(root.ListItemControl(Name=swatch), swatch)
    rgb = _screen((sx, sy, sx + 1, sy + 1)).getpixel((0, 0))
    find(root.RadioButtonControl(Name="Color 1: " + swatch), "the selected primary color")
    tool, box = canvas()
    if "rectangle" not in tool.lower():
        raise RuntimeError("Paint did not confirm the rectangle tool.")
    left, top, right, bottom = box
    bounds = _rectangle_bounds(right-left, bottom-top, size)
    for x in (left+4, right-5):
        for y in (top+4, bottom-5):
            verify_point(x, y)
    before = _screen(box)
    if any(low < 245 for low, _ in before.crop((3, 3, before.width-3, before.height-3)).getextrema()):
        raise RuntimeError("The Paint canvas is not blank or fully visible.")
    if canvas() != (tool, box):
        raise RuntimeError("The Paint canvas moved before drawing.")
    x, y, x2, y2 = bounds
    start, end = (left+x, top+y), (left+x2, top+y2)
    for point in (start, end):
        verify_point(*point)
    agent._native_drag([start, end], "left", 0.45, "drag", check)
    time.sleep(0.2)
    check()
    # Commit the shape and remove the selection frame before checking pixels.
    click(root.ButtonControl(AutomationId="PencilTool"), "the pencil tool")
    for _ in range(4):
        time.sleep(0.15)
        check()
        if canvas()[1] != box:
            raise RuntimeError("Paint changed the canvas while checking the shape.")
        if _rectangle_visible(_screen(box), bounds, rgb):
            return {"status": "executed", "verified": True, "color": color, "size": size}
    raise RuntimeError("Could not verify all four colored edges in Paint. Drawing was not repeated.")
