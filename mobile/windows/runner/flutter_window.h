#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <flutter/flutter_view_controller.h>

#include <cstdint>
#include <memory>

#include "win32_window.h"
#include "game_budget_overlay.h"
#include "pomodoro_mini_overlay.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project,
                         bool background_launch = false);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;
  bool background_launch_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<GameBudgetOverlay> game_budget_overlay_;
  std::unique_ptr<PomodoroMiniOverlay> pomodoro_mini_overlay_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      system_power_channel_;
  int64_t last_system_suspend_at_ms_ = 0;
  int64_t last_system_resume_at_ms_ = 0;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_

