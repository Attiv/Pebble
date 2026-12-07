#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <string>

#include "flutter_window.h"
#include "utils.h"

namespace {

constexpr wchar_t kInstanceMutexName[] =
    L"Local\\Pebble.MailClient.SingleInstance";
constexpr ULONG_PTR kMailtoCopyData = 0x5045424C;  // 'PEBL'

std::wstring MailtoArgument() {
  int argc = 0;
  wchar_t **argv = ::CommandLineToArgvW(::GetCommandLineW(), &argc);
  if (argv == nullptr) {
    return {};
  }
  std::wstring value;
  for (int i = 1; i < argc; ++i) {
    const std::wstring argument = argv[i];
    if (argument.size() > 7 &&
        _wcsnicmp(argument.c_str(), L"mailto:", 7) == 0) {
      value = argument;
      break;
    }
  }
  ::LocalFree(argv);
  return value;
}

// Forward a warm launch to the running instance's window. The first
// instance may still be creating its window, so retry briefly before
// giving up and letting this process start normally.
bool ForwardToExistingInstance(const std::wstring &mailto) {
  for (int attempt = 0; attempt < 20; ++attempt) {
    HWND existing =
        ::FindWindowW(L"FLUTTER_RUNNER_WIN32_WINDOW", L"pebble");
    if (existing != nullptr) {
      COPYDATASTRUCT data{};
      data.dwData = kMailtoCopyData;
      data.cbData =
          static_cast<DWORD>((mailto.size() + 1) * sizeof(wchar_t));
      data.lpData = const_cast<wchar_t *>(mailto.c_str());
      ::SendMessageW(existing, WM_COPYDATA, 0,
                     reinterpret_cast<LPARAM>(&data));
      return true;
    }
    ::Sleep(50);
  }
  return false;
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  // One instance owns the profile. A warm launch (for example a mailto
  // activation) forwards its URL to the running instance and exits.
  HANDLE instance_mutex =
      ::CreateMutexW(nullptr, FALSE, kInstanceMutexName);
  const bool already_running =
      instance_mutex != nullptr && ::GetLastError() == ERROR_ALREADY_EXISTS;
  if (already_running && ForwardToExistingInstance(MailtoArgument())) {
    if (instance_mutex != nullptr) {
      ::CloseHandle(instance_mutex);
    }
    ::CoUninitialize();
    return EXIT_SUCCESS;
  }

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"pebble", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  if (instance_mutex != nullptr) {
    ::CloseHandle(instance_mutex);
  }
  ::CoUninitialize();
  return EXIT_SUCCESS;
}
