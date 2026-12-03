#include "pomodoro_mini_overlay.h"

#include <windows.h>
#include <windowsx.h>
#include <objidl.h>
#include <algorithm>
using std::max;
using std::min;
#include <gdiplus.h>
#include <cstdint>
#include <string>

namespace {

constexpr wchar_t kMiniClass[] = L"FocusFencePomodoroMiniOverlay";
constexpr int kMiniWidth = 232;
constexpr int kMiniHeight = 84;
constexpr UINT_PTR kRedrawTimerId = 201;

struct MiniOverlayState {
  HWND window = nullptr;
  HWND parent_window = nullptr;
  flutter::MethodChannel<flutter::EncodableValue>* channel = nullptr;
  ULONG_PTR gdiplus_token = 0;
  bool visible = true;
  std::wstring phase = L"idle";
  std::wstring label = L"FocusFence 타이머";
  int remaining_sec = 0;
  int total_sec = 3600;
  bool is_paused = false;
  bool locked = false;
  bool hovered = false;
  bool dragging = false;
  bool moved_during_drag = false;
  POINT drag_offset{0, 0};
  POINT drag_start_screen{0, 0};
  int pos_x = -1;
  int pos_y = -1;
};

MiniOverlayState g_mini;

void EnsureGdiPlusStarted() {
  if (g_mini.gdiplus_token != 0) return;
  Gdiplus::GdiplusStartupInput input;
  Gdiplus::GdiplusStartup(&g_mini.gdiplus_token, &input, nullptr);
}

void ShutdownGdiPlus() {
  if (g_mini.gdiplus_token != 0) {
    Gdiplus::GdiplusShutdown(g_mini.gdiplus_token);
    g_mini.gdiplus_token = 0;
  }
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

std::wstring FormatMmSs(int sec) {
  const int s = std::max(0, sec);
  const int m = s / 60;
  const int r = s % 60;
  wchar_t buf[24]{};
  swprintf_s(buf, L"%02d:%02d", m, r);
  return buf;
}

void EnsureDefaultPosition() {
  if (g_mini.pos_x >= 0 && g_mini.pos_y >= 0) return;
  RECT work{};
  SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0);
  // Anchor in top-right clear of the bottom-right AI Coding HUD and top-center Game HUD.
  g_mini.pos_x = work.right - kMiniWidth - 24;
  g_mini.pos_y = work.top + 20;
}

void ApplyAlpha() {
  if (!g_mini.window || !IsWindow(g_mini.window)) return;
  const BYTE alpha = (g_mini.hovered || g_mini.phase != L"idle" || g_mini.locked)
                         ? 242
                         : 210;
  SetLayeredWindowAttributes(g_mini.window, 0, alpha, LWA_ALPHA);
}

void AddRoundRectPath(Gdiplus::GraphicsPath& path, Gdiplus::RectF rect,
                      Gdiplus::REAL radius) {
  const Gdiplus::REAL d = radius * 2.0f;
  path.Reset();
  path.AddArc(rect.X, rect.Y, d, d, 180.0f, 90.0f);
  path.AddArc(rect.X + rect.Width - d, rect.Y, d, d, 270.0f, 90.0f);
  path.AddArc(rect.X + rect.Width - d, rect.Y + rect.Height - d, d, d, 0.0f,
              90.0f);
  path.AddArc(rect.X, rect.Y + rect.Height - d, d, d, 90.0f, 90.0f);
  path.CloseFigure();
}

void PaintMiniOverlay(HWND hwnd) {
  EnsureGdiPlusStarted();
  PAINTSTRUCT ps{};
  HDC hdc = BeginPaint(hwnd, &ps);
  RECT client{};
  GetClientRect(hwnd, &client);
  const int w = std::max<int>(1, client.right - client.left);
  const int h = std::max<int>(1, client.bottom - client.top);

  HDC mem = CreateCompatibleDC(hdc);
  HBITMAP bmp = CreateCompatibleBitmap(hdc, w, h);
  HGDIOBJ old_bmp = SelectObject(mem, bmp);

  {
    Gdiplus::Graphics g(mem);
    g.SetSmoothingMode(Gdiplus::SmoothingModeAntiAlias);
    g.SetTextRenderingHint(Gdiplus::TextRenderingHintAntiAliasGridFit);

    // Base fill matches card corners inside window region
    g.Clear(Gdiplus::Color(255, 24, 21, 18));

    const bool is_break = g_mini.phase == L"breakRunning";
    const bool is_focus = g_mini.phase == L"focusRunning";
    const bool is_idle = !is_break && !is_focus && !g_mini.locked;

    Gdiplus::Color accent_start(255, 168, 138, 92);
    Gdiplus::Color accent_end(255, 130, 118, 108);
    if (g_mini.locked) {
      accent_start = Gdiplus::Color(255, 226, 80, 62);
      accent_end = Gdiplus::Color(255, 199, 57, 42);
    } else if (is_break) {
      accent_start = g_mini.is_paused ? Gdiplus::Color(255, 132, 164, 146)
                                      : Gdiplus::Color(255, 92, 184, 132);
      accent_end = Gdiplus::Color(255, 79, 138, 104);
    } else if (is_focus) {
      accent_start = g_mini.is_paused ? Gdiplus::Color(255, 178, 146, 104)
                                      : Gdiplus::Color(255, 212, 136, 78);
      accent_end = Gdiplus::Color(255, 156, 122, 69);
    }

    // Subtle Dune basalt gradient card + anti-aliased border
    Gdiplus::GraphicsPath card_path;
    AddRoundRectPath(
        card_path,
        Gdiplus::RectF(1.0f, 1.0f, static_cast<Gdiplus::REAL>(w - 2),
                       static_cast<Gdiplus::REAL>(h - 2)),
        15.0f);
    Gdiplus::LinearGradientBrush card_bg(
        Gdiplus::PointF(0.0f, 0.0f),
        Gdiplus::PointF(static_cast<Gdiplus::REAL>(w),
                        static_cast<Gdiplus::REAL>(h)),
        Gdiplus::Color(255, 34, 29, 22), Gdiplus::Color(255, 24, 21, 18));
    g.FillPath(&card_bg, &card_path);
    Gdiplus::Pen border_pen(accent_start, 1.5f);
    g.DrawPath(&border_pen, &card_path);

    // VintagePomodoro Signature Left Circular Progress Dial (clock sweep from 12 o'clock)
    const Gdiplus::REAL dial_size = 62.0f;
    const Gdiplus::REAL dial_x = 11.0f;
    const Gdiplus::REAL dial_y = (static_cast<Gdiplus::REAL>(h) - dial_size) * 0.5f;
    const Gdiplus::REAL stroke_w = 5.0f;
    const Gdiplus::REAL pad = stroke_w * 0.5f + 2.0f;
    const Gdiplus::RectF dial_bg_rect(dial_x, dial_y, dial_size, dial_size);
    const Gdiplus::RectF arc_rect(dial_x + pad, dial_y + pad,
                                  dial_size - pad * 2.0f,
                                  dial_size - pad * 2.0f);

    Gdiplus::SolidBrush dial_fill(Gdiplus::Color(255, 42, 36, 27));
    g.FillEllipse(&dial_fill, dial_bg_rect);
    Gdiplus::Pen dial_rim(Gdiplus::Color(55, 245, 239, 230), 1.0f);
    g.DrawEllipse(&dial_rim, dial_bg_rect);

    Gdiplus::Pen track_pen(Gdiplus::Color(68, 245, 239, 230), stroke_w);
    g.DrawEllipse(&track_pen, arc_rect);

    const int total = std::max(1, g_mini.total_sec);
    const double ratio =
        is_idle
            ? 0.0
            : std::clamp(
                  1.0 - static_cast<double>(g_mini.remaining_sec) / total,
                  0.0, 1.0);

    if (ratio > 0.002) {
      Gdiplus::LinearGradientBrush arc_grad(
          Gdiplus::PointF(dial_x, dial_y),
          Gdiplus::PointF(dial_x + dial_size, dial_y + dial_size),
          accent_start, accent_end);
      Gdiplus::Pen arc_pen(&arc_grad, stroke_w);
      arc_pen.SetStartCap(Gdiplus::LineCapRound);
      arc_pen.SetEndCap(Gdiplus::LineCapRound);
      g.DrawArc(&arc_pen, arc_rect, -90.0f,
                static_cast<Gdiplus::REAL>(360.0 * ratio));
    } else if (is_idle) {
      // Subtle ready indicator at 12 o'clock when idle
      Gdiplus::Pen idle_dot_pen(accent_start, stroke_w);
      idle_dot_pen.SetStartCap(Gdiplus::LineCapRound);
      idle_dot_pen.SetEndCap(Gdiplus::LineCapRound);
      g.DrawArc(&idle_dot_pen, arc_rect, -90.0f, 16.0f);
    }

    // Centered MM:SS inside the circular dial
    const std::wstring time_text =
        is_idle ? FormatMmSs(g_mini.total_sec)
                : FormatMmSs(g_mini.remaining_sec);
    Gdiplus::FontFamily mono_family(L"Segoe UI");
    Gdiplus::Font dial_font(&mono_family, 13.5f, Gdiplus::FontStyleBold,
                            Gdiplus::UnitPixel);
    Gdiplus::StringFormat center_fmt;
    center_fmt.SetAlignment(Gdiplus::StringAlignmentCenter);
    center_fmt.SetLineAlignment(Gdiplus::StringAlignmentCenter);
    Gdiplus::SolidBrush time_brush(Gdiplus::Color(255, 245, 239, 230));
    g.DrawString(time_text.c_str(), -1, &dial_font, dial_bg_rect, &center_fmt,
                 &time_brush);

    // Right Panel: Status dot + Phase label + Subtext
    const Gdiplus::REAL right_x = dial_x + dial_size + 12.0f;
    const Gdiplus::REAL right_w =
        std::max(40.0f, static_cast<Gdiplus::REAL>(w) - right_x - 10.0f);

    Gdiplus::SolidBrush dot_brush(accent_start);
    g.FillEllipse(&dot_brush, right_x, 22.0f, 7.0f, 7.0f);

    Gdiplus::FontFamily ui_family(L"Malgun Gothic");
    Gdiplus::Font label_font(&ui_family, 13.0f, Gdiplus::FontStyleBold,
                             Gdiplus::UnitPixel);
    Gdiplus::Font sub_font(&ui_family, 11.0f, Gdiplus::FontStyleRegular,
                           Gdiplus::UnitPixel);

    Gdiplus::StringFormat left_fmt;
    left_fmt.SetAlignment(Gdiplus::StringAlignmentNear);
    left_fmt.SetLineAlignment(Gdiplus::StringAlignmentCenter);
    left_fmt.SetTrimming(Gdiplus::StringTrimmingEllipsisCharacter);
    left_fmt.SetFormatFlags(Gdiplus::StringFormatFlagsNoWrap);

    Gdiplus::SolidBrush title_brush(Gdiplus::Color(255, 245, 239, 230));
    g.DrawString(g_mini.label.c_str(), -1, &label_font,
                 Gdiplus::RectF(right_x + 11.0f, 15.0f, right_w - 11.0f, 20.0f),
                 &left_fmt, &title_brush);

    wchar_t sub_buf[64]{};
    if (is_idle) {
      swprintf_s(sub_buf, L"대기 · 클릭해 열기");
    } else if (g_mini.is_paused) {
      swprintf_s(sub_buf, L"일시정지 (%d%%)", static_cast<int>(ratio * 100.0));
    } else {
      swprintf_s(sub_buf, L"진행 %d%% · 포모도로",
                 static_cast<int>(ratio * 100.0));
    }
    Gdiplus::SolidBrush sub_brush(
        g_mini.hovered ? Gdiplus::Color(255, 224, 206, 184)
                       : Gdiplus::Color(255, 191, 174, 160));
    g.DrawString(sub_buf, -1, &sub_font,
                 Gdiplus::RectF(right_x, 38.0f, right_w, 18.0f), &left_fmt,
                 &sub_brush);

    Gdiplus::SolidBrush hint_brush(
        g_mini.hovered ? Gdiplus::Color(255, 212, 136, 78)
                       : Gdiplus::Color(210, 145, 132, 118));
    Gdiplus::Font hint_font(&ui_family, 10.0f, Gdiplus::FontStyleRegular,
                            Gdiplus::UnitPixel);
    const wchar_t* hint_text =
        g_mini.hovered ? L"클릭 시 창 열기 · 드래그 이동" : L"원형 진행 타이머";
    g.DrawString(hint_text, -1, &hint_font,
                 Gdiplus::RectF(right_x, 56.0f, right_w, 16.0f), &left_fmt,
                 &hint_brush);
  }

  BitBlt(hdc, 0, 0, w, h, mem, 0, 0, SRCCOPY);
  SelectObject(mem, old_bmp);
  DeleteObject(bmp);
  DeleteDC(mem);
  EndPaint(hwnd, &ps);
}

LRESULT CALLBACK MiniOverlayWndProc(HWND hwnd, UINT msg, WPARAM wparam,
                                    LPARAM lparam) {
  switch (msg) {
    case WM_PAINT:
      PaintMiniOverlay(hwnd);
      return 0;
    case WM_MOUSEMOVE: {
      if (!g_mini.hovered) {
        g_mini.hovered = true;
        TRACKMOUSEEVENT tme{sizeof(tme), TME_LEAVE, hwnd, 0};
        TrackMouseEvent(&tme);
        ApplyAlpha();
        InvalidateRect(hwnd, nullptr, FALSE);
      }
      if (g_mini.dragging) {
        POINT pt{};
        GetCursorPos(&pt);
        if (abs(pt.x - g_mini.drag_start_screen.x) > 4 ||
            abs(pt.y - g_mini.drag_start_screen.y) > 4) {
          g_mini.moved_during_drag = true;
        }
        g_mini.pos_x = pt.x - g_mini.drag_offset.x;
        g_mini.pos_y = pt.y - g_mini.drag_offset.y;
        SetWindowPos(hwnd, HWND_TOPMOST, g_mini.pos_x, g_mini.pos_y, 0, 0,
                     SWP_NOSIZE | SWP_NOACTIVATE);
      }
      return 0;
    }
    case WM_MOUSELEAVE:
      g_mini.hovered = false;
      ApplyAlpha();
      InvalidateRect(hwnd, nullptr, FALSE);
      return 0;
    case WM_LBUTTONDOWN: {
      SetCapture(hwnd);
      POINT pt{};
      GetCursorPos(&pt);
      RECT wr{};
      GetWindowRect(hwnd, &wr);
      g_mini.dragging = true;
      g_mini.moved_during_drag = false;
      g_mini.drag_start_screen = pt;
      g_mini.drag_offset = {pt.x - wr.left, pt.y - wr.top};
      return 0;
    }
    case WM_LBUTTONUP: {
      ReleaseCapture();
      const bool was_click = g_mini.dragging && !g_mini.moved_during_drag;
      g_mini.dragging = false;
      if (was_click) {
        if (g_mini.parent_window && IsWindow(g_mini.parent_window)) {
          if (IsIconic(g_mini.parent_window)) {
            ShowWindow(g_mini.parent_window, SW_RESTORE);
          } else {
            ShowWindow(g_mini.parent_window, SW_SHOW);
          }
          SetForegroundWindow(g_mini.parent_window);
        }
        if (g_mini.channel) {
          g_mini.channel->InvokeMethod("openPomodoro", nullptr);
        }
      }
      return 0;
    }
    case WM_TIMER:
      if (wparam == kRedrawTimerId && g_mini.visible && !g_mini.locked) {
        if (!g_mini.dragging && !g_mini.is_paused &&
            g_mini.phase != L"idle" && g_mini.remaining_sec > 0) {
          g_mini.remaining_sec -= 1;
        }
        if (!g_mini.dragging) {
          SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0,
                       SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE |
                           SWP_SHOWWINDOW);
        }
        InvalidateRect(hwnd, nullptr, FALSE);
      }
      return 0;
    case WM_DESTROY:
      KillTimer(hwnd, kRedrawTimerId);
      return 0;
    default:
      return DefWindowProcW(hwnd, msg, wparam, lparam);
  }
}

void EnsureMiniWindow() {
  if (g_mini.window && IsWindow(g_mini.window)) return;
  WNDCLASSEXW wc{};
  wc.cbSize = sizeof(wc);
  wc.lpfnWndProc = MiniOverlayWndProc;
  wc.hInstance = GetModuleHandleW(nullptr);
  wc.hCursor = LoadCursorW(nullptr, IDC_HAND);
  wc.lpszClassName = kMiniClass;
  RegisterClassExW(&wc);

  EnsureDefaultPosition();
  g_mini.window = CreateWindowExW(
      WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_LAYERED,
      kMiniClass, L"FocusFence Mini Timer", WS_POPUP, g_mini.pos_x,
      g_mini.pos_y, kMiniWidth, kMiniHeight, nullptr, nullptr, wc.hInstance,
      nullptr);
  if (g_mini.window) {
    HRGN rgn = CreateRoundRectRgn(0, 0, kMiniWidth + 1, kMiniHeight + 1, 30, 30);
    SetWindowRgn(g_mini.window, rgn, TRUE);
    ApplyAlpha();
    SetTimer(g_mini.window, kRedrawTimerId, 1000, nullptr);
  }
}

}  // namespace

PomodoroMiniOverlay::PomodoroMiniOverlay(flutter::BinaryMessenger* messenger,
                                         HWND parent_window) {
  g_mini.parent_window = parent_window;
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, "focus_fense/pomodoro_mini_overlay",
      &flutter::StandardMethodCodec::GetInstance());
  g_mini.channel = channel_.get();
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) { HandleMethodCall(call, std::move(result)); });
}

PomodoroMiniOverlay::~PomodoroMiniOverlay() {
  g_mini.channel = nullptr;
  if (g_mini.window && IsWindow(g_mini.window)) {
    DestroyWindow(g_mini.window);
  }
  g_mini.window = nullptr;
  ShutdownGdiPlus();
}

void PomodoroMiniOverlay::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (call.method_name() == "update") {
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    if (args) {
      auto read_int = [&](const char* key, int fallback) -> int {
        auto it = args->find(flutter::EncodableValue(key));
        if (it == args->end()) return fallback;
        if (const auto* v = std::get_if<int32_t>(&it->second)) return *v;
        if (const auto* v = std::get_if<int64_t>(&it->second))
          return static_cast<int>(*v);
        return fallback;
      };
      auto read_bool = [&](const char* key, bool fallback) -> bool {
        auto it = args->find(flutter::EncodableValue(key));
        if (it == args->end()) return fallback;
        if (const auto* v = std::get_if<bool>(&it->second)) return *v;
        return fallback;
      };
      auto read_str = [&](const char* key, const std::wstring& fallback) {
        auto it = args->find(flutter::EncodableValue(key));
        if (it == args->end()) return fallback;
        if (const auto* v = std::get_if<std::string>(&it->second))
          return Utf8ToWide(*v);
        return fallback;
      };

      g_mini.visible = read_bool("visible", true);
      g_mini.phase = read_str("phase", L"idle");
      g_mini.label = read_str("label", L"FocusFence 타이머");
      g_mini.remaining_sec = read_int("remainingSec", 0);
      g_mini.total_sec = std::max(1, read_int("totalSec", 3600));
      g_mini.is_paused = read_bool("isPaused", false);
      g_mini.locked = read_bool("locked", false);
    }

    if (g_mini.visible && !g_mini.locked) {
      EnsureMiniWindow();
      if (g_mini.window) {
        ApplyAlpha();
        SetWindowPos(g_mini.window, HWND_TOPMOST, g_mini.pos_x, g_mini.pos_y,
                     kMiniWidth, kMiniHeight,
                     SWP_NOACTIVATE | SWP_SHOWWINDOW);
        InvalidateRect(g_mini.window, nullptr, FALSE);
      }
    } else if (g_mini.window && IsWindow(g_mini.window)) {
      ShowWindow(g_mini.window, SW_HIDE);
    }
    result->Success();
    return;
  }

  if (call.method_name() == "hide") {
    g_mini.visible = false;
    if (g_mini.window && IsWindow(g_mini.window)) {
      ShowWindow(g_mini.window, SW_HIDE);
    }
    result->Success();
    return;
  }

  result->NotImplemented();
}
