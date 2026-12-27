#include "flutter_window.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <optional>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project,
                             bool start_hidden)
    : project_(project), start_hidden_(start_hidden) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  // Only show the window on first frame if we're NOT starting hidden.
  // When launched via --startup, the Dart side manages visibility
  // through window_manager and the app lives in the system tray.
  if (!start_hidden_) {
    flutter_controller_->engine()->SetNextFrameCallback([&]() {
      this->Show();
    });
  }

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Only the confirmed Restart Manager request should bypass minimize-to-tray.
  // A query may be cancelled and normal logoff/shutdown has its own lifecycle.
  if (message == WM_QUERYENDSESSION && (lparam & ENDSESSION_CLOSEAPP)) {
    return TRUE;
  }
  if (message == WM_ENDSESSION && (lparam & ENDSESSION_CLOSEAPP)) {
    if (wparam && !quitting_for_update_) {
      quitting_for_update_ = true;
      if (popup_menu_active_) {
        ::EndMenu();
      }
      if (flutter_controller_) {
        flutter::MethodChannel<> installer(
            flutter_controller_->engine()->messenger(), "autonion/installer",
            &flutter::StandardMethodCodec::GetInstance());
        installer.InvokeMethod("quitForUpdate", nullptr);
      } else {
        ::PostQuitMessage(0);
      }
    }
    return 0;
  }
  if (message == WM_CLOSE && quitting_for_update_) {
    return 0;
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_ENTERMENULOOP:
      popup_menu_active_ = wparam != 0;
      break;
    case WM_ACTIVATE:
      // Windows can leave a tray menu up when its hidden owner loses focus.
      if (popup_menu_active_ && LOWORD(wparam) == WA_INACTIVE) {
        ::EndMenu();
      }
      break;
    case WM_EXITMENULOOP:
      popup_menu_active_ = false;
      if (wparam) {
        // TrackPopupMenu needs a queued message on dismissal so the next
        // notification-area menu doesn't immediately close.
        ::PostMessage(hwnd, WM_NULL, 0, 0);
      }
      break;
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
