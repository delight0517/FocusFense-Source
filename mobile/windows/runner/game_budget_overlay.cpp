#include "game_budget_overlay.h"

#include <windows.h>
#include <algorithm>
#include <cstdint>
#include <limits>
#include <string>

namespace {

constexpr wchar_t kOverlayClass[] = L"FocusFenseGameBudgetOverlay";
constexpr int kOverlayWidth = 320;
constexpr int kOverlayHeight = 42;
constexpr UINT_PTR kTimerId = 1;

struct OverlayState {
  HWND window = nullptr;
  DWORD game_pid = 0;
  int remaining_seconds = 0;
  std::wstring prefix;
};

OverlayState g_state;

std::wstring FormatRemaining() {
  const int seconds = std::max(0, g_state.remaining_seconds);
  const int hours = seconds / 3600;
  const int minutes = (seconds % 3600) / 60;
  const int remainder = seconds % 60;
  wchar_t time[24]{};
  if (hours > 0) {
    swprintf_s(time, L"%d:%02d:%02d", hours, minutes, remainder);
  } else {
    swprintf_s(time, L"%d:%02d", seconds / 60, remainder);
  }
  return g_state.prefix + time;
}

std::wstring Utf8ToWide(const std::string& value) {
  if (value.empty()) return {};
  const int length = MultiByteToWideChar(CP_UTF8, 0, value.data(),
                                         static_cast<int>(value.size()),
                                         nullptr, 0);
  if (length <= 0) return {};
  std::wstring result(length, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, value.data(),
                      static_cast<int>(value.size()), result.data(), length);
  return result;
}

void HideOverlay() {
  if (g_state.window && IsWindow(g_state.window)) {
    ShowWindow(g_state.window, SW_HIDE);
  }
}

DWORD GetParentPid(DWORD pid) {
  if (pid <= 4) return 0;
  using NtQueryInfoFn = LONG(NTAPI*)(HANDLE, ULONG, PVOID, ULONG, PULONG);
  static auto nt_query = reinterpret_cast<NtQueryInfoFn>(GetProcAddress(
      GetModuleHandleW(L"ntdll.dll"), "NtQueryInformationProcess"));
  if (!nt_query) return 0;

  struct ProcessBasicInfo {
    uintptr_t reserved1;
    uintptr_t peb_base_address;
    uintptr_t reserved2[2];
    uintptr_t unique_process_id;
    uintptr_t inherited_from_unique_process_id;
  };
  HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  if (!process) return 0;
  ProcessBasicInfo pbi{};
  ULONG ret_len = 0;
  const LONG status = nt_query(process, 0, &pbi, sizeof(pbi), &ret_len);
  CloseHandle(process);
  if (status < 0 || pbi.inherited_from_unique_process_id <= 4) return 0;
  return static_cast<DWORD>(pbi.inherited_from_unique_process_id);
}

bool IsSameOrDescendantPid(DWORD candidate_pid, DWORD root_pid) {
  if (candidate_pid == 0 || root_pid == 0) return false;
  DWORD current = candidate_pid;
  for (int hop = 0; hop < 6; ++hop) {
    if (current == root_pid) return true;
    const DWORD parent = GetParentPid(current);
    if (parent == 0 || parent == current) break;
    current = parent;
  }
  return false;
}

bool IsRectVisibleOnMonitor(const RECT& rect) {
  const int width = rect.right - rect.left;
  const int height = rect.bottom - rect.top;
  if (width < 200 || height < 100) return false;
  return MonitorFromRect(&rect, MONITOR_DEFAULTTONULL) != nullptr;
}

struct FindPidWindowCtx {
  DWORD target_pid = 0;
  HWND exact_hwnd = nullptr;
  LONG exact_area = 0;
  HWND child_hwnd = nullptr;
  LONG child_area = 0;
};

BOOL CALLBACK EnumVisiblePidWindowProc(HWND hwnd, LPARAM lparam) {
  auto* ctx = reinterpret_cast<FindPidWindowCtx*>(lparam);
  if (!IsWindowVisible(hwnd) || IsIconic(hwnd)) return TRUE;
  DWORD win_pid = 0;
  GetWindowThreadProcessId(hwnd, &win_pid);
  if (win_pid == 0) return TRUE;
  if (win_pid != ctx->target_pid &&
      !IsSameOrDescendantPid(win_pid, ctx->target_pid)) {
    return TRUE;
  }
  RECT r{};
  if (!GetWindowRect(hwnd, &r) || !IsRectVisibleOnMonitor(r)) return TRUE;
  const LONG area = (r.right - r.left) * (r.bottom - r.top);
  if (win_pid == ctx->target_pid) {
    if (area > ctx->exact_area) {
      ctx->exact_area = area;
      ctx->exact_hwnd = hwnd;
    }
  } else if (area > ctx->child_area) {
    ctx->child_area = area;
    ctx->child_hwnd = hwnd;
  }
  return TRUE;
}

HWND ResolveVisibleAnchorWindow(HWND foreground) {
  if (!foreground) return nullptr;
  HWND root = GetAncestor(foreground, GA_ROOT);
  HWND fg_target = root ? root : foreground;
  RECT fg_rect{};
  DWORD fg_pid = 0;
  GetWindowThreadProcessId(fg_target, &fg_pid);
  if (fg_pid == g_state.game_pid && GetWindowRect(fg_target, &fg_rect) &&
      IsRectVisibleOnMonitor(fg_rect)) {
    return fg_target;
  }
  FindPidWindowCtx ctx{};
  ctx.target_pid = g_state.game_pid;
  EnumWindows(EnumVisiblePidWindowProc, reinterpret_cast<LPARAM>(&ctx));
  if (ctx.exact_hwnd) return ctx.exact_hwnd;
  if (GetWindowRect(fg_target, &fg_rect) && IsRectVisibleOnMonitor(fg_rect)) {
    return fg_target;
  }
  return ctx.child_hwnd;
}

void PositionOverGame() {
  if (!g_state.window) return;
  HWND foreground = GetForegroundWindow();
  if (foreground) {
    HWND root = GetAncestor(foreground, GA_ROOT);
    if (root) foreground = root;
  }
  DWORD pid = 0;
  if (foreground) GetWindowThreadProcessId(foreground, &pid);
  if (!IsSameOrDescendantPid(pid, g_state.game_pid)) {
    HideOverlay();
    return;
  }

  HWND anchor = ResolveVisibleAnchorWindow(foreground);
  RECT game_rect{};
  if (!anchor || !GetWindowRect(anchor, &game_rect)) {
    HideOverlay();
    return;
  }
  const int game_width = game_rect.right - game_rect.left;
  const int width = std::min(kOverlayWidth, std::max(180, game_width - 24));
  int left = game_rect.left + (game_width - width) / 2;
  int top = game_rect.top + 8;

  HMONITOR mon = MonitorFromWindow(anchor, MONITOR_DEFAULTTONEAREST);
  MONITORINFO mi{};
  mi.cbSize = sizeof(mi);
  if (mon && GetMonitorInfoW(mon, &mi)) {
    const int max_left = std::max(mi.rcWork.left, mi.rcWork.right - width - 8);
    const int max_top =
        std::max(mi.rcWork.top, mi.rcWork.bottom - kOverlayHeight - 8);
    left = std::clamp(left, static_cast<int>(mi.rcWork.left) + 8, max_left);
    top = std::clamp(top, static_cast<int>(mi.rcWork.top) + 4, max_top);
  }
  SetWindowPos(g_state.window, HWND_TOPMOST, left, top, width, kOverlayHeight,
               SWP_NOACTIVATE);
  ShowWindow(g_state.window, SW_SHOWNOACTIVATE);
}

LRESULT CALLBACK OverlayWindowProc(HWND window, UINT message, WPARAM wparam,
                                   LPARAM lparam) {
  switch (message) {
    case WM_NCHITTEST:
      return HTTRANSPARENT;
    case WM_TIMER: {
      if (wparam == kTimerId) {
        HWND foreground = GetForegroundWindow();
        if (foreground) {
          HWND root = GetAncestor(foreground, GA_ROOT);
          if (root) foreground = root;
        }
        DWORD pid = 0;
        if (foreground) GetWindowThreadProcessId(foreground, &pid);
        if (!IsSameOrDescendantPid(pid, g_state.game_pid)) {
          HideOverlay();
        } else {
          if (g_state.remaining_seconds > 0) --g_state.remaining_seconds;
          PositionOverGame();
          InvalidateRect(window, nullptr, TRUE);
        }
      }
      return 0;
    }
    case WM_PAINT: {
      PAINTSTRUCT paint{};
      HDC dc = BeginPaint(window, &paint);
      RECT bounds{};
      GetClientRect(window, &bounds);
      HBRUSH brush = CreateSolidBrush(RGB(24, 21, 18));
      HBRUSH previous = static_cast<HBRUSH>(SelectObject(dc, brush));
      const COLORREF border_color = g_state.remaining_seconds <= 300
          ? RGB(212, 136, 78)
          : RGB(130, 118, 108);
      HPEN pen = CreatePen(PS_SOLID, 1, border_color);
      HPEN old_pen = static_cast<HPEN>(SelectObject(dc, pen));
      RoundRect(dc, bounds.left, bounds.top, bounds.right, bounds.bottom, 18, 18);
      SelectObject(dc, previous);
      SelectObject(dc, old_pen);
      DeleteObject(brush);
      DeleteObject(pen);

      SetBkMode(dc, TRANSPARENT);
      SetTextColor(dc, RGB(245, 239, 230));
      HFONT font = CreateFontW(17, 0, 0, 0, FW_BOLD, FALSE, FALSE, FALSE,
                               DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                               CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                               DEFAULT_PITCH | FF_DONTCARE, L"Malgun Gothic");
      HFONT old_font = static_cast<HFONT>(SelectObject(dc, font));
      DrawTextW(dc, FormatRemaining().c_str(), -1, &bounds,
                DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_END_ELLIPSIS);
      SelectObject(dc, old_font);
      DeleteObject(font);
      EndPaint(window, &paint);
      return 0;
    }
    case WM_DESTROY:
      KillTimer(window, kTimerId);
      g_state.window = nullptr;
      return 0;
  }
  return DefWindowProc(window, message, wparam, lparam);
}

bool EnsureOverlayWindow() {
  if (g_state.window && IsWindow(g_state.window)) return true;

  static bool registered = false;
  if (!registered) {
    WNDCLASSEXW klass{};
    klass.cbSize = sizeof(klass);
    klass.hInstance = GetModuleHandle(nullptr);
    klass.lpfnWndProc = OverlayWindowProc;
    klass.lpszClassName = kOverlayClass;
    klass.hCursor = LoadCursor(nullptr, IDC_ARROW);
    if (!RegisterClassExW(&klass) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
      return false;
    }
    registered = true;
  }

  g_state.window = CreateWindowExW(
      WS_EX_TOPMOST | WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE |
          WS_EX_TOOLWINDOW,
      kOverlayClass, L"FocusFense game time", WS_POPUP, 0, 0, kOverlayWidth,
      kOverlayHeight, nullptr, nullptr, GetModuleHandle(nullptr), nullptr);
  if (!g_state.window) return false;
  SetLayeredWindowAttributes(g_state.window, 0, 220, LWA_ALPHA);
  SetTimer(g_state.window, kTimerId, 1000, nullptr);
  return true;
}

const flutter::EncodableValue* FindValue(const flutter::EncodableMap& map,
                                         const char* key) {
  const auto found = map.find(flutter::EncodableValue(key));
  return found == map.end() ? nullptr : &found->second;
}

}  // namespace

GameBudgetOverlay::GameBudgetOverlay(flutter::BinaryMessenger* messenger)
    : channel_(std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          messenger, "com.sixvpnblocker.app/game_budget_overlay",
          &flutter::StandardMethodCodec::GetInstance())) {
  channel_->SetMethodCallHandler(
      [this](const auto& call, auto result) {
        HandleMethodCall(call, std::move(result));
      });
}

GameBudgetOverlay::~GameBudgetOverlay() {
  if (channel_) channel_->SetMethodCallHandler(nullptr);
  HideOverlay();
  if (g_state.window) DestroyWindow(g_state.window);
}

void GameBudgetOverlay::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (call.method_name() == "hide") {
    HideOverlay();
    result->Success();
    return;
  }
  if (call.method_name() != "show") {
    result->NotImplemented();
    return;
  }

  const auto* map = std::get_if<flutter::EncodableMap>(call.arguments());
  if (!map) {
    result->Error("invalid_arguments", "Expected overlay settings.");
    return;
  }
  const auto* label = FindValue(*map, "label");
  const auto* process_id = FindValue(*map, "processId");
  const auto* seconds = FindValue(*map, "remainingSeconds");
  if (!label || !process_id || !seconds ||
      !std::holds_alternative<std::string>(*label)) {
    result->Error("invalid_arguments", "Missing overlay label or game state.");
    return;
  }

  g_state.prefix = Utf8ToWide(std::get<std::string>(*label));
  if (const auto* process_id_32 = std::get_if<int32_t>(process_id)) {
    g_state.game_pid = static_cast<DWORD>(*process_id_32);
  } else if (const auto* process_id_64 = std::get_if<int64_t>(process_id)) {
    g_state.game_pid = static_cast<DWORD>(*process_id_64);
  }
  if (const auto* seconds_32 = std::get_if<int32_t>(seconds)) {
    g_state.remaining_seconds = std::max(0, *seconds_32);
  } else if (const auto* seconds_64 = std::get_if<int64_t>(seconds)) {
    g_state.remaining_seconds = static_cast<int>(
        std::clamp<int64_t>(*seconds_64, 0, std::numeric_limits<int>::max()));
  }
  if (g_state.game_pid == 0 || !EnsureOverlayWindow()) {
    result->Error("overlay_unavailable", "Could not create game overlay.");
    return;
  }
  PositionOverGame();
  InvalidateRect(g_state.window, nullptr, TRUE);
  DWORD foreground_pid = 0;
  const HWND foreground = GetForegroundWindow();
  if (foreground) GetWindowThreadProcessId(foreground, &foreground_pid);
  flutter::EncodableMap state;
  state[flutter::EncodableValue("windowCreated")] =
      flutter::EncodableValue(g_state.window != nullptr);
  state[flutter::EncodableValue("windowVisible")] =
      flutter::EncodableValue(IsWindowVisible(g_state.window) != FALSE);
  state[flutter::EncodableValue("foregroundPid")] =
      flutter::EncodableValue(static_cast<int32_t>(foreground_pid));
  state[flutter::EncodableValue("gamePid")] =
      flutter::EncodableValue(static_cast<int32_t>(g_state.game_pid));
  result->Success(flutter::EncodableValue(std::move(state)));
}
