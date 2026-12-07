#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/event_channel.h>
#include <flutter/event_sink.h>
#include <flutter/standard_method_codec.h>

#include <memory>
#include <string>
#include <vector>

#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject &project);
  virtual ~FlutterWindow();

protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

private:
  void SetupTray();
  void RemoveTray();
  void ShowTrayMenu();
  void ShowFromTray();
  void HideToTray();
  void QuitFromTray();
  void UpdateTrayIcon();
  void StopNetworkMonitoring();
  bool CompleteStartupVisibility(bool hidden);
  flutter::EncodableMap WindowGeometryValue();
  void NotifyWindowGeometry();
  void HandleExternalMailto(const std::wstring &url);

private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      mail_settings_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      window_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      login_items_channel_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>>
      mailto_channel_;
  std::vector<std::string> pending_mailto_urls_;
  std::unique_ptr<flutter::EventChannel<flutter::EncodableValue>> network_channel_;
  std::unique_ptr<flutter::EventSink<flutter::EncodableValue>> network_events_;
  HANDLE network_change_handle_ = nullptr;
  bool keep_running_in_background_ = false;
  bool tray_attention_ = false;
  bool tray_created_ = false;
  bool startup_visibility_pending_ = true;
  bool startup_hidden_ = false;
  std::wstring tray_show_label_ = L"Show Window";
  std::wstring tray_hide_label_ = L"Hide Window";
  std::wstring tray_quit_label_ = L"Quit Pebble";
};

#endif // RUNNER_FLUTTER_WINDOW_H_
