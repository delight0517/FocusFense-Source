#ifndef FOCUS_FENSE_SYSTEM_POWER_RESUME_BRIDGE_H_
#define FOCUS_FENSE_SYSTEM_POWER_RESUME_BRIDGE_H_

#include <windows.h>
#include <winevt.h>

#include <cstdint>
#include <string>
#include <vector>

namespace focus_fense::system_power {

inline bool IsSuspendNotification(UINT message, WPARAM power_event) {
  return message == WM_POWERBROADCAST && power_event == PBT_APMSUSPEND;
}

inline bool IsResumeNotification(UINT message, WPARAM power_event) {
  return message == WM_POWERBROADCAST &&
         (power_event == PBT_APMRESUMEAUTOMATIC ||
          power_event == PBT_APMRESUMESUSPEND);
}

inline int64_t CurrentUnixEpochMillis() {
  FILETIME file_time{};
  GetSystemTimeAsFileTime(&file_time);

  ULARGE_INTEGER ticks{};
  ticks.LowPart = file_time.dwLowDateTime;
  ticks.HighPart = file_time.dwHighDateTime;

  constexpr ULONGLONG kWindowsToUnixEpoch100ns = 116444736000000000ULL;
  if (ticks.QuadPart < kWindowsToUnixEpoch100ns) return 0;
  return static_cast<int64_t>(
      (ticks.QuadPart - kWindowsToUnixEpoch100ns) / 10000ULL);
}

// WM_POWERBROADCAST is delivered only while the app is running. Recover the
// latest OS-recorded event as well so a launch immediately after resume does
// not silently miss the user's morning wake.
inline int64_t LatestSystemEventAtMs(const wchar_t* provider,
                                     unsigned int event_id) {
  const std::wstring query =
      std::wstring(L"*[System[Provider[@Name='") + provider +
      L"'] and (EventID=" + std::to_wstring(event_id) + L")]]";
  EVT_HANDLE results =
      EvtQuery(nullptr, L"System", query.c_str(),
               EvtQueryChannelPath | EvtQueryReverseDirection);
  if (results == nullptr) return 0;

  EVT_HANDLE event = nullptr;
  DWORD returned = 0;
  int64_t timestamp_ms = 0;
  if (EvtNext(results, 1, &event, 0, 0, &returned) && returned == 1) {
    DWORD buffer_size = 0;
    DWORD property_count = 0;
    EvtRender(nullptr, event, EvtRenderEventXml, 0, nullptr, &buffer_size,
              &property_count);
    if (GetLastError() == ERROR_INSUFFICIENT_BUFFER && buffer_size > 0) {
      std::vector<wchar_t> xml(buffer_size / sizeof(wchar_t) + 1, L'\0');
      if (EvtRender(nullptr, event, EvtRenderEventXml, buffer_size,
                    xml.data(), &buffer_size, &property_count)) {
        const std::wstring rendered(xml.data());
        const auto marker = rendered.find(L"SystemTime=\"");
        if (marker != std::wstring::npos) {
          SYSTEMTIME system_time{};
          const wchar_t* value = rendered.c_str() + marker + 12;
          if (swscanf_s(value, L"%4hu-%2hu-%2huT%2hu:%2hu:%2hu",
                        &system_time.wYear, &system_time.wMonth,
                        &system_time.wDay, &system_time.wHour,
                        &system_time.wMinute, &system_time.wSecond) == 6) {
            FILETIME file_time{};
            if (SystemTimeToFileTime(&system_time, &file_time)) {
              ULARGE_INTEGER ticks{};
              ticks.LowPart = file_time.dwLowDateTime;
              ticks.HighPart = file_time.dwHighDateTime;
              constexpr ULONGLONG kWindowsToUnixEpoch100ns =
                  116444736000000000ULL;
              if (ticks.QuadPart >= kWindowsToUnixEpoch100ns) {
                timestamp_ms = static_cast<int64_t>(
                    (ticks.QuadPart - kWindowsToUnixEpoch100ns) / 10000ULL);
              }
            }
          }
        }
      }
    }
    EvtClose(event);
  }
  EvtClose(results);
  return timestamp_ms;
}

inline int64_t LatestResumeAtMs() {
  const int64_t troubleshooter = LatestSystemEventAtMs(
      L"Microsoft-Windows-Power-Troubleshooter", 1);
  const int64_t kernel_power =
      LatestSystemEventAtMs(L"Microsoft-Windows-Kernel-Power", 107);
  return troubleshooter > kernel_power ? troubleshooter : kernel_power;
}

inline int64_t LatestSuspendAtMs() {
  return LatestSystemEventAtMs(L"Microsoft-Windows-Kernel-Power", 42);
}

}  // namespace focus_fense::system_power

#endif  // FOCUS_FENSE_SYSTEM_POWER_RESUME_BRIDGE_H_
