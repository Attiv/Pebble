#include "my_application.h"
#include "login_items.h"

#include <flutter_linux/flutter_linux.h>

#include <cstring>

#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char **dart_entrypoint_arguments;
  FlMethodChannel *window_channel;
  FlMethodChannel *login_items_channel;
  FlMethodChannel *mailto_channel;
  GList *pending_mailto_urls;
  FlEventChannel *network_channel;
  GNetworkMonitor *network_monitor;
  gulong network_changed_handler;
  GtkWindow *window;
  GtkStatusIcon *status_icon;
  GtkWidget *tray_menu;
  GtkWidget *tray_show_item;
  GtkWidget *tray_hide_item;
  GtkWidget *tray_quit_item;
  gboolean keep_running_in_background;
  gboolean tray_attention;
  gboolean startup_visibility_pending;
  gboolean startup_hidden;
  guint startup_visibility_timer;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

static void update_tray_attention(MyApplication *self);

static void login_items_method_call_cb(FlMethodChannel *, FlMethodCall *call, gpointer) {
  const gchar *method = fl_method_call_get_name(call);
  g_autoptr(FlMethodResponse) response = nullptr;
  if (g_strcmp0(method, "getLoginItemStatus") == 0 ||
      g_strcmp0(method, "setLoginItemEnabled") == 0) {
    g_autofree gchar *executable = g_file_read_link("/proc/self/exe", nullptr);
    std::string status;
    bool ok = false;
    if (executable != nullptr) {
      pebble::LinuxLoginItems settings(g_get_user_config_dir(), executable);
      if (g_strcmp0(method, "getLoginItemStatus") == 0) {
        ok = settings.Read(&status);
      } else {
        FlValue *enabled = fl_method_call_get_args(call);
        if (enabled != nullptr && fl_value_get_type(enabled) == FL_VALUE_TYPE_BOOL)
          ok = settings.SetEnabled(fl_value_get_bool(enabled), &status);
      }
    }
    if (ok) {
      g_autoptr(FlValue) value = fl_value_new_string(status.c_str());
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(value));
    } else {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "login_item_unavailable", "Refresh startup registration and retry", nullptr));
    }
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  fl_method_call_respond(call, response, nullptr);
}

static void mailto_method_call_cb(FlMethodChannel *, FlMethodCall *call,
                                  gpointer user_data) {
  MyApplication *self = MY_APPLICATION(user_data);
  const gchar *method = fl_method_call_get_name(call);
  g_autoptr(FlMethodResponse) response = nullptr;
  if (g_strcmp0(method, "takePendingMailtoUrls") == 0) {
    g_autoptr(FlValue) list = fl_value_new_list();
    for (GList *item = self->pending_mailto_urls; item != nullptr;
         item = item->next) {
      fl_value_append_take(
          list, fl_value_new_string(static_cast<const gchar *>(item->data)));
    }
    g_list_free_full(g_steal_pointer(&self->pending_mailto_urls), g_free);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(list));
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }
  fl_method_call_respond(call, response, nullptr);
}

static gboolean can_start_hidden_to_tray(MyApplication *self) {
  return self->status_icon != nullptr &&
         gtk_status_icon_is_embedded(self->status_icon);
}

static gboolean complete_startup_visibility(MyApplication *self, gboolean hidden) {
  if (!self->startup_visibility_pending) return TRUE;
  self->startup_visibility_pending = FALSE;
  if (self->startup_visibility_timer != 0) {
    g_source_remove(self->startup_visibility_timer);
    self->startup_visibility_timer = 0;
  }
  self->startup_hidden = hidden && can_start_hidden_to_tray(self);
  if (self->window != nullptr) {
    if (self->startup_hidden) gtk_widget_hide(GTK_WIDGET(self->window));
    else gtk_widget_show(GTK_WIDGET(self->window));
  }
  return !hidden || self->startup_hidden;
}

static gboolean startup_visibility_timeout_cb(gpointer user_data) {
  MyApplication *self = MY_APPLICATION(user_data);
  self->startup_visibility_timer = 0;
  complete_startup_visibility(self, FALSE);
  return G_SOURCE_REMOVE;
}

static void network_changed_cb(GNetworkMonitor *, gboolean available, gpointer user_data) {
  MyApplication *self = MY_APPLICATION(user_data);
  g_autoptr(FlValue) value = fl_value_new_bool(available);
  fl_event_channel_send(self->network_channel, value, nullptr, nullptr);
}

static FlMethodErrorResponse *network_cancel_cb(FlEventChannel *, FlValue *, gpointer user_data) {
  MyApplication *self = MY_APPLICATION(user_data);
  if (self->network_changed_handler != 0) {
    g_signal_handler_disconnect(self->network_monitor, self->network_changed_handler);
    self->network_changed_handler = 0;
  }
  return nullptr;
}

static FlMethodErrorResponse *network_listen_cb(FlEventChannel *, FlValue *, gpointer user_data) {
  MyApplication *self = MY_APPLICATION(user_data);
  network_cancel_cb(nullptr, nullptr, self);
  self->network_monitor = g_network_monitor_get_default();
  self->network_changed_handler = g_signal_connect(self->network_monitor, "network-changed",
    G_CALLBACK(network_changed_cb), self);
  network_changed_cb(self->network_monitor, g_network_monitor_get_network_available(self->network_monitor), self);
  return nullptr;
}

static void show_window_cb(GtkMenuItem *, gpointer user_data) {
  MyApplication *self = MY_APPLICATION(user_data);
  complete_startup_visibility(self, FALSE);
  self->startup_hidden = FALSE;
  self->tray_attention = FALSE;
  update_tray_attention(self);
  if (self->window != nullptr) {
    gtk_widget_show(GTK_WIDGET(self->window));
    gtk_window_present(self->window);
  }
}

static void hide_window_cb(GtkMenuItem *, gpointer user_data) {
  MyApplication *self = MY_APPLICATION(user_data);
  complete_startup_visibility(self, TRUE);
  self->startup_hidden = TRUE;
  if (self->window != nullptr)
    gtk_widget_hide(GTK_WIDGET(self->window));
}

static void quit_application_cb(GtkMenuItem *, gpointer user_data) {
  g_application_quit(G_APPLICATION(user_data));
}

static gboolean window_delete_cb(GtkWidget *, GdkEvent *, gpointer user_data) {
  MyApplication *self = MY_APPLICATION(user_data);
  if (!self->keep_running_in_background)
    return FALSE;
  hide_window_cb(nullptr, self);
  return TRUE;
}

static void tray_popup_cb(GtkStatusIcon *, guint, guint, gpointer user_data) {
  MyApplication *self = MY_APPLICATION(user_data);
  if (self->tray_menu != nullptr) {
    gtk_menu_popup_at_pointer(GTK_MENU(self->tray_menu), nullptr);
  }
}

static void setup_tray(MyApplication *self) {
  if (self->status_icon != nullptr)
    return;
  self->status_icon = gtk_status_icon_new_from_icon_name("mail-unread");
  gtk_status_icon_set_visible(self->status_icon, TRUE);
  gtk_status_icon_set_tooltip_text(self->status_icon, "Pebble");
  g_signal_connect(self->status_icon, "activate", G_CALLBACK(show_window_cb),
                   self);
  g_signal_connect(self->status_icon, "popup-menu", G_CALLBACK(tray_popup_cb),
                   self);
  self->tray_menu = gtk_menu_new();
  self->tray_show_item = gtk_menu_item_new_with_label("Show Window");
  self->tray_hide_item = gtk_menu_item_new_with_label("Hide Window");
  self->tray_quit_item = gtk_menu_item_new_with_label("Quit Pebble");
  gtk_menu_shell_append(GTK_MENU_SHELL(self->tray_menu), self->tray_show_item);
  gtk_menu_shell_append(GTK_MENU_SHELL(self->tray_menu), self->tray_hide_item);
  gtk_menu_shell_append(GTK_MENU_SHELL(self->tray_menu),
                        gtk_separator_menu_item_new());
  gtk_menu_shell_append(GTK_MENU_SHELL(self->tray_menu), self->tray_quit_item);
  g_signal_connect(self->tray_show_item, "activate", G_CALLBACK(show_window_cb),
                   self);
  g_signal_connect(self->tray_hide_item, "activate", G_CALLBACK(hide_window_cb),
                   self);
  g_signal_connect(self->tray_quit_item, "activate",
                   G_CALLBACK(quit_application_cb), self);
  gtk_widget_show_all(self->tray_menu);
}

static void update_tray_attention(MyApplication *self) {
  if (self->status_icon == nullptr)
    return;
  gtk_status_icon_set_tooltip_text(
      self->status_icon, self->tray_attention ? "Pebble - New mail" : "Pebble");
  gtk_status_icon_set_from_icon_name(
      self->status_icon, self->tray_attention ? "mail-unread" : "mail-read");
}

static void window_active_changed_cb(GObject *, GParamSpec *,
                                     gpointer user_data) {
  MyApplication *self = MY_APPLICATION(user_data);
  if (self->window != nullptr && gtk_window_is_active(self->window)) {
    self->tray_attention = FALSE;
    update_tray_attention(self);
  }
}

static FlValue *window_geometry_value(MyApplication *self) {
  gint x = 0, y = 0, width = 0, height = 0;
  gboolean maximized = FALSE;
  if (self->window != nullptr) {
    gtk_window_get_position(self->window, &x, &y);
    gtk_window_get_size(self->window, &width, &height);
    maximized = gtk_window_is_maximized(self->window);
  }
  FlValue *value = fl_value_new_map();
  fl_value_set_string_take(value, "x", fl_value_new_int(x));
  fl_value_set_string_take(value, "y", fl_value_new_int(y));
  fl_value_set_string_take(value, "width", fl_value_new_int(width));
  fl_value_set_string_take(value, "height", fl_value_new_int(height));
  fl_value_set_string_take(value, "maximized", fl_value_new_bool(maximized));
  return value;
}

static FlValue *window_displays_value() {
  FlValue *list = fl_value_new_list();
  GdkDisplay *display = gdk_display_get_default();
  if (display != nullptr) {
    const gint count = gdk_display_get_n_monitors(display);
    for (gint i = 0; i < count; i++) {
      GdkMonitor *monitor = gdk_display_get_monitor(display, i);
      if (monitor == nullptr) continue;
      GdkRectangle geometry;
      gdk_monitor_get_geometry(monitor, &geometry);
      FlValue *entry = fl_value_new_map();
      fl_value_set_string_take(entry, "x", fl_value_new_int(geometry.x));
      fl_value_set_string_take(entry, "y", fl_value_new_int(geometry.y));
      fl_value_set_string_take(entry, "width",
                               fl_value_new_int(geometry.width));
      fl_value_set_string_take(entry, "height",
                               fl_value_new_int(geometry.height));
      fl_value_set_string_take(entry, "maximized", fl_value_new_bool(FALSE));
      fl_value_append_take(list, entry);
    }
  }
  return list;
}

static gboolean window_configure_cb(GtkWidget *, GdkEventConfigure *,
                                    gpointer user_data) {
  MyApplication *self = MY_APPLICATION(user_data);
  if (self->window_channel != nullptr) {
    g_autoptr(FlValue) geometry = window_geometry_value(self);
    fl_method_channel_invoke_method(self->window_channel,
                                    "windowGeometryChanged", geometry,
                                    nullptr, nullptr, nullptr);
  }
  return FALSE;
}

static void window_method_call_cb(FlMethodChannel *, FlMethodCall *call,
                                  gpointer user_data) {
  MyApplication *self = MY_APPLICATION(user_data);
  g_autoptr(FlMethodResponse) response = nullptr;
  const gchar *method = fl_method_call_get_name(call);
  FlValue *args = fl_method_call_get_args(call);
  if (g_strcmp0(method, "canStartHiddenToTray") == 0) {
    g_autoptr(FlValue) result = fl_value_new_bool(can_start_hidden_to_tray(self));
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(result));
  } else if (g_strcmp0(method, "completeStartupVisibility") == 0) {
    if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_BOOL) {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "window_invalid_state", "Startup visibility is invalid", nullptr));
    } else {
      g_autoptr(FlValue) result = fl_value_new_bool(
          complete_startup_visibility(self, fl_value_get_bool(args)));
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(result));
    }
  } else if (g_strcmp0(method, "setKeepRunningInBackground") == 0) {
    if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_BOOL) {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "tray_invalid_state", "Background setting is invalid", nullptr));
    } else {
      const gboolean enabled = fl_value_get_bool(args);
      if (enabled && (self->status_icon == nullptr ||
                      !gtk_status_icon_is_embedded(self->status_icon))) {
        response = FL_METHOD_RESPONSE(fl_method_error_response_new(
            "tray_unavailable", "System tray is unavailable", nullptr));
      } else {
        self->keep_running_in_background = enabled;
        if (!self->keep_running_in_background && !self->startup_visibility_pending &&
            self->window != nullptr) {
          show_window_cb(nullptr, self);
        }
        g_autoptr(FlValue) result = fl_value_new_bool(TRUE);
        response = FL_METHOD_RESPONSE(fl_method_success_response_new(result));
      }
    }
  } else if (g_strcmp0(method, "setTrayMenuLabels") == 0) {
    if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "tray_invalid_labels", "Tray labels are invalid", nullptr));
    } else {
      FlValue *show = fl_value_lookup_string(args, "show");
      FlValue *hide = fl_value_lookup_string(args, "hide");
      FlValue *quit = fl_value_lookup_string(args, "quit");
      if (show == nullptr || hide == nullptr || quit == nullptr ||
          fl_value_get_type(show) != FL_VALUE_TYPE_STRING ||
          fl_value_get_type(hide) != FL_VALUE_TYPE_STRING ||
          fl_value_get_type(quit) != FL_VALUE_TYPE_STRING ||
          strlen(fl_value_get_string(show)) == 0 ||
          strlen(fl_value_get_string(show)) > 256 ||
          strlen(fl_value_get_string(hide)) == 0 ||
          strlen(fl_value_get_string(hide)) > 256 ||
          strlen(fl_value_get_string(quit)) == 0 ||
          strlen(fl_value_get_string(quit)) > 256) {
        response = FL_METHOD_RESPONSE(fl_method_error_response_new(
            "tray_invalid_labels", "Tray labels are invalid", nullptr));
      } else {
        if (self->tray_show_item != nullptr) {
          gtk_menu_item_set_label(GTK_MENU_ITEM(self->tray_show_item),
                                  fl_value_get_string(show));
          gtk_menu_item_set_label(GTK_MENU_ITEM(self->tray_hide_item),
                                  fl_value_get_string(hide));
          gtk_menu_item_set_label(GTK_MENU_ITEM(self->tray_quit_item),
                                  fl_value_get_string(quit));
        }
        response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
      }
    }
  } else if (g_strcmp0(method, "setTrayAttention") == 0) {
    if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_BOOL) {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "tray_invalid_state", "Tray attention is invalid", nullptr));
    } else {
      self->tray_attention =
          fl_value_get_bool(args) &&
          (self->window == nullptr || !gtk_window_is_active(self->window));
      update_tray_attention(self);
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
    }
  } else if (g_strcmp0(method, "getWindowGeometry") == 0) {
    g_autoptr(FlValue) result = window_geometry_value(self);
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(result));
  } else if (g_strcmp0(method, "getWindowDisplays") == 0) {
    g_autoptr(FlValue) result = window_displays_value();
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(result));
  } else if (g_strcmp0(method, "setWindowGeometry") == 0) {
    FlValue *x = nullptr;
    FlValue *y = nullptr;
    FlValue *width = nullptr;
    FlValue *height = nullptr;
    FlValue *maximized = nullptr;
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      x = fl_value_lookup_string(args, "x");
      y = fl_value_lookup_string(args, "y");
      width = fl_value_lookup_string(args, "width");
      height = fl_value_lookup_string(args, "height");
      maximized = fl_value_lookup_string(args, "maximized");
    }
    const auto is_int = [](FlValue *value) {
      return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_INT;
    };
    if (!is_int(x) || !is_int(y) || !is_int(width) || !is_int(height) ||
        fl_value_get_int(width) < 200 || fl_value_get_int(height) < 120 ||
        self->window == nullptr) {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "window_invalid_geometry", "Window geometry is invalid", nullptr));
    } else {
      if (gtk_window_is_maximized(self->window)) {
        gtk_window_unmaximize(self->window);
      }
      gtk_window_move(self->window, static_cast<gint>(fl_value_get_int(x)),
                      static_cast<gint>(fl_value_get_int(y)));
      gtk_window_resize(self->window,
                        static_cast<gint>(fl_value_get_int(width)),
                        static_cast<gint>(fl_value_get_int(height)));
      if (maximized != nullptr &&
          fl_value_get_type(maximized) == FL_VALUE_TYPE_BOOL &&
          fl_value_get_bool(maximized)) {
        gtk_window_maximize(self->window);
      }
      g_autoptr(FlValue) result = fl_value_new_bool(TRUE);
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(result));
    }
  } else if (g_strcmp0(method, "syncTitlebarTheme") != 0) {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  } else {
    const gchar *theme =
        args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_STRING
            ? fl_value_get_string(args)
            : nullptr;
    if (theme == nullptr ||
        (g_strcmp0(theme, "dark") != 0 && g_strcmp0(theme, "light") != 0)) {
      response = FL_METHOD_RESPONSE(fl_method_error_response_new(
          "window_invalid_theme", "Window appearance is unavailable", nullptr));
    } else {
      GtkSettings *settings = gtk_settings_get_default();
      g_object_set(settings, "gtk-application-prefer-dark-theme",
                   g_strcmp0(theme, "dark") == 0, nullptr);
      response = FL_METHOD_RESPONSE(fl_method_success_response_new(nullptr));
    }
  }
  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(call, response, &error)) {
    g_warning("Failed to send window response: %s", error->message);
  }
}

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication *self, FlView *view) {
  if (!self->startup_visibility_pending && !self->startup_hidden)
    gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
}

// Implements GApplication::activate.
static void my_application_activate(GApplication *application) {
  MyApplication *self = MY_APPLICATION(application);

  GtkWindow *window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  self->window = window;
  g_signal_connect(window, "delete-event", G_CALLBACK(window_delete_cb), self);
  g_signal_connect(window, "notify::is-active",
                   G_CALLBACK(window_active_changed_cb), self);
  g_signal_connect(window, "configure-event",
                   G_CALLBACK(window_configure_cb), self);
  gtk_window_set_default_size(window, 1280, 720);

  // If you want to use a header bar, uncomment the following lines.
  // Header bars are commonly used in GNOME based desktop environments and
  // allow additional widgets to be added to the title bar.
  // See https://docs.gtk.org/gtk3/class.HeaderBar.html
  // GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
  // gtk_widget_show(GTK_WIDGET(header_bar));
  // gtk_header_bar_set_show_close_button(header_bar, TRUE);
  // gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));

  gtk_window_set_title(window, "pebble");

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView *view = fl_view_new(project);
  GdkRGBA background_color;
  // Background defaults to black, override it here if necessary, e.g. #00000000
  // for transparent.
  gdk_rgba_parse(&background_color, "#000000");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Startup preference delivery owns visibility; rendering alone cannot reveal a hidden launch.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));
  setup_tray(self);
  if (self->login_items_channel == nullptr) {
    g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
    self->login_items_channel = fl_method_channel_new(
        fl_engine_get_binary_messenger(fl_view_get_engine(view)),
        "com.vitta.pebble/login-items", FL_METHOD_CODEC(codec));
    fl_method_channel_set_method_call_handler(self->login_items_channel,
        login_items_method_call_cb, nullptr, nullptr);
  }
  if (self->mailto_channel == nullptr) {
    g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
    self->mailto_channel = fl_method_channel_new(
        fl_engine_get_binary_messenger(fl_view_get_engine(view)),
        "com.vitta.pebble/mailto", FL_METHOD_CODEC(codec));
    fl_method_channel_set_method_call_handler(self->mailto_channel,
        mailto_method_call_cb, self, nullptr);
  }
  self->startup_visibility_timer = g_timeout_add_seconds(
      5, startup_visibility_timeout_cb, self);

  if (self->window_channel == nullptr) {
    g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
    self->window_channel = fl_method_channel_new(
        fl_engine_get_binary_messenger(fl_view_get_engine(view)),
        "com.vitta.pebble/window", FL_METHOD_CODEC(codec));
    fl_method_channel_set_method_call_handler(
        self->window_channel, window_method_call_cb, self, nullptr);
  }
  if (self->network_channel == nullptr) {
    g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
    self->network_channel = fl_event_channel_new(
      fl_engine_get_binary_messenger(fl_view_get_engine(view)), "com.vitta.pebble/network", FL_METHOD_CODEC(codec));
    fl_event_channel_set_stream_handlers(self->network_channel, network_listen_cb, network_cancel_cb, self, nullptr);
  }

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Implements GApplication::command_line. With
// G_APPLICATION_HANDLES_COMMAND_LINE the primary instance receives a
// warm launch here instead of a second process starting: the existing
// window is presented and any mailto URL is queued for the Dart
// intake, which owns parsing and the session-only pending list.
static int my_application_command_line(GApplication *application,
                                       GApplicationCommandLine *command_line) {
  MyApplication *self = MY_APPLICATION(application);
  gchar **arguments =
      g_application_command_line_get_arguments(command_line, nullptr);
  const gchar *mailto = nullptr;
  for (gint i = 1; arguments != nullptr && arguments[i] != nullptr; ++i) {
    if (g_ascii_strncasecmp(arguments[i], "mailto:", 7) == 0) {
      mailto = arguments[i];
      break;
    }
  }
  if (self->window == nullptr) {
    if (arguments != nullptr) {
      self->dart_entrypoint_arguments = g_strdupv(arguments + 1);
    }
    g_application_activate(application);
  } else {
    if (mailto != nullptr && strlen(mailto) <= 64 * 1024 &&
        g_list_length(self->pending_mailto_urls) < 16) {
      gboolean duplicate = FALSE;
      for (GList *item = self->pending_mailto_urls; item != nullptr;
           item = item->next) {
        if (g_strcmp0(static_cast<const gchar *>(item->data), mailto) == 0) {
          duplicate = TRUE;
          break;
        }
      }
      if (!duplicate) {
        self->pending_mailto_urls =
            g_list_append(self->pending_mailto_urls, g_strdup(mailto));
        if (self->mailto_channel != nullptr) {
          fl_method_channel_invoke_method(self->mailto_channel,
                                          "pendingMailto", nullptr, nullptr,
                                          nullptr, nullptr);
        }
      }
    }
    gtk_window_present(self->window);
  }
  g_strfreev(arguments);
  return 0;
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication *application,
                                                  gchar ***arguments,
                                                  int *exit_status) {
  MyApplication *self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

// Implements GApplication::startup.
static void my_application_startup(GApplication *application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application startup.

  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication *application) {
  // MyApplication* self = MY_APPLICATION(object);

  // Perform any actions required at application shutdown.

  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject *object) {
  MyApplication *self = MY_APPLICATION(object);
  if (self->startup_visibility_timer != 0) {
    g_source_remove(self->startup_visibility_timer);
    self->startup_visibility_timer = 0;
  }
  network_cancel_cb(nullptr, nullptr, self);
  g_clear_object(&self->network_channel);
  if (self->tray_menu != nullptr) {
    gtk_widget_destroy(self->tray_menu);
    self->tray_menu = nullptr;
  }
  if (self->status_icon != nullptr) {
    g_object_unref(self->status_icon);
    self->status_icon = nullptr;
  }
  g_clear_object(&self->window_channel);
  g_clear_object(&self->login_items_channel);
  g_clear_object(&self->mailto_channel);
  g_list_free_full(g_steal_pointer(&self->pending_mailto_urls), g_free);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass *klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->command_line = my_application_command_line;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication *self) {
  self->window_channel = nullptr;
  self->login_items_channel = nullptr;
  self->mailto_channel = nullptr;
  self->pending_mailto_urls = nullptr;
  self->network_channel = nullptr;
  self->network_monitor = nullptr;
  self->network_changed_handler = 0;
  self->window = nullptr;
  self->status_icon = nullptr;
  self->tray_menu = nullptr;
  self->tray_show_item = nullptr;
  self->tray_hide_item = nullptr;
  self->tray_quit_item = nullptr;
  self->keep_running_in_background = FALSE;
  self->tray_attention = FALSE;
  self->startup_visibility_pending = TRUE;
  self->startup_hidden = FALSE;
  self->startup_visibility_timer = 0;
}

MyApplication *my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_HANDLES_COMMAND_LINE, nullptr));
}
