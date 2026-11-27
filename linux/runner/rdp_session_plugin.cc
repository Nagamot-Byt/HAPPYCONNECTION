#include "rdp_session_plugin.h"

#include <flutter_linux/flutter_linux.h>
#include <glib.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <utility>
#include <vector>

#include "rdp_engine.h"

typedef struct _MedlinkTexture MedlinkTexture;
typedef struct _MedlinkTextureClass MedlinkTextureClass;

struct Session;

struct TextureState {
  std::mutex mutex;
  std::shared_ptr<Session> session;
  std::vector<uint8_t> buffer;
};

struct _MedlinkTexture {
  FlPixelBufferTexture parent_instance;
  TextureState* state;
};

struct _MedlinkTextureClass {
  FlPixelBufferTextureClass parent_class;
};

struct Session {
  int64_t id = 0;
  medlink::RdpEngine engine;
  MedlinkTexture* texture = nullptr;
  std::atomic<bool> destroyed{false};
  std::atomic<bool> frame_pending{false};
  std::mutex frame_time_mutex;
  std::chrono::steady_clock::time_point last_frame_time{};
};

namespace {

struct SessionPlugin {
  FlMethodChannel* channel = nullptr;
  FlTextureRegistrar* textures = nullptr;
  std::map<int64_t, std::shared_ptr<Session>> sessions;
  int64_t next_session_id = 1;
};

int64_t IntArgument(FlValue* args, const char* name, int64_t fallback = 0) {
  FlValue* value = args != nullptr ? fl_value_lookup_string(args, name) : nullptr;
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_INT) {
    return fallback;
  }
  return fl_value_get_int(value);
}

const gchar* StringArgument(FlValue* args, const char* name) {
  FlValue* value = args != nullptr ? fl_value_lookup_string(args, name) : nullptr;
  if (value == nullptr ||
      fl_value_get_type(value) != FL_VALUE_TYPE_STRING) {
    return nullptr;
  }
  return fl_value_get_string(value);
}

bool BoolArgument(FlValue* args, const char* name, bool fallback = false) {
  FlValue* value = args != nullptr ? fl_value_lookup_string(args, name) : nullptr;
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_BOOL) {
    return fallback;
  }
  return fl_value_get_bool(value) == TRUE;
}

std::shared_ptr<Session> FindSession(SessionPlugin* plugin, int64_t id) {
  const auto it = plugin->sessions.find(id);
  if (it == plugin->sessions.end()) {
    return nullptr;
  }
  return it->second;
}

/// Keeps the method channel alive while an engine callback may still fire.
struct ChannelRef {
  explicit ChannelRef(FlMethodChannel* value)
      : channel(FL_METHOD_CHANNEL(g_object_ref(value))) {}
  ~ChannelRef() { g_clear_object(&channel); }
  ChannelRef(const ChannelRef&) = delete;
  ChannelRef& operator=(const ChannelRef&) = delete;

  FlMethodChannel* channel;
};

/// Keeps the texture registrar alive independently of SessionPlugin lifetime,
/// so a detached engine worker cannot dereference a destroyed SessionPlugin.
struct RegistrarRef {
  explicit RegistrarRef(FlTextureRegistrar* value)
      : textures(value != nullptr ? FL_TEXTURE_REGISTRAR(g_object_ref(value))
                                  : nullptr) {}
  ~RegistrarRef() { g_clear_object(&textures); }
  RegistrarRef(const RegistrarRef&) = delete;
  RegistrarRef& operator=(const RegistrarRef&) = delete;

  FlTextureRegistrar* textures;
};

struct StateMessage {
  FlMethodChannel* channel = nullptr;
  int64_t session_id = 0;
  gchar* state = nullptr;
  gchar* message = nullptr;
};

gboolean DeliverState(gpointer data) {
  auto* message = static_cast<StateMessage*>(data);
  g_autoptr(FlValue) args = fl_value_new_map();
  fl_value_set_string_take(args, "sessionId",
                           fl_value_new_int(message->session_id));
  fl_value_set_string_take(args, "state", fl_value_new_string(message->state));
  fl_value_set_string_take(args, "message",
                           fl_value_new_string(message->message));
  fl_method_channel_invoke_method(message->channel, "onState", args, nullptr,
                                  nullptr, nullptr);
  return G_SOURCE_REMOVE;
}

void FreeState(gpointer data) {
  auto* message = static_cast<StateMessage*>(data);
  if (message->channel != nullptr) {
    g_object_unref(message->channel);
  }
  g_free(message->state);
  g_free(message->message);
  delete message;
}

void PostState(FlMethodChannel* channel, int64_t session_id,
               medlink::RdpEngine::State state, const std::string& message) {
  if (channel == nullptr) {
    return;
  }
  auto* payload = new StateMessage();
  payload->channel = FL_METHOD_CHANNEL(g_object_ref(channel));
  payload->session_id = session_id;
  payload->state = g_strdup(medlink::RdpStateName(state));
  payload->message = g_strdup(message.c_str());
  g_idle_add_full(G_PRIORITY_DEFAULT, DeliverState, payload, FreeState);
}

struct ClipboardMessage {
  FlMethodChannel* channel = nullptr;
  int64_t session_id = 0;
  gchar* text = nullptr;
};

gboolean DeliverClipboard(gpointer data) {
  auto* message = static_cast<ClipboardMessage*>(data);
  g_autoptr(FlValue) args = fl_value_new_map();
  fl_value_set_string_take(args, "sessionId",
                           fl_value_new_int(message->session_id));
  fl_value_set_string_take(args, "text", fl_value_new_string(message->text));
  fl_method_channel_invoke_method(message->channel, "onClipboard", args,
                                  nullptr, nullptr, nullptr);
  return G_SOURCE_REMOVE;
}

void FreeClipboard(gpointer data) {
  auto* message = static_cast<ClipboardMessage*>(data);
  if (message->channel != nullptr) {
    g_object_unref(message->channel);
  }
  g_free(message->text);
  delete message;
}

void PostClipboard(FlMethodChannel* channel, int64_t session_id,
                   const std::string& text) {
  if (channel == nullptr) return;
  auto* payload = new ClipboardMessage();
  payload->channel = FL_METHOD_CHANNEL(g_object_ref(channel));
  payload->session_id = session_id;
  payload->text = g_strdup(text.c_str());
  g_idle_add_full(G_PRIORITY_DEFAULT, DeliverClipboard, payload,
                  FreeClipboard);
}

struct FrameMessage {
  // The idle callback must not touch the plugin: it can be destroyed (hot
  // restart, window close) before the source runs. Holding a reference to the
  // registrar and the texture keeps exactly what the callback needs alive.
  FlTextureRegistrar* textures = nullptr;
  FlTexture* texture = nullptr;
  std::shared_ptr<Session> session;
};

gboolean DeliverFrame(gpointer data) {
  auto* message = static_cast<FrameMessage*>(data);
  const auto session = message->session;
  if (session == nullptr || session->destroyed.load()) {
    return G_SOURCE_REMOVE;
  }
  session->frame_pending.store(false);
  if (message->textures != nullptr && message->texture != nullptr) {
    fl_texture_registrar_mark_texture_frame_available(
        message->textures, message->texture);
  }
  return G_SOURCE_REMOVE;
}

void FreeFrame(gpointer data) {
  auto* message = static_cast<FrameMessage*>(data);
  if (message->texture != nullptr) {
    g_object_unref(message->texture);
  }
  if (message->textures != nullptr) {
    g_object_unref(message->textures);
  }
  delete message;
}

void PostFrame(FlTextureRegistrar* textures,
               const std::shared_ptr<Session>& session) {
  // Coalesce bursts of paint events into a single pending frame notification.
  if (textures == nullptr || session == nullptr || session->destroyed.load() ||
      session->texture == nullptr) {
    return;
  }
  if (session->frame_pending.exchange(true)) {
    return;
  }

  // Cap texture notifications at ~30 fps. Skipping here is safe: the next
  // paint event posts again and the latest frame is still in the engine.
  {
    std::lock_guard<std::mutex> lock(session->frame_time_mutex);
    const auto now = std::chrono::steady_clock::now();
    if (session->last_frame_time.time_since_epoch().count() != 0 &&
        now - session->last_frame_time < std::chrono::milliseconds(15)) {
      session->frame_pending.store(false);
      return;
    }
    session->last_frame_time = now;
  }

  auto* payload = new FrameMessage();
  payload->textures = FL_TEXTURE_REGISTRAR(g_object_ref(textures));
  payload->texture = FL_TEXTURE(g_object_ref(session->texture));
  payload->session = session;
  g_idle_add_full(G_PRIORITY_DEFAULT, DeliverFrame, payload, FreeFrame);
}

}  // namespace

#define MEDLINK_TYPE_TEXTURE (medlink_texture_get_type())
#define MEDLINK_TEXTURE(obj) \
  (G_TYPE_CHECK_INSTANCE_CAST((obj), MEDLINK_TYPE_TEXTURE, MedlinkTexture))
#define MEDLINK_IS_TEXTURE(obj) \
  (G_TYPE_CHECK_INSTANCE_TYPE((obj), MEDLINK_TYPE_TEXTURE))

G_DEFINE_TYPE(MedlinkTexture, medlink_texture,
              fl_pixel_buffer_texture_get_type())

static gboolean medlink_texture_copy_pixels(FlPixelBufferTexture* texture,
                                            const uint8_t** out_buffer,
                                            uint32_t* width, uint32_t* height,
                                            GError** error) {
  (void)error;
  MedlinkTexture* self = MEDLINK_TEXTURE(texture);
  TextureState* state = self->state;
  if (state == nullptr) {
    return FALSE;
  }

  std::lock_guard<std::mutex> lock(state->mutex);
  const std::shared_ptr<Session> session = state->session;
  if (session == nullptr) {
    return FALSE;
  }

  uint32_t frame_width = 0;
  uint32_t frame_height = 0;
  if (!session->engine.GetFrameSize(&frame_width, &frame_height)) {
    // No frame yet: report a black canvas so Flutter keeps the texture valid.
    const uint32_t target_width = *width;
    const uint32_t target_height = *height;
    if (target_width == 0 || target_height == 0) {
      return FALSE;
    }
    state->buffer.assign(
        static_cast<size_t>(target_width) * target_height * 4, 0);
    *out_buffer = state->buffer.data();
    *width = target_width;
    *height = target_height;
    return TRUE;
  }

  state->buffer.resize(
      static_cast<size_t>(frame_width) * frame_height * 4);
  if (!session->engine.CopyFrame(state->buffer.data(), frame_width,
                                 frame_height)) {
    std::fill(state->buffer.begin(), state->buffer.end(), 0);
  }

  *out_buffer = state->buffer.data();
  *width = frame_width;
  *height = frame_height;
  return TRUE;
}

static void medlink_texture_finalize(GObject* object) {
  MedlinkTexture* self = MEDLINK_TEXTURE(object);
  delete self->state;
  self->state = nullptr;
  G_OBJECT_CLASS(medlink_texture_parent_class)->finalize(object);
}

static void medlink_texture_class_init(MedlinkTextureClass* klass) {
  G_OBJECT_CLASS(klass)->finalize = medlink_texture_finalize;
  FL_PIXEL_BUFFER_TEXTURE_CLASS(klass)->copy_pixels =
      medlink_texture_copy_pixels;
}

static void medlink_texture_init(MedlinkTexture* self) { self->state = nullptr; }

namespace {

MedlinkTexture* CreateTexture(SessionPlugin* plugin,
                              const std::shared_ptr<Session>& session) {
  if (session->texture != nullptr) {
    if (session->texture->state != nullptr) {
      std::lock_guard<std::mutex> lock(session->texture->state->mutex);
      session->texture->state->session.reset();
    }
    fl_texture_registrar_unregister_texture(plugin->textures,
                                            FL_TEXTURE(session->texture));
    g_object_unref(session->texture);
    session->texture = nullptr;
  }

  auto* texture =
      MEDLINK_TEXTURE(g_object_new(medlink_texture_get_type(), nullptr));
  auto* state = new TextureState();
  state->session = session;
  texture->state = state;

  if (!fl_texture_registrar_register_texture(plugin->textures,
                                             FL_TEXTURE(texture))) {
    g_object_unref(texture);
    return nullptr;
  }

  session->texture = texture;
  return texture;
}

std::shared_ptr<Session> CreateSession(SessionPlugin* plugin) {
  auto session = std::make_shared<Session>();
  session->id = plugin->next_session_id++;
  const int64_t id = session->id;
  const std::weak_ptr<Session> weak_session = session;

  const auto channel = std::make_shared<ChannelRef>(plugin->channel);
  const auto registrar = std::make_shared<RegistrarRef>(plugin->textures);

  session->engine.SetCallbacks(
      [channel, id](medlink::RdpEngine::State state,
                    const std::string& message) {
        PostState(channel->channel, id, state, message);
      },
      [registrar, weak_session]() {
        if (const auto session = weak_session.lock()) {
          PostFrame(registrar->textures, session);
        }
      });
  session->engine.SetClipboardCallback([channel, id](const std::string& text) {
    PostClipboard(channel->channel, id, text);
  });

  plugin->sessions[id] = session;
  return session;
}

void DestroySession(SessionPlugin* plugin, int64_t id) {
  const auto it = plugin->sessions.find(id);
  if (it == plugin->sessions.end()) {
    return;
  }

  const std::shared_ptr<Session> session = it->second;
  session->destroyed.store(true);
  session->engine.Stop();
  if (session->texture != nullptr) {
    if (session->texture->state != nullptr) {
      std::lock_guard<std::mutex> lock(session->texture->state->mutex);
      session->texture->state->session.reset();
    }
    fl_texture_registrar_unregister_texture(plugin->textures,
                                            FL_TEXTURE(session->texture));
    g_object_unref(session->texture);
    session->texture = nullptr;
  }
  plugin->sessions.erase(it);
}

void MethodCallHandler(FlMethodChannel* channel, FlMethodCall* method_call,
                       gpointer user_data) {
  (void)channel;
  auto* plugin = static_cast<SessionPlugin*>(user_data);
  const gchar* method = fl_method_call_get_name(method_call);
  FlValue* args = fl_method_call_get_args(method_call);

  if (g_strcmp0(method, "isEmbeddedRdpAvailable") == 0) {
#ifdef MEDLINK_HAVE_FREERDP
    g_autoptr(FlValue) result = fl_value_new_bool(true);
#else
    g_autoptr(FlValue) result = fl_value_new_bool(false);
#endif
    fl_method_call_respond_success(method_call, result, nullptr);
    return;
  }

  if (g_strcmp0(method, "createSession") == 0) {
    const std::shared_ptr<Session> session = CreateSession(plugin);
    MedlinkTexture* texture = CreateTexture(plugin, session);
    if (texture == nullptr) {
      DestroySession(plugin, session->id);
      fl_method_call_respond_error(method_call, "texture",
                                   "No se pudo registrar la textura RDP.",
                                   nullptr, nullptr);
      return;
    }

    g_autoptr(FlValue) result = fl_value_new_map();
    fl_value_set_string_take(result, "sessionId",
                             fl_value_new_int(session->id));
    fl_value_set_string_take(
        result, "textureId",
        fl_value_new_int(fl_texture_get_id(FL_TEXTURE(texture))));
    fl_method_call_respond_success(method_call, result, nullptr);
    return;
  }

  if (g_strcmp0(method, "connect") == 0) {
    const std::shared_ptr<Session> session =
        FindSession(plugin, IntArgument(args, "sessionId"));
    if (session == nullptr) {
      fl_method_call_respond_error(method_call, "session",
                                   "La sesión RDP ya no existe.", nullptr,
                                   nullptr);
      return;
    }

    const gchar* host = StringArgument(args, "host");
    if (host == nullptr || *host == '\0') {
      fl_method_call_respond_error(method_call, "argument",
                                   "El host RDP es obligatorio.", nullptr,
                                   nullptr);
      return;
    }

    medlink::RdpEngine::Config config;
    config.host = host;
    const gchar* username = StringArgument(args, "username");
    const gchar* password = StringArgument(args, "password");
    const gchar* domain = StringArgument(args, "domain");
    config.username = username != nullptr ? username : "";
    config.password = password != nullptr ? password : "";
    config.domain = domain != nullptr ? domain : "";
    config.port = static_cast<uint16_t>(IntArgument(args, "port", 3389));
    config.width =
        static_cast<uint32_t>(IntArgument(args, "width", 1280));
    config.height =
        static_cast<uint32_t>(IntArgument(args, "height", 720));
    if (config.width == 0) config.width = 1280;
    if (config.height == 0) config.height = 720;
    config.ignore_certificate =
        BoolArgument(args, "ignoreCertificate", false);
    const gchar* trusted = StringArgument(args, "trustedFingerprint");
    config.trusted_fingerprint = trusted != nullptr ? trusted : "";

    if (session->engine.IsRunning()) {
      session->engine.Stop();
    }
    const bool started = session->engine.Start(config);
    g_autoptr(FlValue) result = fl_value_new_bool(started);
    fl_method_call_respond_success(method_call, result, nullptr);
    return;
  }

  if (g_strcmp0(method, "disconnect") == 0) {
    const std::shared_ptr<Session> session =
        FindSession(plugin, IntArgument(args, "sessionId"));
    if (session != nullptr) {
      session->engine.Stop();
    }
    g_autoptr(FlValue) result = fl_value_new_bool(true);
    fl_method_call_respond_success(method_call, result, nullptr);
    return;
  }

  if (g_strcmp0(method, "destroySession") == 0) {
    DestroySession(plugin, IntArgument(args, "sessionId"));
    g_autoptr(FlValue) result = fl_value_new_bool(true);
    fl_method_call_respond_success(method_call, result, nullptr);
    return;
  }

  if (g_strcmp0(method, "setClipboard") == 0) {
    const std::shared_ptr<Session> session =
        FindSession(plugin, IntArgument(args, "sessionId"));
    const gchar* text = StringArgument(args, "text");
    if (session != nullptr && text != nullptr) {
      session->engine.SetClipboardText(text);
    }
    g_autoptr(FlValue) result = fl_value_new_bool(true);
    fl_method_call_respond_success(method_call, result, nullptr);
    return;
  }

  if (g_strcmp0(method, "sendMouse") == 0) {
    const std::shared_ptr<Session> session =
        FindSession(plugin, IntArgument(args, "sessionId"));
    if (session != nullptr) {
      const auto flags = static_cast<uint16_t>(IntArgument(args, "flags"));
      const auto x = static_cast<uint16_t>(IntArgument(args, "x"));
      const auto y = static_cast<uint16_t>(IntArgument(args, "y"));
      session->engine.SendMouse(flags, x, y);
    }
    g_autoptr(FlValue) result = fl_value_new_bool(true);
    fl_method_call_respond_success(method_call, result, nullptr);
    return;
  }

  if (g_strcmp0(method, "sendKey") == 0) {
    const std::shared_ptr<Session> session =
        FindSession(plugin, IntArgument(args, "sessionId"));
    if (session != nullptr) {
      const auto flags = static_cast<uint16_t>(IntArgument(args, "flags"));
      const auto scancode =
          static_cast<uint8_t>(IntArgument(args, "scancode"));
      session->engine.SendKey(flags, scancode);
    }
    g_autoptr(FlValue) result = fl_value_new_bool(true);
    fl_method_call_respond_success(method_call, result, nullptr);
    return;
  }

  if (g_strcmp0(method, "sendUnicode") == 0) {
    const std::shared_ptr<Session> session =
        FindSession(plugin, IntArgument(args, "sessionId"));
    if (session != nullptr) {
      const auto flags = static_cast<uint16_t>(IntArgument(args, "flags"));
      const auto codepoint =
          static_cast<uint16_t>(IntArgument(args, "codepoint"));
      session->engine.SendUnicode(flags, codepoint);
    }
    g_autoptr(FlValue) result = fl_value_new_bool(true);
    fl_method_call_respond_success(method_call, result, nullptr);
    return;
  }

  fl_method_call_respond_not_implemented(method_call, nullptr);
}

// Called when the channel that owns the plugin is destroyed. Every engine and
// texture is released here so a hot restart does not leak native sessions.
void PluginDestroyed(gpointer data) {
  auto* plugin = static_cast<SessionPlugin*>(data);
  if (plugin == nullptr) {
    return;
  }

  for (auto& entry : plugin->sessions) {
    const std::shared_ptr<Session>& session = entry.second;
    session->destroyed.store(true);
    session->engine.Stop();
    if (session->texture != nullptr) {
      if (session->texture->state != nullptr) {
        std::lock_guard<std::mutex> lock(session->texture->state->mutex);
        session->texture->state->session.reset();
      }
      if (plugin->textures != nullptr) {
        fl_texture_registrar_unregister_texture(plugin->textures,
                                                FL_TEXTURE(session->texture));
      }
      g_object_unref(session->texture);
      session->texture = nullptr;
    }
  }
  plugin->sessions.clear();

  g_clear_object(&plugin->channel);
  delete plugin;
}

}  // namespace

void rdp_session_plugin_register_with_registrar(FlPluginRegistrar* registrar) {
  auto* plugin = new SessionPlugin();
  plugin->textures = fl_plugin_registrar_get_texture_registrar(registrar);

  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  plugin->channel = fl_method_channel_new(
      fl_plugin_registrar_get_messenger(registrar),
      "com.medlinkconnect/rdp_session", FL_METHOD_CODEC(codec));

  fl_method_channel_set_method_call_handler(plugin->channel, MethodCallHandler,
                                            plugin, PluginDestroyed);
}
