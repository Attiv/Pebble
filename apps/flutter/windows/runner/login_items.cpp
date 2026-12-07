#include "login_items.h"

#include <array>
#include <utility>

namespace pebble {

WindowsLoginItems::WindowsLoginItems(std::wstring executable,
                                   std::wstring registry_path,
                                   std::wstring value_name)
    : registry_path_(std::move(registry_path)), value_name_(std::move(value_name)) {
  if (!executable.empty() && executable.size() <= 258 &&
      executable.find_first_of(L"\"\r\n") == std::wstring::npos &&
      executable.find(L'\0') == std::wstring::npos) {
    command_ = L"\"" + executable + L"\"";
  }
}

bool WindowsLoginItems::ReadValue(HKEY key, std::string *status) const {
  std::array<wchar_t, 261> value{};
  DWORD bytes = static_cast<DWORD>(value.size() * sizeof(wchar_t));
  DWORD type = 0;
  const auto error = RegQueryValueExW(key, value_name_.c_str(),
      nullptr, &type, reinterpret_cast<BYTE *>(value.data()), &bytes);
  if (error == ERROR_FILE_NOT_FOUND) {
    *status = "notRegistered";
    return true;
  }
  if (error == ERROR_MORE_DATA) {
    *status = "notFound";
    return true;
  }
  if (error != ERROR_SUCCESS) return false;
  if (type != REG_SZ || bytes < sizeof(wchar_t) || bytes > sizeof(value) ||
      bytes % sizeof(wchar_t) != 0 ||
      value[bytes / sizeof(wchar_t) - 1] != L'\0') {
    *status = "notFound";
    return true;
  }
  const std::wstring actual(value.data(), bytes / sizeof(wchar_t) - 1);
  *status = actual == command_ ? "registered" : "notFound";
  return true;
}

bool WindowsLoginItems::Read(std::string *status) const {
  if (command_.empty()) { *status = "notFound"; return true; }
  HKEY key = nullptr;
  const auto error = RegOpenKeyExW(HKEY_CURRENT_USER, registry_path_.c_str(), 0,
                                 KEY_QUERY_VALUE, &key);
  if (error == ERROR_FILE_NOT_FOUND) {
    *status = "notRegistered";
    return true;
  }
  if (error != ERROR_SUCCESS) return false;
  const bool ok = ReadValue(key, status);
  RegCloseKey(key);
  return ok;
}

bool WindowsLoginItems::SetEnabled(bool enabled, std::string *status) const {
  if (!Read(status) || *status == "notFound") return false;
  if (!enabled && *status == "notRegistered") return true;
  HKEY key = nullptr;
  const auto error = RegCreateKeyExW(HKEY_CURRENT_USER, registry_path_.c_str(), 0,
      nullptr, REG_OPTION_NON_VOLATILE, KEY_QUERY_VALUE | KEY_SET_VALUE,
      nullptr, &key, nullptr);
  if (error != ERROR_SUCCESS) return false;
  bool ok = ReadValue(key, status) && *status != "notFound";
  if (ok) {
    if (enabled) {
      ok = RegSetValueExW(key, value_name_.c_str(), 0, REG_SZ,
          reinterpret_cast<const BYTE *>(command_.c_str()),
          static_cast<DWORD>((command_.size() + 1) * sizeof(wchar_t))) == ERROR_SUCCESS;
    } else {
      const auto deleted = RegDeleteValueW(key, value_name_.c_str());
      ok = deleted == ERROR_SUCCESS || deleted == ERROR_FILE_NOT_FOUND;
    }
  }
  RegCloseKey(key);
  return ok && Read(status);
}

} // namespace pebble
