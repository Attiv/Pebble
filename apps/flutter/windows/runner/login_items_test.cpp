#ifdef NDEBUG
#undef NDEBUG
#endif
#include "login_items.h"

#include <cassert>

// Build only as the isolated fixture executable, never as part of the app runner.
int main() {
  const std::wstring path = L"Software\\PebbleFlutterAutostartFixture\\" +
      std::to_wstring(GetCurrentProcessId()) + L"-" + std::to_wstring(GetTickCount64());
  const std::wstring executable = L"C:\\Pebble Fixtures\\\u90ae\u4ef6\\pebble.exe";
  pebble::WindowsLoginItems settings(executable, path, L"Fixture");
  std::string status;
  assert(settings.Read(&status) && status == "notRegistered");
  HKEY key = nullptr;
  assert(RegOpenKeyExW(HKEY_CURRENT_USER, path.c_str(), 0, KEY_READ, &key) == ERROR_FILE_NOT_FOUND);
  assert(settings.SetEnabled(true, &status) && status == "registered");
  assert(settings.Read(&status) && status == "registered");
  pebble::WindowsLoginItems foreign(L"C:\\Other\\pebble.exe", path, L"Fixture");
  assert(foreign.Read(&status) && status == "notFound");
  assert(!foreign.SetEnabled(false, &status));
  assert(!foreign.SetEnabled(true, &status));
  assert(settings.Read(&status) && status == "registered");
  assert(RegOpenKeyExW(HKEY_CURRENT_USER, path.c_str(), 0, KEY_SET_VALUE, &key) == ERROR_SUCCESS);
  const DWORD sentinel = 123;
  assert(RegSetValueExW(key, L"OtherApp", 0, REG_DWORD,
      reinterpret_cast<const BYTE *>(&sentinel), sizeof(sentinel)) == ERROR_SUCCESS);
  RegCloseKey(key);
  assert(settings.SetEnabled(false, &status) && status == "notRegistered");
  assert(settings.SetEnabled(false, &status) && status == "notRegistered");
  assert(RegOpenKeyExW(HKEY_CURRENT_USER, path.c_str(), 0, KEY_QUERY_VALUE | KEY_SET_VALUE, &key) == ERROR_SUCCESS);
  DWORD actual = 0, bytes = sizeof(actual), type = 0;
  assert(RegQueryValueExW(key, L"OtherApp", nullptr, &type,
      reinterpret_cast<BYTE *>(&actual), &bytes) == ERROR_SUCCESS);
  assert(type == REG_DWORD && actual == sentinel);
  assert(RegSetValueExW(key, L"Fixture", 0, REG_DWORD,
      reinterpret_cast<const BYTE *>(&sentinel), sizeof(sentinel)) == ERROR_SUCCESS);
  RegCloseKey(key);
  assert(settings.Read(&status) && status == "notFound");
  assert(!settings.SetEnabled(true, &status));
  pebble::WindowsLoginItems oversized(std::wstring(259, L'x'), path, L"LongPath");
  assert(oversized.Read(&status) && status == "notFound");
  assert(!oversized.SetEnabled(true, &status));
  assert(RegDeleteTreeW(HKEY_CURRENT_USER, path.c_str()) == ERROR_SUCCESS);
}
