#include "rdp_launcher_plugin.h"

#include <gio/gio.h>
#include <glib.h>
#include <glib/gstdio.h>

#include <string>
#include <vector>

#include "async_method_call.h"
#include "process_utils.h"

namespace {

bool binary_in_path(const gchar* name) {
  g_autofree gchar* path = g_find_program_in_path(name);
  return path != nullptr;
}

bool scheme_handler_exists(const gchar* scheme) {
  g_autofree gchar* key =
      g_strdup_printf("x-scheme-handler/%s", scheme);
  gchar* out = nullptr;
  gchar* err = nullptr;
  gint exit_code = 0;
  const gboolean ran =
      run_program({"xdg-mime", "query", "default", key}, &out, &err,
                  &exit_code);
  const bool found = ran && exit_code == 0 && out && *out;
  g_free(out);
  g_free(err);
  return found;
}

bool rdp_client_available() {
  return binary_in_path("xdg-open") &&
         (scheme_handler_exists("rdp") || scheme_handler_exists("ms-rd-web"));
}

bool run_quiet(const std::vector<std::string>& args) {
  gchar* out = nullptr;
  gchar* err = nullptr;
  gint exit_code = -1;
  const gboolean ran = run_program(args, &out, &err, &exit_code);
  g_free(out);
  g_free(err);
  return ran && exit_code == 0;
}

// Registers a FreeRDP based handler for rdp:// URIs. Used when a package
// manager installed xfreerdp but no desktop scheme handler was registered.
//
// Debian/Ubuntu ship the FreeRDP 3 client as `xfreerdp3`, while older releases
// and other distributions use `xfreerdp`. Only checking the old name made this
// fallback fail on a system that did have FreeRDP installed.
bool register_freerdp_handler() {
  const gchar* client = nullptr;
  if (binary_in_path("xfreerdp3")) {
    client = "xfreerdp3";
  } else if (binary_in_path("xfreerdp")) {
    client = "xfreerdp";
  }

  const gchar* home = g_get_home_dir();
  if (!home || client == nullptr) return false;

  g_autofree gchar* app_dir = g_build_filename(
      home, ".local", "share", "applications", nullptr);
  if (g_mkdir_with_parents(app_dir, 0755) != 0) return false;

  g_autofree gchar* handler_dir = g_build_filename(
      home, ".local", "share", "medlink-connect", nullptr);
  if (g_mkdir_with_parents(handler_dir, 0755) != 0) return false;

  g_autofree gchar* script =
      g_build_filename(handler_dir, "rdp-handler.sh", nullptr);
  const std::string script_contents =
      "#!/bin/sh\n"
      "urldecode() {\n"
      "  awk -v s=\"$1\" 'BEGIN {\n"
      "    hex = \"0123456789ABCDEF\"\n"
      "    for (i = 1; i <= length(s); i++) {\n"
      "      c = substr(s, i, 1)\n"
      "      if (c == \"%\" && i + 2 <= length(s)) {\n"
      "        h1 = index(hex, toupper(substr(s, i + 1, 1)))\n"
      "        h2 = index(hex, toupper(substr(s, i + 2, 1)))\n"
      "        if (h1 > 0 && h2 > 0) {\n"
      "          code = (h1 - 1) * 16 + (h2 - 1)\n"
      "          if (code >= 32 && code != 127) printf \"%c\", code\n"
      "          i += 2\n"
      "          continue\n"
      "        }\n"
      "      }\n"
      "      printf \"%s\", c\n"
      "    }\n"
      "  }'\n"
      "}\n"
      "uri=\"$1\"\n"
      "case \"$uri\" in\n"
      "  rdp://*) rest=\"${uri#rdp://}\" ;;\n"
      "  ms-rd-web://*) rest=\"${uri#ms-rd-web://}\" ;;\n"
      "  *) rest=\"$uri\" ;;\n"
      "esac\n"
      "rest=\"${rest%/}\"\n"
      "authority=\"${rest%%/*}\"\n"
      "case \"$authority\" in\n"
      "  *@*) userinfo=\"${authority%@*}\"; hostport=\"${authority##*@}\" ;;\n"
      "  *) userinfo=\"\"; hostport=\"$authority\" ;;\n"
      "esac\n"
      "host=\"$(urldecode \"${hostport%%:*}\")\"\n"
      "port=\"${hostport##*:}\"\n"
      "[ \"$port\" = \"${hostport%%:*}\" ] && port=3389\n"
      "userinfo=\"$(urldecode \"$userinfo\")\"\n"
      "domain=\"\"\n"
      "user=\"$userinfo\"\n"
      "case \"$userinfo\" in\n"
      "  *\\\\*) domain=\"${userinfo%%\\\\*}\"; user=\"${userinfo#*\\\\}\" ;;\n"
      "esac\n"
      "set -- /v:\"$host:$port\" /cert:tofu\n"
      "[ -n \"$user\" ] && set -- \"$@\" /u:\"$user\"\n"
      "[ -n \"$domain\" ] && set -- \"$@\" /d:\"$domain\"\n"
      "exec " +
      std::string(client) +
      " \"$@\"\n";
  if (!g_file_set_contents(script, script_contents.c_str(), -1, nullptr)) {
    return false;
  }
  g_chmod(script, 0755);

  g_autofree gchar* desktop =
      g_build_filename(app_dir, "medlink-connect-freerdp.desktop", nullptr);
  g_autofree gchar* desktop_contents = g_strdup_printf(
      "[Desktop Entry]\n"
      "Type=Application\n"
      "Name=FreeRDP (MedLink Connect)\n"
      "Exec=\"%s\" %%u\n"
      "MimeType=x-scheme-handler/rdp;\n"
      "NoDisplay=true\n",
      script);
  if (!g_file_set_contents(desktop, desktop_contents, -1, nullptr)) {
    return false;
  }

  run_quiet({"update-desktop-database", app_dir});
  const gboolean ok = run_quiet({"xdg-mime", "default",
                                 "medlink-connect-freerdp.desktop",
                                 "x-scheme-handler/rdp"});
  return ok && scheme_handler_exists("rdp");
}

// Installs an RDP client through the available package manager. Returns true
// when a usable rdp:// handler exists afterwards.
bool install_rdp_client() {
  std::vector<std::string> install;
  if (binary_in_path("apt-get")) {
    install = {"env", "DEBIAN_FRONTEND=noninteractive", "apt-get", "install",
               "-y", "remmina", "remmina-plugin-rdp"};
  } else if (binary_in_path("dnf")) {
    install = {"dnf", "install", "-y", "remmina", "remmina-plugins-rdp"};
  } else if (binary_in_path("yum")) {
    install = {"yum", "install", "-y", "remmina"};
  } else if (binary_in_path("zypper")) {
    install = {"zypper", "--non-interactive", "install", "remmina",
               "remmina-plugin-rdp"};
  } else if (binary_in_path("pacman")) {
    install = {"pacman", "-S", "--noconfirm", "--needed", "remmina", "freerdp"};
  } else {
    return false;
  }

  gchar* out = nullptr;
  gchar* err = nullptr;
  gint exit_code = -1;
  run_privileged_timeout(install, 300, &out, &err, &exit_code);
  g_free(out);
  g_free(err);

  // Some package managers install Remmina without making it the default
  // rdp:// handler, so register it explicitly for the current user.
  if (binary_in_path("remmina")) {
    run_quiet(
        {"xdg-mime", "default", "remmina.desktop", "x-scheme-handler/rdp"});
  }

  if (rdp_client_available()) return true;
  return register_freerdp_handler() || rdp_client_available();
}

bool has_control_chars(const gchar* value) {
  if (!value) return false;
  for (const guchar* p = reinterpret_cast<const guchar*>(value); *p; ++p) {
    if (*p < 0x20 || *p == 0x7f) return true;
  }
  return false;
}

FlMethodResponse* error_response(const gchar* code, const std::string& message) {
  return FL_METHOD_RESPONSE(
      fl_method_error_response_new(code, message.c_str(), nullptr));
}

FlMethodResponse* handle_pre_launch() {
  if (!binary_in_path("xdg-open")) {
    return error_response("xdg_open_faltante",
                          "xdg-open no está disponible en el sistema.");
  }
  if (scheme_handler_exists("rdp") ||
      scheme_handler_exists("ms-rd-web")) {
    return FL_METHOD_RESPONSE(
        fl_method_success_response_new(fl_value_new_bool(TRUE)));
  }
  return error_response("sin_manejador_rdp",
                        "No se encontró un manejador para rdp:// ni "
                        "ms-rd-web://.");
}

FlMethodResponse* handle_launch_rdp(FlValue* args) {
  if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    return error_response("argumento_invalido",
                          "Se requiere un mapa de argumentos.");
  }

  FlValue* host_val = fl_value_lookup_string(args, "host");
  FlValue* port_val = fl_value_lookup_string(args, "port");
  FlValue* user_val = fl_value_lookup_string(args, "username");
  FlValue* dom_val = fl_value_lookup_string(args, "domain");
  FlValue* web_val = fl_value_lookup_string(args, "useWebFeed");

  if (!host_val || fl_value_get_type(host_val) != FL_VALUE_TYPE_STRING ||
      has_control_chars(fl_value_get_string(host_val))) {
    return error_response("argumento_invalido",
                          "Falta el parámetro 'host' o es inválido.");
  }

  const gchar* host = fl_value_get_string(host_val);
  if (!host || !*host) {
    return error_response("argumento_invalido", "El host no puede estar vacío.");
  }

  gint port = 3389;
  if (port_val && fl_value_get_type(port_val) == FL_VALUE_TYPE_INT) {
    port = fl_value_get_int(port_val);
  }
  if (port <= 0 || port > 65535) {
    return error_response("argumento_invalido", "Puerto RDP inválido.");
  }

  const gchar* username =
      (user_val && fl_value_get_type(user_val) == FL_VALUE_TYPE_STRING)
          ? fl_value_get_string(user_val)
          : nullptr;
  const gchar* domain =
      (dom_val && fl_value_get_type(dom_val) == FL_VALUE_TYPE_STRING)
          ? fl_value_get_string(dom_val)
          : nullptr;
  if (has_control_chars(username) || has_control_chars(domain)) {
    return error_response("argumento_invalido",
                          "Usuario o dominio contienen caracteres inválidos.");
  }

  gboolean use_web = FALSE;
  if (web_val && fl_value_get_type(web_val) == FL_VALUE_TYPE_BOOL) {
    use_web = fl_value_get_bool(web_val);
  }
  if (!use_web && !scheme_handler_exists("rdp") &&
      scheme_handler_exists("ms-rd-web")) {
    use_web = TRUE;
  } else if (use_web && !scheme_handler_exists("ms-rd-web") &&
             scheme_handler_exists("rdp")) {
    use_web = FALSE;
  }

  g_autofree gchar* encoded_host =
      g_uri_escape_string(host, nullptr, FALSE);
  g_autoptr(GString) uri = g_string_new(use_web ? "ms-rd-web://" : "rdp://");

  if (!use_web) {
    g_autoptr(GString) authority = g_string_new("");
    if (domain && *domain) {
      g_string_append(authority, domain);
      g_string_append_c(authority, '\\');
    }
    if (username && *username) {
      g_string_append(authority, username);
    }
    if (authority->len > 0) {
      g_autofree gchar* encoded_auth =
          g_uri_escape_string(authority->str, nullptr, FALSE);
      g_string_append(uri, encoded_auth ? encoded_auth : authority->str);
      g_string_append_c(uri, '@');
    }
    g_string_append_printf(uri, "%s:%d", encoded_host, port);
  } else {
    g_string_append(uri, encoded_host);
  }

  g_autofree gchar* out = nullptr;
  g_autofree gchar* err = nullptr;
  gint exit_code = 0;
  const gboolean ran =
      run_program({"xdg-open", uri->str}, &out, &err, &exit_code);
  if (!ran || exit_code != 0) {
    const std::string detail = err && *err ? err : "desconocido";
    return error_response("lanzamiento_fallido",
                          "No se pudo lanzar el cliente RDP: " + detail);
  }

  g_autofree gchar* ok_msg = g_strdup_printf(
      "Conexión RDP lanzada a %s:%d correctamente.", host, port);
  return FL_METHOD_RESPONSE(
      fl_method_success_response_new(fl_value_new_string(ok_msg)));
}

FlMethodResponse* handle_is_rdp_client_available() {
  return FL_METHOD_RESPONSE(fl_method_success_response_new(
      fl_value_new_bool(rdp_client_available() ? TRUE : FALSE)));
}

void ensure_client_thread(GTask* task, gpointer source, gpointer task_data,
                          GCancellable* cancellable) {
  (void)source;
  (void)task_data;
  (void)cancellable;
  const bool installed = rdp_client_available() || install_rdp_client();
  g_task_return_boolean(task, installed ? TRUE : FALSE);
}

void ensure_client_finished(GObject* source, GAsyncResult* result,
                            gpointer user_data) {
  (void)source;
  auto* method_call = FL_METHOD_CALL(user_data);
  const gboolean installed = g_task_propagate_boolean(G_TASK(result), nullptr);
  FlMethodResponse* response = FL_METHOD_RESPONSE(
      fl_method_success_response_new(fl_value_new_bool(installed)));
  fl_method_call_respond(method_call, response, nullptr);
  g_object_unref(response);
  g_object_unref(method_call);
}

void method_call_handler(FlMethodChannel* channel,
                         FlMethodCall* method_call,
                         gpointer user_data) {
  (void)channel;
  (void)user_data;

  const gchar* method = fl_method_call_get_name(method_call);
  FlValue* args = fl_method_call_get_args(method_call);

  if (g_strcmp0(method, "ensureRdpClientInstalled") == 0) {
    // Package installation can block for minutes, so run it off the platform
    // thread and reply through the task callback instead of spawning
    // synchronously here.
    g_object_ref(method_call);
    GTask* task =
        g_task_new(nullptr, nullptr, ensure_client_finished, method_call);
    g_task_run_in_thread(task, ensure_client_thread);
    g_object_unref(task);
    return;
  }

  if (g_strcmp0(method, "preLaunch") == 0) {
    respond_async(method_call, [] { return handle_pre_launch(); });
    return;
  }
  if (g_strcmp0(method, "isRdpClientAvailable") == 0) {
    respond_async(method_call, [] { return handle_is_rdp_client_available(); });
    return;
  }
  if (g_strcmp0(method, "launchRdp") == 0) {
    std::string host;
    gint port = 3389;
    std::string username;
    std::string domain;
    gboolean use_web = FALSE;
    const bool valid_map =
        args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP;
    if (valid_map) {
      FlValue* host_val = fl_value_lookup_string(args, "host");
      FlValue* port_val = fl_value_lookup_string(args, "port");
      FlValue* user_val = fl_value_lookup_string(args, "username");
      FlValue* dom_val = fl_value_lookup_string(args, "domain");
      FlValue* web_val = fl_value_lookup_string(args, "useWebFeed");
      if (host_val && fl_value_get_type(host_val) == FL_VALUE_TYPE_STRING) {
        host = fl_value_get_string(host_val);
      }
      if (port_val && fl_value_get_type(port_val) == FL_VALUE_TYPE_INT) {
        port = fl_value_get_int(port_val);
      }
      if (user_val && fl_value_get_type(user_val) == FL_VALUE_TYPE_STRING) {
        username = fl_value_get_string(user_val);
      }
      if (dom_val && fl_value_get_type(dom_val) == FL_VALUE_TYPE_STRING) {
        domain = fl_value_get_string(dom_val);
      }
      if (web_val && fl_value_get_type(web_val) == FL_VALUE_TYPE_BOOL) {
        use_web = fl_value_get_bool(web_val);
      }
    }
    respond_async(method_call,
                  [valid_map, host, port, username, domain, use_web] {
                    if (!valid_map) {
                      return error_response(
                          "argumento_invalido",
                          "Se requiere un mapa de argumentos.");
                    }
                    g_autoptr(FlValue) owned = fl_value_new_map();
                    fl_value_set_string_take(owned, "host",
                                             fl_value_new_string(host.c_str()));
                    fl_value_set_string_take(owned, "port",
                                             fl_value_new_int(port));
                    if (!username.empty()) {
                      fl_value_set_string_take(
                          owned, "username",
                          fl_value_new_string(username.c_str()));
                    }
                    if (!domain.empty()) {
                      fl_value_set_string_take(
                          owned, "domain", fl_value_new_string(domain.c_str()));
                    }
                    fl_value_set_string_take(owned, "useWebFeed",
                                             fl_value_new_bool(use_web));
                    return handle_launch_rdp(owned);
                  });
    return;
  }

  fl_method_call_respond(
      method_call,
      FL_METHOD_RESPONSE(fl_method_not_implemented_response_new()), nullptr);
}

}  // namespace

void rdp_launcher_plugin_register_with_registrar(
    FlPluginRegistrar* registrar) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) channel = fl_method_channel_new(
      fl_plugin_registrar_get_messenger(registrar),
      "com.medlinkconnect/rdp_launcher", FL_METHOD_CODEC(codec));

  fl_method_channel_set_method_call_handler(channel, method_call_handler,
                                            nullptr, nullptr);
}
