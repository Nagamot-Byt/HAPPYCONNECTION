#include "process_utils.h"

#include <sys/wait.h>
#include <unistd.h>

#include <vector>

namespace {

gboolean spawn_argv(const std::vector<std::string>& args,
                    gchar** stdout_out,
                    gchar** stderr_out,
                    gint* exit_code) {
  if (args.empty()) {
    if (stdout_out) *stdout_out = nullptr;
    if (stderr_out) *stderr_out = g_strdup("No se especificó ningún programa.");
    if (exit_code) *exit_code = -1;
    return FALSE;
  }

  std::vector<gchar*> argv;
  argv.reserve(args.size() + 1);
  for (const auto& arg : args) {
    argv.push_back(const_cast<gchar*>(arg.c_str()));
  }
  argv.push_back(nullptr);

  gint wait_status = 0;
  g_autoptr(GError) error = nullptr;
  const gboolean ok = g_spawn_sync(
      nullptr, argv.data(), nullptr, G_SPAWN_SEARCH_PATH, nullptr, nullptr,
      stdout_out, stderr_out, &wait_status, &error);

  if (!ok) {
    if (stdout_out) *stdout_out = nullptr;
    if (stderr_out) *stderr_out = g_strdup(error ? error->message
                                                 : "No se pudo ejecutar el programa.");
    if (exit_code) *exit_code = -1;
    return FALSE;
  }

  if (exit_code) {
    if (WIFEXITED(wait_status)) {
      *exit_code = WEXITSTATUS(wait_status);
    } else if (WIFSIGNALED(wait_status)) {
      *exit_code = 128 + WTERMSIG(wait_status);
    } else {
      *exit_code = -1;
    }
  }
  return TRUE;
}

void clear_outputs(gchar** stdout_out, gchar** stderr_out) {
  if (stdout_out) {
    g_free(*stdout_out);
    *stdout_out = nullptr;
  }
  if (stderr_out) {
    g_free(*stderr_out);
    *stderr_out = nullptr;
  }
}

}  // namespace

gboolean run_program(const std::vector<std::string>& args,
                     gchar** stdout_out,
                     gchar** stderr_out,
                     gint* exit_code) {
  return spawn_argv(args, stdout_out, stderr_out, exit_code);
}

bool sudo_needs_fallback(gboolean ran, const gchar* error_output,
                         gint exit_code) {
  if (!ran) return true;
  if (exit_code == 0) return false;

  const std::string error = error_output ? error_output : "";
  return error.find("password is required") != std::string::npos ||
         error.find("no tty present") != std::string::npos ||
         error.find("a terminal is required") != std::string::npos ||
         error.find("not in the sudoers") != std::string::npos ||
         error.find("is not in the sudoers file") != std::string::npos;
}

gboolean run_privileged(const std::vector<std::string>& args,
                        gchar** stdout_out,
                        gchar** stderr_out,
                        gint* exit_code) {
  if (process_is_root()) {
    return spawn_argv(args, stdout_out, stderr_out, exit_code);
  }

  std::vector<std::string> sudo_args{"sudo", "-n"};
  sudo_args.insert(sudo_args.end(), args.begin(), args.end());

  gchar* sudo_out = nullptr;
  gchar* sudo_err = nullptr;
  gint sudo_code = -1;
  const gboolean sudo_ran =
      spawn_argv(sudo_args, &sudo_out, &sudo_err, &sudo_code);

  if (!sudo_needs_fallback(sudo_ran, sudo_err, sudo_code)) {
    if (stdout_out) {
      *stdout_out = sudo_out;
    } else {
      g_free(sudo_out);
    }
    if (stderr_out) {
      *stderr_out = sudo_err;
    } else {
      g_free(sudo_err);
    }
    if (exit_code) *exit_code = sudo_code;
    return sudo_ran;
  }

  g_free(sudo_out);
  g_free(sudo_err);
  clear_outputs(stdout_out, stderr_out);

  std::vector<std::string> pkexec_args{"pkexec"};
  pkexec_args.insert(pkexec_args.end(), args.begin(), args.end());
  return spawn_argv(pkexec_args, stdout_out, stderr_out, exit_code);
}

gboolean run_privileged_timeout(const std::vector<std::string>& args,
                                guint timeout_seconds,
                                gchar** stdout_out,
                                gchar** stderr_out,
                                gint* exit_code) {
  if (timeout_seconds == 0 || g_find_program_in_path("timeout") == nullptr) {
    return run_privileged(args, stdout_out, stderr_out, exit_code);
  }

  const std::string inner_secs = std::to_string(timeout_seconds);
  // Give the privilege wrapper slightly longer so a stalled polkit/sudo
  // prompt is also terminated if the user never responds.
  const std::string outer_secs = std::to_string(timeout_seconds + 2);

  if (process_is_root()) {
    std::vector<std::string> wrapped{"timeout", "-k", "3", inner_secs};
    wrapped.insert(wrapped.end(), args.begin(), args.end());
    return spawn_argv(wrapped, stdout_out, stderr_out, exit_code);
  }

  std::vector<std::string> sudo_args{"timeout", "-k", "3", outer_secs,
                                     "sudo",    "-n", "timeout", "-k",
                                     "3",       inner_secs};
  sudo_args.insert(sudo_args.end(), args.begin(), args.end());

  gchar* sudo_out = nullptr;
  gchar* sudo_err = nullptr;
  gint sudo_code = -1;
  const gboolean sudo_ran =
      spawn_argv(sudo_args, &sudo_out, &sudo_err, &sudo_code);

  if (sudo_code != 124 && !sudo_needs_fallback(sudo_ran, sudo_err, sudo_code)) {
    if (stdout_out) {
      *stdout_out = sudo_out;
    } else {
      g_free(sudo_out);
    }
    if (stderr_out) {
      *stderr_out = sudo_err;
    } else {
      g_free(sudo_err);
    }
    if (exit_code) *exit_code = sudo_code;
    return sudo_ran;
  }

  if (sudo_code == 124) {
    if (stdout_out) {
      *stdout_out = sudo_out;
    } else {
      g_free(sudo_out);
    }
    if (stderr_out) {
      *stderr_out = sudo_err;
    } else {
      g_free(sudo_err);
    }
    if (exit_code) *exit_code = sudo_code;
    return sudo_ran;
  }

  g_free(sudo_out);
  g_free(sudo_err);
  clear_outputs(stdout_out, stderr_out);

  std::vector<std::string> pkexec_args{"timeout", "-k", "3", outer_secs,
                                       "pkexec",  "timeout", "-k", "3",
                                       inner_secs};
  pkexec_args.insert(pkexec_args.end(), args.begin(), args.end());
  return spawn_argv(pkexec_args, stdout_out, stderr_out, exit_code);
}

gboolean process_is_root() { return geteuid() == 0; }
