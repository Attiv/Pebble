#include <winsock2.h>
#include "flutter_window.h"
#include <flutter/event_stream_handler_functions.h>
#include <iphlpapi.h>
#include <netioapi.h>

#include <array>
#include <optional>
#include <string>
#include <vector>

#include <dwmapi.h>
#include <shellapi.h>
#include <windows.h>

#include "flutter/generated_plugin_registrant.h"
#include "resource.h"
#include "login_items.h"

#ifndef DWMWA_USE_IMMERSIVE_DARK_MODE
#define DWMWA_USE_IMMERSIVE_DARK_MODE 20
#endif

constexpr UINT kTrayCallbackMessage = WM_APP + 1;
constexpr UINT kNetworkChangedMessage = WM_APP + 2;
constexpr UINT kTrayId = 1;
constexpr UINT kTrayShowCommand = 1001;
constexpr UINT kTrayHideCommand = 1002;
constexpr UINT kTrayQuitCommand = 1003;
constexpr UINT_PTR kStartupVisibilityTimer = 148;
constexpr ULONG_PTR kMailtoCopyData = 0x5045424C;  // 'PEBL'

namespace {

bool NetworkRouteAvailable() {
  PMIB_IPFORWARD_TABLE2 routes = nullptr;
  if (GetIpForwardTable2(AF_UNSPEC, &routes) != NO_ERROR) return false;
  bool available = false;
  for (ULONG i = 0; i < routes->NumEntries; ++i) {
    const auto &route = routes->Table[i];
    if (route.DestinationPrefix.PrefixLength != 0) continue;
    MIB_IF_ROW2 interface_row{};
    interface_row.InterfaceLuid = route.InterfaceLuid;
    if (GetIfEntry2(&interface_row) == NO_ERROR &&
        interface_row.OperStatus == IfOperStatusUp &&
        interface_row.Type != IF_TYPE_SOFTWARE_LOOPBACK) {
      available = true;
      break;
    }
  }
  FreeMibTable(routes);
  return available;
}

void CALLBACK NetworkRouteChanged(PVOID context, PMIB_IPFORWARD_ROW2,
                                 MIB_NOTIFICATION_TYPE) {
  PostMessage(static_cast<HWND>(context), kNetworkChangedMessage, 0, 0);
}

bool SetUserRegistryString(const wchar_t *path, const wchar_t *name,
                           const std::wstring &value) {
  HKEY key = nullptr;
  if (RegCreateKeyExW(HKEY_CURRENT_USER, path, 0, nullptr,
                      REG_OPTION_NON_VOLATILE, KEY_SET_VALUE, nullptr, &key,
                      nullptr) != ERROR_SUCCESS) {
    return false;
  }
  const auto size = static_cast<DWORD>((value.size() + 1) * sizeof(wchar_t));
  const auto status =
      RegSetValueExW(key, name, 0, REG_SZ,
                     reinterpret_cast<const BYTE *>(value.c_str()), size);
  RegCloseKey(key);
  return status == ERROR_SUCCESS;
}

bool RegisterPebbleMailClient(const std::wstring &executable) {
  const auto open_command = std::wstring(L"\"") + executable + L"\" \"%1\"";
  return SetUserRegistryString(L"SOFTWARE\\Clients\\Mail\\Pebble", L"",
                               L"Pebble") &&
         SetUserRegistryString(
             L"SOFTWARE\\Clients\\Mail\\Pebble\\shell\\open\\command", L"",
             std::wstring(L"\"") + executable + L"\"") &&
         SetUserRegistryString(L"SOFTWARE\\Clients\\Mail\\Pebble\\Capabilities",
                               L"ApplicationName", L"Pebble") &&
         SetUserRegistryString(L"SOFTWARE\\Clients\\Mail\\Pebble\\Capabilities",
                               L"ApplicationDescription",
                               L"Pebble Email Client") &&
         SetUserRegistryString(
             L"SOFTWARE\\Clients\\Mail\\Pebble\\Capabilities\\UrlAssociations",
             L"mailto", L"Pebble.Url.mailto") &&
         SetUserRegistryString(L"SOFTWARE\\Classes\\Pebble.Url.mailto", L"",
                               L"Pebble Email URL") &&
         SetUserRegistryString(L"SOFTWARE\\Classes\\Pebble.Url.mailto",
                               L"URL Protocol", L"") &&
         SetUserRegistryString(
             L"SOFTWARE\\Classes\\Pebble.Url.mailto\\shell\\open\\command", L"",
             open_command) &&
         SetUserRegistryString(
             L"SOFTWARE\\RegisteredApplications", L"Pebble",
             L"SOFTWARE\\Clients\\Mail\\Pebble\\Capabilities");
}

bool OpenDefaultAppsSettings() {
  const auto result =
      ShellExecuteW(nullptr, L"open", L"ms-settings:defaultapps", nullptr,
                    nullptr, SW_SHOWNORMAL);
  return reinterpret_cast<INT_PTR>(result) > 32;
}

bool OpenDefaultMailSettings() {
  std::array<wchar_t, 32768> buffer{};
  const auto length = GetModuleFileNameW(nullptr, buffer.data(),
                                         static_cast<DWORD>(buffer.size()));
  if (length == 0 || length >= buffer.size())
    return false;
  if (!RegisterPebbleMailClient(std::wstring(buffer.data(), length)))
    return false;
  return OpenDefaultAppsSettings();
}

bool SyncTitlebarTheme(HWND window, const std::wstring &theme) {
  if (theme != L"dark" && theme != L"light")
    return false;
  BOOL dark = theme == L"dark" ? TRUE : FALSE;
  return SUCCEEDED(DwmSetWindowAttribute(window, DWMWA_USE_IMMERSIVE_DARK_MODE,
                                         &dark, sizeof(dark)));
}

std::wstring Utf8ToWide(const std::string &value) {
  if (value.empty())
    return {};
  const int size =
      MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value.data(),
                          static_cast<int>(value.size()), nullptr, 0);
  if (size <= 0)
    return {};
  std::wstring result(size, L'\0');
  if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, value.data(),
                          static_cast<int>(value.size()), result.data(),
                          size) != size) {
    return {};
  }
  return result;
}

std::string WideToUtf8(const std::wstring &value) {
  if (value.empty())
    return {};
  const int size = WideCharToMultiByte(CP_UTF8, 0, value.data(),
                                       static_cast<int>(value.size()),
                                       nullptr, 0, nullptr, nullptr);
  if (size <= 0)
    return {};
  std::string result(size, '\0');
  if (WideCharToMultiByte(CP_UTF8, 0, value.data(),
                          static_cast<int>(value.size()), result.data(),
                          size, nullptr, nullptr) != size) {
    return {};
  }
  return result;
}

bool BoundedLabel(const std::string &value, std::wstring *result) {
  if (value.empty() || value.size() > 256)
    return false;
  *result = Utf8ToWide(value);
  return !result->empty() && result->size() <= 256;
}

} // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject &project)
    : project_(project) {}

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
  login_items_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "com.vitta.pebble/login-items",
          &flutter::StandardMethodCodec::GetInstance());
  login_items_channel_->SetMethodCallHandler([](const auto &call, auto result) {
    if (call.method_name() == "openLoginItemsSettings") {
      const auto opened = ShellExecuteW(nullptr, L"open", L"ms-settings:startupapps",
                                        nullptr, nullptr, SW_SHOWNORMAL);
      if (reinterpret_cast<INT_PTR>(opened) > 32) result->Success();
      else result->Error("login_item_unavailable", "Startup settings could not be opened", nullptr);
      return;
    }
    if (call.method_name() != "getLoginItemStatus" && call.method_name() != "setLoginItemEnabled") {
      result->NotImplemented();
      return;
    }
    std::array<wchar_t, 32768> path{};
    const auto length = GetModuleFileNameW(nullptr, path.data(), static_cast<DWORD>(path.size()));
    if (length == 0 || length >= path.size()) {
      result->Error("login_item_unavailable", "Startup registration is unavailable", nullptr);
      return;
    }
    pebble::WindowsLoginItems settings(std::wstring(path.data(), length));
    std::string status;
    bool ok = false;
    if (call.method_name() == "getLoginItemStatus") {
      ok = settings.Read(&status);
    } else {
      const auto *enabled = std::get_if<bool>(call.arguments());
      if (enabled != nullptr) ok = settings.SetEnabled(*enabled, &status);
    }
    if (ok) result->Success(flutter::EncodableValue(status));
    else result->Error("login_item_unavailable", "Refresh startup registration and retry", nullptr);
  });
  mail_settings_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(),
          "com.vitta.pebble/mail-settings",
          &flutter::StandardMethodCodec::GetInstance());
  mail_settings_channel_->SetMethodCallHandler(
      [](const auto &call, auto result) {
        if (call.method_name() != "openDefaultMailSettings") {
          result->NotImplemented();
          return;
        }
        if (!OpenDefaultMailSettings()) {
          result->Error("mail_settings_unavailable",
                        "Default mail settings could not be opened", nullptr);
          return;
        }
        result->Success(flutter::EncodableValue());
      });
  mailto_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "com.vitta.pebble/mailto",
          &flutter::StandardMethodCodec::GetInstance());
  mailto_channel_->SetMethodCallHandler(
      [this](const auto &call, auto result) {
        if (call.method_name() != "takePendingMailtoUrls") {
          result->NotImplemented();
          return;
        }
        flutter::EncodableList values;
        values.reserve(pending_mailto_urls_.size());
        for (const auto &url : pending_mailto_urls_) {
          values.emplace_back(url);
        }
        pending_mailto_urls_.clear();
        result->Success(flutter::EncodableValue(values));
      });
  window_channel_ =
      std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
          flutter_controller_->engine()->messenger(), "com.vitta.pebble/window",
          &flutter::StandardMethodCodec::GetInstance());
  network_channel_ = std::make_unique<flutter::EventChannel<flutter::EncodableValue>>(
    flutter_controller_->engine()->messenger(), "com.vitta.pebble/network",
    &flutter::StandardMethodCodec::GetInstance());
  network_channel_->SetStreamHandler(std::make_unique<flutter::StreamHandlerFunctions<flutter::EncodableValue>>(
    [this](const auto *, std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> &&events)
        -> std::unique_ptr<flutter::StreamHandlerError<flutter::EncodableValue>> {
      StopNetworkMonitoring();
      const auto status = NotifyRouteChange2(AF_UNSPEC, NetworkRouteChanged, GetHandle(), TRUE, &network_change_handle_);
      if (status != NO_ERROR) {
        network_change_handle_ = nullptr;
        events->Error("network_unavailable", "Network monitoring is unavailable", nullptr);
        return nullptr;
      }
      network_events_ = std::move(events);
      network_events_->Success(flutter::EncodableValue(NetworkRouteAvailable()));
      return nullptr;
    },
    [this](const auto *) -> std::unique_ptr<flutter::StreamHandlerError<flutter::EncodableValue>> {
      StopNetworkMonitoring();
      return nullptr;
    }));
  window_channel_->SetMethodCallHandler([this](const auto &call, auto result) {
    if (call.method_name() == "canStartHiddenToTray") {
      result->Success(flutter::EncodableValue(tray_created_));
      return;
    }
    if (call.method_name() == "completeStartupVisibility") {
      const auto *hidden = std::get_if<bool>(call.arguments());
      if (hidden == nullptr) {
        result->Error("window_invalid_state", "Startup visibility is invalid", nullptr);
        return;
      }
      result->Success(flutter::EncodableValue(CompleteStartupVisibility(*hidden)));
      return;
    }
    if (call.method_name() == "setKeepRunningInBackground") {
      const auto *enabled = std::get_if<bool>(call.arguments());
      if (enabled == nullptr) {
        result->Error("tray_invalid_state", "Background setting is invalid",
                      nullptr);
        return;
      }
      if (*enabled && !tray_created_) {
        result->Error("tray_unavailable", "System tray is unavailable",
                      nullptr);
        return;
      }
      keep_running_in_background_ = *enabled;
      if (!keep_running_in_background_ && !startup_visibility_pending_)
        Show();
      result->Success(flutter::EncodableValue(true));
      return;
    }
    if (call.method_name() == "setTrayMenuLabels") {
      const auto *args = std::get_if<flutter::EncodableMap>(call.arguments());
      if (args == nullptr) {
        result->Error("tray_invalid_labels", "Tray labels are invalid",
                      nullptr);
        return;
      }
      const auto read = [&](const char *key, std::wstring *target) {
        const auto item = args->find(flutter::EncodableValue(key));
        if (item == args->end())
          return false;
        const auto *value = std::get_if<std::string>(&item->second);
        return value != nullptr && BoundedLabel(*value, target);
      };
      std::wstring show, hide, quit;
      if (!read("show", &show) || !read("hide", &hide) ||
          !read("quit", &quit)) {
        result->Error("tray_invalid_labels", "Tray labels are invalid",
                      nullptr);
        return;
      }
      tray_show_label_ = std::move(show);
      tray_hide_label_ = std::move(hide);
      tray_quit_label_ = std::move(quit);
      result->Success(flutter::EncodableValue());
      return;
    }
    if (call.method_name() == "setTrayAttention") {
      const auto *active = std::get_if<bool>(call.arguments());
      if (active == nullptr) {
        result->Error("tray_invalid_state", "Tray attention is invalid",
                      nullptr);
        return;
      }
      tray_attention_ = *active && GetForegroundWindow() != GetHandle();
      UpdateTrayIcon();
      result->Success(flutter::EncodableValue());
      return;
    }
    if (call.method_name() == "getWindowGeometry") {
      result->Success(flutter::EncodableValue(WindowGeometryValue()));
      return;
    }
    if (call.method_name() == "getWindowDisplays") {
      flutter::EncodableList displays;
      EnumDisplayMonitors(
          nullptr, nullptr,
          [](HMONITOR monitor, HDC, LPRECT, LPARAM data) -> BOOL {
            MONITORINFO info{};
            info.cbSize = sizeof(info);
            if (GetMonitorInfo(monitor, &info)) {
              auto *list =
                  reinterpret_cast<flutter::EncodableList *>(data);
              list->push_back(flutter::EncodableValue(flutter::EncodableMap{
                  {flutter::EncodableValue("x"),
                   flutter::EncodableValue(
                       static_cast<int64_t>(info.rcMonitor.left))},
                  {flutter::EncodableValue("y"),
                   flutter::EncodableValue(
                       static_cast<int64_t>(info.rcMonitor.top))},
                  {flutter::EncodableValue("width"),
                   flutter::EncodableValue(static_cast<int64_t>(
                       info.rcMonitor.right - info.rcMonitor.left))},
                  {flutter::EncodableValue("height"),
                   flutter::EncodableValue(static_cast<int64_t>(
                       info.rcMonitor.bottom - info.rcMonitor.top))},
                  {flutter::EncodableValue("maximized"),
                   flutter::EncodableValue(false)},
              }));
            }
            return TRUE;
          },
          reinterpret_cast<LPARAM>(&displays));
      result->Success(flutter::EncodableValue(displays));
      return;
    }
    if (call.method_name() == "setWindowGeometry") {
      const auto *args = std::get_if<flutter::EncodableMap>(call.arguments());
      const auto read = [&](const char *key) -> std::optional<int64_t> {
        if (args == nullptr) return std::nullopt;
        const auto item = args->find(flutter::EncodableValue(key));
        if (item == args->end()) return std::nullopt;
        if (const auto *value = std::get_if<int64_t>(&item->second))
          return *value;
        if (const auto *value = std::get_if<int32_t>(&item->second))
          return *value;
        if (const auto *value = std::get_if<double>(&item->second))
          return static_cast<int64_t>(*value);
        return std::nullopt;
      };
      const auto x = read("x");
      const auto y = read("y");
      const auto width = read("width");
      const auto height = read("height");
      if (!x || !y || !width || !height || *width < 200 || *height < 120) {
        result->Error("window_invalid_geometry",
                      "Window geometry is invalid", nullptr);
        return;
      }
      bool maximized = false;
      if (args != nullptr) {
        const auto item = args->find(flutter::EncodableValue("maximized"));
        if (item != args->end()) {
          if (const auto *value = std::get_if<bool>(&item->second))
            maximized = *value;
        }
      }
      HWND handle = GetHandle();
      if (IsZoomed(handle)) ShowWindow(handle, SW_RESTORE);
      SetWindowPos(handle, nullptr, static_cast<int>(*x),
                   static_cast<int>(*y), static_cast<int>(*width),
                   static_cast<int>(*height), SWP_NOZORDER | SWP_NOACTIVATE);
      if (maximized) ShowWindow(handle, SW_MAXIMIZE);
      result->Success(flutter::EncodableValue(true));
      return;
    }
    if (call.method_name() != "syncTitlebarTheme") {
      result->NotImplemented();
      return;
    }
    const auto *theme = std::get_if<std::string>(call.arguments());
    if (theme == nullptr ||
        !SyncTitlebarTheme(GetHandle(),
                           std::wstring(theme->begin(), theme->end()))) {
      result->Error("window_invalid_theme", "Window appearance is unavailable",
                    nullptr);
      return;
    }
    result->Success(flutter::EncodableValue());
  });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  SetupTray();

  flutter_controller_->engine()->SetNextFrameCallback([this]() {
    if (!startup_visibility_pending_ && !startup_hidden_) Show();
  });
  if (SetTimer(GetHandle(), kStartupVisibilityTimer, 5000, nullptr) == 0)
    CompleteStartupVisibility(false);

  // Ensure Dart can finish startup even if the first frame completed before registration.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  KillTimer(GetHandle(), kStartupVisibilityTimer);
  StopNetworkMonitoring();
  network_channel_.reset();
  RemoveTray();
  window_channel_.reset();
  login_items_channel_.reset();
  mail_settings_channel_.reset();
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

void FlutterWindow::StopNetworkMonitoring() {
  if (network_change_handle_ != nullptr) {
    CancelMibChangeNotify2(network_change_handle_);
    network_change_handle_ = nullptr;
  }
  network_events_.reset();
}

void FlutterWindow::SetupTray() {
  if (tray_created_ || GetHandle() == nullptr)
    return;
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = GetHandle();
  data.uID = kTrayId;
  data.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
  data.uCallbackMessage = kTrayCallbackMessage;
  data.hIcon =
      LoadIcon(GetModuleHandle(nullptr), MAKEINTRESOURCE(IDI_APP_ICON));
  wcscpy_s(data.szTip, L"Pebble");
  tray_created_ = Shell_NotifyIconW(NIM_ADD, &data) == TRUE;
}

void FlutterWindow::RemoveTray() {
  if (!tray_created_ || GetHandle() == nullptr)
    return;
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = GetHandle();
  data.uID = kTrayId;
  Shell_NotifyIconW(NIM_DELETE, &data);
  tray_created_ = false;
}

void FlutterWindow::UpdateTrayIcon() {
  if (!tray_created_ || GetHandle() == nullptr)
    return;
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = GetHandle();
  data.uID = kTrayId;
  data.uFlags = NIF_TIP;
  wcscpy_s(data.szTip, tray_attention_ ? L"Pebble - New mail" : L"Pebble");
  Shell_NotifyIconW(NIM_MODIFY, &data);
}

void FlutterWindow::ShowFromTray() {
  startup_visibility_pending_ = false;
  startup_hidden_ = false;
  KillTimer(GetHandle(), kStartupVisibilityTimer);
  tray_attention_ = false;
  UpdateTrayIcon();
  Show();
  SetForegroundWindow(GetHandle());
}

void FlutterWindow::HideToTray() {
  startup_visibility_pending_ = false;
  startup_hidden_ = true;
  KillTimer(GetHandle(), kStartupVisibilityTimer);
  ShowWindow(GetHandle(), SW_HIDE);
}

bool FlutterWindow::CompleteStartupVisibility(bool hidden) {
  if (!startup_visibility_pending_) return true;
  startup_visibility_pending_ = false;
  KillTimer(GetHandle(), kStartupVisibilityTimer);
  startup_hidden_ = hidden && tray_created_;
  if (startup_hidden_) ShowWindow(GetHandle(), SW_HIDE);
  else Show();
  return !hidden || startup_hidden_;
}

void FlutterWindow::QuitFromTray() {
  keep_running_in_background_ = false;
  PostMessage(GetHandle(), WM_CLOSE, 0, 0);
}

void FlutterWindow::ShowTrayMenu() {
  HMENU menu = CreatePopupMenu();
  if (menu == nullptr)
    return;
  AppendMenuW(menu, MF_STRING, kTrayShowCommand, tray_show_label_.c_str());
  AppendMenuW(menu, MF_STRING, kTrayHideCommand, tray_hide_label_.c_str());
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kTrayQuitCommand, tray_quit_label_.c_str());
  POINT point;
  GetCursorPos(&point);
  SetForegroundWindow(GetHandle());
  const UINT command =
      TrackPopupMenu(menu, TPM_RETURNCMD | TPM_NONOTIFY, point.x, point.y, 0,
                     GetHandle(), nullptr);
  PostMessage(GetHandle(), WM_NULL, 0, 0);
  DestroyMenu(menu);
  switch (command) {
  case kTrayShowCommand:
    ShowFromTray();
    break;
  case kTrayHideCommand:
    HideToTray();
    break;
  case kTrayQuitCommand:
    QuitFromTray();
    break;
  }
}

flutter::EncodableMap FlutterWindow::WindowGeometryValue() {
  RECT rect{};
  GetWindowRect(GetHandle(), &rect);
  return flutter::EncodableMap{
      {flutter::EncodableValue("x"),
       flutter::EncodableValue(static_cast<int64_t>(rect.left))},
      {flutter::EncodableValue("y"),
       flutter::EncodableValue(static_cast<int64_t>(rect.top))},
      {flutter::EncodableValue("width"),
       flutter::EncodableValue(
           static_cast<int64_t>(rect.right - rect.left))},
      {flutter::EncodableValue("height"),
       flutter::EncodableValue(
           static_cast<int64_t>(rect.bottom - rect.top))},
      {flutter::EncodableValue("maximized"),
       flutter::EncodableValue(IsZoomed(GetHandle()) != FALSE)},
  };
}

void FlutterWindow::HandleExternalMailto(const std::wstring &url) {
  // A warm launch always surfaces the existing window; a mailto URL is
  // additionally queued for the Dart intake, which owns parsing and
  // the session-only pending list.
  ShowFromTray();
  if (url.empty() || url.size() > 64 * 1024 ||
      _wcsnicmp(url.c_str(), L"mailto:", 7) != 0) {
    return;
  }
  const std::string value = WideToUtf8(url);
  if (value.empty() || pending_mailto_urls_.size() >= 16) {
    return;
  }
  for (const auto &pending : pending_mailto_urls_) {
    if (pending == value) return;
  }
  pending_mailto_urls_.push_back(value);
  if (mailto_channel_) {
    mailto_channel_->InvokeMethod("pendingMailto", nullptr);
  }
}

void FlutterWindow::NotifyWindowGeometry() {
  if (window_channel_) {
    window_channel_->InvokeMethod(
        "windowGeometryChanged",
        std::make_unique<flutter::EncodableValue>(WindowGeometryValue()));
  }
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_TIMER && wparam == kStartupVisibilityTimer) {
    CompleteStartupVisibility(false);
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
  case WM_COPYDATA: {
    const auto *data = reinterpret_cast<const COPYDATASTRUCT *>(lparam);
    if (data != nullptr && data->dwData == kMailtoCopyData &&
        data->lpData != nullptr) {
      const auto *chars = static_cast<const wchar_t *>(data->lpData);
      const size_t count = data->cbData / sizeof(wchar_t);
      std::wstring url(chars, count);
      while (!url.empty() && url.back() == L'\0') {
        url.pop_back();
      }
      HandleExternalMailto(url);
      return TRUE;
    }
    break;
  }
  case WM_WINDOWPOSCHANGED:
    NotifyWindowGeometry();
    break;
  case kNetworkChangedMessage:
    if (network_events_) network_events_->Success(flutter::EncodableValue(NetworkRouteAvailable()));
    return 0;
  case WM_CLOSE:
    if (keep_running_in_background_) {
      HideToTray();
      return 0;
    }
    break;
  case kTrayCallbackMessage:
    if (lparam == WM_LBUTTONDBLCLK) {
      ShowFromTray();
    } else if (lparam == WM_RBUTTONUP) {
      ShowTrayMenu();
    }
    return 0;
  case WM_FONTCHANGE:
    flutter_controller_->engine()->ReloadSystemFonts();
    break;
  case WM_ACTIVATE:
    if (LOWORD(wparam) != WA_INACTIVE) {
      tray_attention_ = false;
      UpdateTrayIcon();
    }
    break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
