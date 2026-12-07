#ifndef RUNNER_LOGIN_ITEMS_H_
#define RUNNER_LOGIN_ITEMS_H_

#include <gio/gio.h>
#include <string>

namespace pebble {

class LinuxLoginItems {
public:
  LinuxLoginItems(std::string config_home, std::string executable);
  bool Read(std::string *status) const;
  bool SetEnabled(bool enabled, std::string *status) const;

private:
  bool Load(GKeyFile *entry, std::string *status, std::string *etag,
            bool *exists) const;
  bool Save(GKeyFile *entry, const std::string &etag, bool exists) const;
  std::string directory_;
  std::string path_;
  std::string executable_;
  std::string command_;
};

} // namespace pebble
#endif
