#ifndef RUNNER_POMODORO_MINI_OVERLAY_H_
#define RUNNER_POMODORO_MINI_OVERLAY_H_

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <windows.h>

#include <memory>

class PomodoroMiniOverlay {
 public:
  explicit PomodoroMiniOverlay(flutter::BinaryMessenger* messenger,
                               HWND parent_window);
  ~PomodoroMiniOverlay();

 private:
  void HandleMethodCall(
      const flutter::MethodCall<flutter::EncodableValue>& call,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
};

#endif  // RUNNER_POMODORO_MINI_OVERLAY_H_
