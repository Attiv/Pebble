#ifndef RUNNER_LOGIN_ITEMS_H_
#define RUNNER_LOGIN_ITEMS_H_

#include <string>
#include <windows.h>

namespace pebble {

class WindowsLoginItems {
public:
  explicit WindowsLoginItems(
      std::wstring executable,
      std::wstring registry_path = L"Software\\Microsoft\\Windows\\CurrentVersion\\Run",
      std::wstring value_name = L"Pebble Flutter");
  bool Read(std::string *status) const;
  bool SetEnabled(bool enabled, std::string *status) const;

private:
  bool ReadValue(HKEY key, std::string *status) const;
  std::wstring command_;
  std::wstring registry_path_;
  std::wstring value_name_;
};

} // namespace pebble
#endif
