#include "login_items.h"

#include <glib/gstdio.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>

#include <array>
#include <cerrno>
#include <cstring>
#include <cstdio>
#include <memory>
#include <utility>

namespace pebble {
namespace {
constexpr char kGroup[] = "Desktop Entry";
constexpr char kOwner[] = "X-Pebble-Flutter-Executable";
constexpr gsize kMaximumEntryBytes = 64 * 1024;
}

LinuxLoginItems::LinuxLoginItems(std::string config_home, std::string executable)
    : executable_(std::move(executable)) {
  if (!g_path_is_absolute(config_home.c_str()) ||
      !g_path_is_absolute(executable_.c_str()) ||
      !g_utf8_validate(executable_.c_str(), executable_.size(), nullptr) ||
      executable_.find_first_of("\r\n\0=", 0, 4) != std::string::npos ||
      executable_.find('%') != std::string::npos) return;
  // shortcut: reject '%' in install paths; add tested field-code escaping when supporting those paths.
  directory_ = config_home + "/autostart";
  path_ = directory_ + "/com.vitta.pebble.flutter.desktop";
  command_ = "\"";
  for (const char value : executable_) {
    if (value == '\\' || value == '"' || value == '`' || value == '$') command_ += '\\';
    command_ += value;
  }
  command_ += '"';
}

bool LinuxLoginItems::Load(GKeyFile *entry, std::string *status,
                           std::string *etag, bool *exists) const {
  *exists = false;
  if (command_.empty() || !g_file_test(executable_.c_str(), G_FILE_TEST_IS_REGULAR) ||
      !g_file_test(executable_.c_str(), G_FILE_TEST_IS_EXECUTABLE)) {
    *status = "notFound";
    return true;
  }
  g_autoptr(GFile) file = g_file_new_for_path(path_.c_str());
  g_autoptr(GError) error = nullptr;
  g_autoptr(GFileInfo) info = g_file_query_info(file,
      G_FILE_ATTRIBUTE_STANDARD_TYPE "," G_FILE_ATTRIBUTE_STANDARD_SIZE,
      G_FILE_QUERY_INFO_NOFOLLOW_SYMLINKS, nullptr, &error);
  if (info == nullptr) {
    if (!g_error_matches(error, G_IO_ERROR, G_IO_ERROR_NOT_FOUND)) return false;
    *status = "notRegistered";
    return true;
  }
  *exists = true;
  *status = "notFound";
  if (g_file_info_get_file_type(info) != G_FILE_TYPE_REGULAR ||
      g_file_info_get_size(info) > static_cast<goffset>(kMaximumEntryBytes)) return true;
  const int fd = open(path_.c_str(), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
  if (fd < 0) return false;
  struct stat metadata{};
  if (fstat(fd, &metadata) != 0 || !S_ISREG(metadata.st_mode)) {
    close(fd);
    return false;
  }
  FILE *raw = fdopen(fd, "r");
  if (raw == nullptr) { close(fd); return false; }
  const auto close_file = [](FILE *file) { fclose(file); };
  std::unique_ptr<FILE, decltype(close_file)> input(raw, close_file);
  g_autoptr(GFile) opened_file = g_file_new_for_path(
      ("/proc/self/fd/" + std::to_string(fd)).c_str());
  g_autoptr(GFileInfo) opened_info = g_file_query_info(opened_file,
      G_FILE_ATTRIBUTE_ETAG_VALUE, G_FILE_QUERY_INFO_NONE, nullptr, &error);
  if (opened_info == nullptr ||
      !g_file_info_has_attribute(opened_info, G_FILE_ATTRIBUTE_ETAG_VALUE)) return false;
  const char *tag = g_file_info_get_etag(opened_info);
  if (tag == nullptr) return false;
  *etag = tag;
  std::array<char, kMaximumEntryBytes + 1> bytes{};
  const gsize length = fread(bytes.data(), 1, bytes.size(), input.get());
  if (ferror(input.get())) return false;
  if (length > kMaximumEntryBytes || std::memchr(bytes.data(), '\0', length) != nullptr)
    return true;
  g_autoptr(GFileInfo) after_read = g_file_query_info(opened_file,
      G_FILE_ATTRIBUTE_ETAG_VALUE, G_FILE_QUERY_INFO_NONE, nullptr, &error);
  if (after_read == nullptr ||
      !g_file_info_has_attribute(after_read, G_FILE_ATTRIBUTE_ETAG_VALUE) ||
      g_strcmp0(etag->c_str(), g_file_info_get_etag(after_read)) != 0) return false;
  if (!g_key_file_load_from_data(entry, bytes.data(), length,
      static_cast<GKeyFileFlags>(G_KEY_FILE_KEEP_COMMENTS | G_KEY_FILE_KEEP_TRANSLATIONS),
      nullptr)) return true;
  g_autofree gchar *owner = g_key_file_get_string(entry, kGroup, kOwner, nullptr);
  g_autofree gchar *command = g_key_file_get_string(entry, kGroup, "Exec", nullptr);
  g_autofree gchar *type = g_key_file_get_string(entry, kGroup, "Type", nullptr);
  if (g_strcmp0(owner, executable_.c_str()) != 0 ||
      g_strcmp0(command, command_.c_str()) != 0 || g_strcmp0(type, "Application") != 0)
    return true;
  gboolean hidden = FALSE;
  gboolean gnome_enabled = TRUE;
  if (g_key_file_has_key(entry, kGroup, "Hidden", nullptr))
    hidden = g_key_file_get_boolean(entry, kGroup, "Hidden", &error);
  if (error != nullptr) return true;
  if (g_key_file_has_key(entry, kGroup, "X-GNOME-Autostart-enabled", nullptr))
    gnome_enabled = g_key_file_get_boolean(entry, kGroup, "X-GNOME-Autostart-enabled", &error);
  if (error != nullptr) return true;
  *status = hidden || !gnome_enabled ? "notRegistered" : "registered";
  return true;
}

bool LinuxLoginItems::Read(std::string *status) const {
  g_autoptr(GKeyFile) entry = g_key_file_new();
  std::string etag;
  bool exists;
  return Load(entry, status, &etag, &exists);
}

bool LinuxLoginItems::Save(GKeyFile *entry, const std::string &etag, bool exists) const {
  gsize length = 0;
  g_autofree gchar *contents = g_key_file_to_data(entry, &length, nullptr);
  if (contents == nullptr || length > kMaximumEntryBytes) return false;
  g_autoptr(GFile) file = g_file_new_for_path(path_.c_str());
  if (exists) {
    if (etag.empty()) return false;
    return g_file_replace_contents(file, contents, length, etag.c_str(), FALSE,
        static_cast<GFileCreateFlags>(G_FILE_CREATE_PRIVATE | G_FILE_CREATE_REPLACE_DESTINATION),
        nullptr, nullptr, nullptr);
  }
  if (g_mkdir_with_parents(directory_.c_str(), 0700) != 0) return false;
  g_autofree gchar *temporary = g_strdup((path_ + ".XXXXXX").c_str());
  const int fd = g_mkstemp_full(temporary, O_RDWR | O_CLOEXEC, 0600);
  if (fd < 0) return false;
  gsize written = 0;
  bool ok = true;
  while (written < length) {
    const auto count = write(fd, contents + written, length - written);
    if (count < 0 && errno == EINTR) continue;
    if (count <= 0) { ok = false; break; }
    written += static_cast<gsize>(count);
  }
  if (ok) ok = fsync(fd) == 0;
  if (close(fd) != 0) ok = false;
  // Linking a complete private file publishes only if no entry appeared meanwhile.
  if (ok) ok = link(temporary, path_.c_str()) == 0;
  g_unlink(temporary);
  return ok;
}

bool LinuxLoginItems::SetEnabled(bool enabled, std::string *status) const {
  g_autoptr(GKeyFile) entry = g_key_file_new();
  std::string etag;
  bool exists;
  if (!Load(entry, status, &etag, &exists) || *status == "notFound") return false;
  if (!enabled && !exists) return true;
  if (!exists) {
    g_key_file_set_string(entry, kGroup, "Type", "Application");
    g_key_file_set_string(entry, kGroup, "Name", "Pebble (Flutter)");
    g_key_file_set_string(entry, kGroup, "Exec", command_.c_str());
    g_key_file_set_string(entry, kGroup, "TryExec", executable_.c_str());
    g_key_file_set_string(entry, kGroup, kOwner, executable_.c_str());
    g_key_file_set_boolean(entry, kGroup, "Terminal", FALSE);
  }
  g_key_file_set_boolean(entry, kGroup, "Hidden", !enabled);
  if (g_key_file_has_key(entry, kGroup, "X-GNOME-Autostart-enabled", nullptr))
    g_key_file_set_boolean(entry, kGroup, "X-GNOME-Autostart-enabled", enabled);
  return Save(entry, etag, exists) && Read(status);
}

} // namespace pebble
