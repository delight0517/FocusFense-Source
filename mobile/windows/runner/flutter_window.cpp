#include "flutter_window.h"

#include "system_power_resume_bridge.h"

#include <optional>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project,
                             bool background_launch)
    : project_(project), background_launch_(background_launch) {}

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

  system_power_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "focus_fense/system_power",
          &flutter::StandardMethodCodec::GetInstance());
  system_power_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() == "lastSuspendAtMs") {
          const int64_t recorded =
              focus_fense::system_power::LatestSuspendAtMs();
          if (recorded > last_system_suspend_at_ms_) {
            last_system_suspend_at_ms_ = recorded;
          }
          result->Success(
              flutter::EncodableValue(last_system_suspend_at_ms_));
          return;
        }
        if (call.method_name() == "lastResumeAtMs") {
          const int64_t recorded =
              focus_fense::system_power::LatestResumeAtMs();
          if (recorded > last_system_resume_at_ms_) {
            last_system_resume_at_ms_ = recorded;
          }
          result->Success(
              flutter::EncodableValue(last_system_resume_at_ms_));
          return;
        }
        result->NotImplemented();
      });
  game_budget_overlay_ = std::make_unique<GameBudgetOverlay>(
      flutter_controller_->engine()->messenger());
  pomodoro_mini_overlay_ = std::make_unique<PomodoroMiniOverlay>(
      flutter_controller_->engine()->messenger(), GetHandle());
  SetChildContent(flutter_controller_->view()->GetNativeWindow(),
                  !background_launch_);

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    // Background rebuilds must not flash or activate the app before Dart boots.
    if (!background_launch_) this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (system_power_channel_) {
    system_power_channel_->SetMethodCallHandler(nullptr);
    system_power_channel_.reset();
  }
  pomodoro_mini_overlay_.reset();
  game_budget_overlay_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (focus_fense::system_power::IsSuspendNotification(message, wparam)) {
    last_system_suspend_at_ms_ =
        focus_fense::system_power::CurrentUnixEpochMillis();
  }
  if (focus_fense::system_power::IsResumeNotification(message, wparam)) {
    last_system_resume_at_ms_ =
        focus_fense::system_power::CurrentUnixEpochMillis();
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
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}

