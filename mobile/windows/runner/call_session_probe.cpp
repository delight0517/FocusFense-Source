#define NOMINMAX
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <audiopolicy.h>
#include <mmdeviceapi.h>
#include <shellapi.h>
#include <algorithm>
#include <cwctype>
#include <iostream>
#include <set>
#include <string>
#include <vector>

static std::wstring lower(std::wstring value) {
  std::transform(value.begin(), value.end(), value.begin(),
      [](wchar_t c) { return static_cast<wchar_t>(std::towlower(c)); });
  return value;
}

static std::wstring basename(const std::wstring& path) {
  const size_t pos = path.find_last_of(L"\\/");
  return pos == std::wstring::npos ? path : path.substr(pos + 1);
}

static bool process_name(DWORD pid, std::wstring& name) {
  HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
  if (!process) return false;
  std::vector<wchar_t> buffer(32768);
  DWORD size = static_cast<DWORD>(buffer.size());
  const BOOL ok = QueryFullProcessImageNameW(process, 0, buffer.data(), &size);
  CloseHandle(process);
  if (!ok) return false;
  name = basename(std::wstring(buffer.data(), size));
  return true;
}

static void emit_utf8(const std::wstring& value) {
  const int needed = WideCharToMultiByte(CP_UTF8, 0, value.c_str(),
      static_cast<int>(value.size()), nullptr, 0, nullptr, nullptr);
  if (needed <= 0) return;
  std::string utf8(static_cast<size_t>(needed), '\0');
  WideCharToMultiByte(CP_UTF8, 0, value.c_str(), static_cast<int>(value.size()),
      &utf8[0], needed, nullptr, nullptr);
  std::cout << utf8 << std::endl;
}

int wmain() {
  int argc = 0;
  LPWSTR* argv = CommandLineToArgvW(GetCommandLineW(), &argc);
  if (!argv) return 2;
  std::set<std::wstring> allowed;
  for (int i = 1; i < argc; ++i) allowed.insert(lower(argv[i]));
  LocalFree(argv);
  if (allowed.empty()) return 0;

  const HRESULT init = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
  if (FAILED(init)) return 3;

  IMMDeviceEnumerator* devices = nullptr;
  HRESULT hr = CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr,
      CLSCTX_ALL, __uuidof(IMMDeviceEnumerator),
      reinterpret_cast<void**>(&devices));
  if (FAILED(hr) || !devices) {
    CoUninitialize();
    return 4;
  }

  IMMDeviceCollection* collection = nullptr;
  hr = devices->EnumAudioEndpoints(eRender, DEVICE_STATE_ACTIVE, &collection);
  std::set<std::wstring> matches;
  if (SUCCEEDED(hr) && collection) {
    UINT count = 0;
    collection->GetCount(&count);
    for (UINT i = 0; i < count; ++i) {
      IMMDevice* device = nullptr;
      if (FAILED(collection->Item(i, &device)) || !device) continue;
      IAudioSessionManager2* manager = nullptr;
      hr = device->Activate(__uuidof(IAudioSessionManager2), CLSCTX_ALL,
          nullptr, reinterpret_cast<void**>(&manager));
      if (SUCCEEDED(hr) && manager) {
        IAudioSessionEnumerator* sessions = nullptr;
        if (SUCCEEDED(manager->GetSessionEnumerator(&sessions)) && sessions) {
          int sessionCount = 0;
          sessions->GetCount(&sessionCount);
          for (int j = 0; j < sessionCount; ++j) {
            IAudioSessionControl* control = nullptr;
            if (FAILED(sessions->GetSession(j, &control)) || !control) continue;
            AudioSessionState state = AudioSessionStateInactive;
            if (SUCCEEDED(control->GetState(&state)) && state == AudioSessionStateActive) {
              IAudioSessionControl2* control2 = nullptr;
              if (SUCCEEDED(control->QueryInterface(__uuidof(IAudioSessionControl2),
                    reinterpret_cast<void**>(&control2))) && control2) {
                DWORD pid = 0;
                const HRESULT soundHr = control2->IsSystemSoundsSession();
                if (soundHr != S_OK &&
                    SUCCEEDED(control2->GetProcessId(&pid)) && pid != 0) {
                  std::wstring name;
                  if (process_name(pid, name) && allowed.count(lower(name))) {
                    matches.insert(name);
                  }
                }
                control2->Release();
              }
            }
            control->Release();
          }
          sessions->Release();
        }
        manager->Release();
      }
      device->Release();
    }
    collection->Release();
  }
  devices->Release();
  CoUninitialize();

  for (const auto& match : matches) emit_utf8(match);
  return 0;
}
