#ifdef NDEBUG
#undef NDEBUG
#endif
#include "login_items.h"

#include <glib/gstdio.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cassert>
#include <string>

// Build only as the isolated fixture executable, never as part of the app runner.
int main() {
  g_autofree gchar *temporary = g_dir_make_tmp("pebble-autostart-fixture-XXXXXX", nullptr);
  assert(temporary != nullptr);
  const std::string root = temporary;
  const std::string executable = root + "/Pebble $`\"\\ 邮件";
  const std::string config = root + "/config";
  const std::string entry_path = config + "/autostart/com.vitta.pebble.flutter.desktop";
  assert(g_file_set_contents(executable.c_str(), "fixture", -1, nullptr));
  assert(g_chmod(executable.c_str(), 0700) == 0);
  pebble::LinuxLoginItems settings(config, executable);
  std::string status;
  assert(settings.Read(&status) && status == "notRegistered");
  assert(!g_file_test(config.c_str(), G_FILE_TEST_EXISTS));
  assert(settings.SetEnabled(false, &status) && status == "notRegistered");
  assert(!g_file_test(config.c_str(), G_FILE_TEST_EXISTS));
  assert(settings.SetEnabled(true, &status) && status == "registered");
  struct stat metadata{};
  assert(g_stat(entry_path.c_str(), &metadata) == 0 && (metadata.st_mode & 0777) == 0600);
  g_autoptr(GKeyFile) entry = g_key_file_new();
  assert(g_key_file_load_from_file(entry, entry_path.c_str(), G_KEY_FILE_NONE, nullptr));
  g_autofree gchar *command = g_key_file_get_string(entry, "Desktop Entry", "Exec", nullptr);
  gint argc = 0;
  gchar **argv = nullptr;
  assert(g_shell_parse_argv(command, &argc, &argv, nullptr));
  assert(argc == 1 && executable == argv[0]);
  g_strfreev(argv);
  g_key_file_set_string(entry, "Desktop Entry", "X-Fixture-Preserve", "sibling value");
  assert(g_key_file_save_to_file(entry, entry_path.c_str(), nullptr));
  assert(settings.SetEnabled(false, &status) && status == "notRegistered");
  assert(g_key_file_load_from_file(entry, entry_path.c_str(), G_KEY_FILE_NONE, nullptr));
  g_autofree gchar *preserved = g_key_file_get_string(entry, "Desktop Entry", "X-Fixture-Preserve", nullptr);
  assert(g_strcmp0(preserved, "sibling value") == 0);
  assert(settings.SetEnabled(true, &status) && status == "registered");
  pebble::LinuxLoginItems foreign(config, "/bin/sh");
  assert(foreign.Read(&status) && status == "notFound");
  assert(!foreign.SetEnabled(false, &status));
  assert(settings.Read(&status) && status == "registered");
  assert(g_key_file_load_from_file(entry, entry_path.c_str(), G_KEY_FILE_NONE, nullptr));
  g_key_file_set_boolean(entry, "Desktop Entry", "X-GNOME-Autostart-enabled", FALSE);
  assert(g_key_file_save_to_file(entry, entry_path.c_str(), nullptr));
  assert(settings.Read(&status) && status == "notRegistered");
  assert(settings.SetEnabled(true, &status) && status == "registered");
  assert(g_file_set_contents(entry_path.c_str(), "broken entry", -1, nullptr));
  assert(settings.Read(&status) && status == "notFound");
  assert(!settings.SetEnabled(true, &status));
  const std::string oversized(64 * 1024 + 1, 'a');
  assert(g_file_set_contents(entry_path.c_str(), oversized.data(), oversized.size(), nullptr));
  assert(settings.Read(&status) && status == "notFound");
  assert(!settings.SetEnabled(false, &status));
  assert(g_unlink(entry_path.c_str()) == 0);
  const std::string sentinel = root + "/sentinel";
  assert(g_file_set_contents(sentinel.c_str(), "keep", -1, nullptr));
  assert(symlink(sentinel.c_str(), entry_path.c_str()) == 0);
  assert(settings.Read(&status) && status == "notFound");
  assert(!settings.SetEnabled(true, &status));
  g_autofree gchar *contents = nullptr;
  assert(g_file_get_contents(sentinel.c_str(), &contents, nullptr, nullptr));
  assert(g_strcmp0(contents, "keep") == 0);
  assert(g_unlink(entry_path.c_str()) == 0);
  assert(mkfifo(entry_path.c_str(), 0600) == 0);
  assert(settings.Read(&status) && status == "notFound");
  assert(!settings.SetEnabled(true, &status));
  pebble::LinuxLoginItems percent(config, root + "/unsupported%path");
  assert(percent.Read(&status) && status == "notFound");
  assert(g_unlink(entry_path.c_str()) == 0);
  assert(g_unlink(sentinel.c_str()) == 0);
  assert(g_unlink(executable.c_str()) == 0);
  assert(g_rmdir((config + "/autostart").c_str()) == 0);
  assert(g_rmdir(config.c_str()) == 0);
  assert(g_rmdir(root.c_str()) == 0);
}
