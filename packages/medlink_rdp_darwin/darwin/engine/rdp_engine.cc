#include "rdp_engine.h"
#include "rdp_audio.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <thread>
#include <vector>

#ifdef MEDLINK_HAVE_FREERDP

#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
#include <freerdp/addin.h>
#include <freerdp/channels/channels.h>
#include <freerdp/channels/cliprdr.h>
#include <freerdp/event.h>
#include <freerdp/client.h>
#include <freerdp/client/channels.h>
#include <freerdp/client/cliprdr.h>
#include <freerdp/codec/color.h>
#include <freerdp/constants.h>
#include <freerdp/freerdp.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/input.h>
#include <freerdp/settings.h>
#include <winpr/synch.h>
#pragma GCC diagnostic pop

#endif  // MEDLINK_HAVE_FREERDP

struct rdp_freerdp;

namespace medlink {

struct RdpEngineImpl {
  RdpEngine::Config config;
  RdpEngine::StateCallback on_state;
  RdpEngine::FrameCallback on_frame;

  std::atomic<bool> running{false};
  std::atomic<bool> connected{false};
  std::atomic<bool> finished{true};

  std::thread thread;
  std::mutex instance_mutex;
  struct rdp_freerdp* instance = nullptr;

  mutable std::mutex frame_mutex;
  std::vector<uint8_t> frame;
  std::vector<uint8_t> staging_frame;
  uint32_t width = 0;
  uint32_t height = 0;
  bool has_frame = false;

  // Text clipboard bridged through the cliprdr static channel.
  RdpEngine::ClipboardCallback on_clipboard;
  std::mutex clipboard_mutex;
  std::string clipboard_text;
  bool clipboard_pending = false;
  bool clipboard_ready = false;
  void* clipboard_event = nullptr;
  void* cliprdr_context = nullptr;
};

const char* RdpStateName(RdpEngine::State state) {
  switch (state) {
    case RdpEngine::State::kDisconnected:
      return "disconnected";
    case RdpEngine::State::kConnecting:
      return "connecting";
    case RdpEngine::State::kConnected:
      return "connected";
    case RdpEngine::State::kCertificate:
      return "certificate";
    case RdpEngine::State::kFailed:
      return "failed";
  }
  return "unknown";
}

#ifdef MEDLINK_HAVE_FREERDP

namespace {

// FreeRDP callbacks run on the thread that drives the connection, so a
// thread-local pointer keeps multiple concurrent engines independent.
thread_local RdpEngineImpl* t_current = nullptr;

// Details of the last certificate that the server presented during this
// connection attempt, filled by EngineVerifyCertificateEx.
thread_local struct {
  bool rejected = false;
  std::string fingerprint;
  std::string subject;
} t_certificate;

// Windows clipboard format for UTF-16 text (CF_UNICODETEXT).
constexpr UINT32 kClipboardUnicodeText = 13;

std::u16string Utf8ToUtf16(const std::string& text) {
  std::u16string out;
  out.reserve(text.size() + 1);
  for (size_t i = 0; i < text.size();) {
    const auto lead = static_cast<unsigned char>(text[i]);
    uint32_t codepoint = 0;
    size_t length = 0;
    if (lead < 0x80) {
      codepoint = lead;
      length = 1;
    } else if ((lead & 0xE0) == 0xC0) {
      codepoint = lead & 0x1F;
      length = 2;
    } else if ((lead & 0xF0) == 0xE0) {
      codepoint = lead & 0x0F;
      length = 3;
    } else if ((lead & 0xF8) == 0xF0) {
      codepoint = lead & 0x07;
      length = 4;
    } else {
      ++i;  // Invalid lead byte: skip it instead of corrupting the text.
      continue;
    }
    if (i + length > text.size()) break;
    bool valid = true;
    for (size_t k = 1; k < length; ++k) {
      const auto continuation = static_cast<unsigned char>(text[i + k]);
      if ((continuation & 0xC0) != 0x80) {
        valid = false;
        break;
      }
      codepoint = (codepoint << 6) | (continuation & 0x3F);
    }
    if (!valid) {
      ++i;
      continue;
    }
    i += length;
    if (codepoint <= 0xFFFF) {
      out.push_back(static_cast<char16_t>(codepoint));
    } else if (codepoint <= 0x10FFFF) {
      codepoint -= 0x10000;
      out.push_back(static_cast<char16_t>(0xD800 + (codepoint >> 10)));
      out.push_back(static_cast<char16_t>(0xDC00 + (codepoint & 0x3FF)));
    }
  }
  out.push_back(u'\0');
  return out;
}

std::string Utf16ToUtf8(const BYTE* data, UINT32 size) {
  std::string out;
  const size_t count = size / 2;
  const auto* units = reinterpret_cast<const char16_t*>(data);
  for (size_t i = 0; i < count; ++i) {
    uint32_t codepoint = units[i];
    if (codepoint == 0) break;
    if (codepoint >= 0xD800 && codepoint <= 0xDBFF && i + 1 < count) {
      const uint32_t low = units[i + 1];
      if (low >= 0xDC00 && low <= 0xDFFF) {
        codepoint = 0x10000 + ((codepoint - 0xD800) << 10) + (low - 0xDC00);
        ++i;
      }
    }
    if (codepoint < 0x80) {
      out.push_back(static_cast<char>(codepoint));
    } else if (codepoint < 0x800) {
      out.push_back(static_cast<char>(0xC0 | (codepoint >> 6)));
      out.push_back(static_cast<char>(0x80 | (codepoint & 0x3F)));
    } else if (codepoint < 0x10000) {
      out.push_back(static_cast<char>(0xE0 | (codepoint >> 12)));
      out.push_back(static_cast<char>(0x80 | ((codepoint >> 6) & 0x3F)));
      out.push_back(static_cast<char>(0x80 | (codepoint & 0x3F)));
    } else {
      out.push_back(static_cast<char>(0xF0 | (codepoint >> 18)));
      out.push_back(static_cast<char>(0x80 | ((codepoint >> 12) & 0x3F)));
      out.push_back(static_cast<char>(0x80 | ((codepoint >> 6) & 0x3F)));
      out.push_back(static_cast<char>(0x80 | (codepoint & 0x3F)));
    }
  }
  return out;
}

void AnnounceClipboard(RdpEngineImpl* impl) {
  CliprdrClientContext* context = nullptr;
  {
    std::lock_guard<std::mutex> lock(impl->clipboard_mutex);
    context = static_cast<CliprdrClientContext*>(impl->cliprdr_context);
    if (context == nullptr || !impl->clipboard_ready ||
        !impl->clipboard_pending || impl->clipboard_text.empty()) {
      return;
    }
    impl->clipboard_pending = false;
  }

  CLIPRDR_FORMAT format{};
  format.formatId = kClipboardUnicodeText;
  format.formatName = nullptr;
  CLIPRDR_FORMAT_LIST list{};
  list.common.msgType = CB_FORMAT_LIST;
  list.common.msgFlags = 0;
  list.numFormats = 1;
  list.formats = &format;
  context->ClientFormatList(context, &list);
}

UINT ClipboardMonitorReady(CliprdrClientContext* context,
                           const CLIPRDR_MONITOR_READY*) {
  auto* impl = static_cast<RdpEngineImpl*>(context != nullptr ? context->custom
                                                              : nullptr);
  if (impl == nullptr) return CHANNEL_RC_OK;
  {
    std::lock_guard<std::mutex> lock(impl->clipboard_mutex);
    impl->clipboard_ready = true;
  }
  AnnounceClipboard(impl);
  return CHANNEL_RC_OK;
}

UINT ClipboardServerFormatList(CliprdrClientContext* context,
                               const CLIPRDR_FORMAT_LIST* list) {
  if (context == nullptr || list == nullptr) return CHANNEL_RC_OK;
  for (UINT32 i = 0; i < list->numFormats; ++i) {
    if (list->formats != nullptr &&
        list->formats[i].formatId == kClipboardUnicodeText) {
      CLIPRDR_FORMAT_DATA_REQUEST request{};
      request.requestedFormatId = kClipboardUnicodeText;
      return context->ClientFormatDataRequest(context, &request);
    }
  }
  return CHANNEL_RC_OK;
}

UINT ClipboardServerFormatDataRequest(
    CliprdrClientContext* context, const CLIPRDR_FORMAT_DATA_REQUEST* request) {
  if (context == nullptr || request == nullptr) return CHANNEL_RC_OK;
  auto* impl = static_cast<RdpEngineImpl*>(context->custom);
  if (impl == nullptr) return CHANNEL_RC_OK;

  std::string text;
  if (request->requestedFormatId == kClipboardUnicodeText) {
    std::lock_guard<std::mutex> lock(impl->clipboard_mutex);
    text = impl->clipboard_text;
  }

  CLIPRDR_FORMAT_DATA_RESPONSE response{};
  if (text.empty()) {
    response.common.msgFlags = CB_RESPONSE_FAIL;
    response.common.dataLen = 0;
    response.requestedFormatData = nullptr;
    return context->ClientFormatDataResponse(context, &response);
  }

  const std::u16string utf16 = Utf8ToUtf16(text);
  response.common.msgFlags = CB_RESPONSE_OK;
  response.common.dataLen = static_cast<UINT32>(utf16.size() * 2);
  response.requestedFormatData =
      reinterpret_cast<const BYTE*>(utf16.data());
  return context->ClientFormatDataResponse(context, &response);
}

UINT ClipboardServerFormatDataResponse(
    CliprdrClientContext* context,
    const CLIPRDR_FORMAT_DATA_RESPONSE* response) {
  if (context == nullptr || response == nullptr ||
      response->requestedFormatData == nullptr || response->common.dataLen == 0) {
    return CHANNEL_RC_OK;
  }
  if ((response->common.msgFlags & CB_RESPONSE_OK) == 0) {
    return CHANNEL_RC_OK;
  }
  auto* impl = static_cast<RdpEngineImpl*>(context->custom);
  if (impl == nullptr) return CHANNEL_RC_OK;

  const std::string text =
      Utf16ToUtf8(response->requestedFormatData, response->common.dataLen);
  if (!text.empty() && impl->on_clipboard) {
    impl->on_clipboard(text);
  }
  return CHANNEL_RC_OK;
}

void OnChannelConnected(void* context, const ChannelConnectedEventArgs* e) {
  (void)context;
  RdpEngineImpl* impl = t_current;
  if (impl == nullptr || e == nullptr || e->name == nullptr ||
      std::strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) != 0 ||
      e->pInterface == nullptr) {
    return;
  }
  auto* cliprdr = static_cast<CliprdrClientContext*>(e->pInterface);
  cliprdr->custom = impl;
  cliprdr->MonitorReady = ClipboardMonitorReady;
  cliprdr->ServerFormatList = ClipboardServerFormatList;
  cliprdr->ServerFormatDataRequest = ClipboardServerFormatDataRequest;
  cliprdr->ServerFormatDataResponse = ClipboardServerFormatDataResponse;
  {
    std::lock_guard<std::mutex> lock(impl->clipboard_mutex);
    impl->cliprdr_context = cliprdr;
    impl->clipboard_ready = false;
  }
}

void NotifyState(RdpEngineImpl* impl, RdpEngine::State state,
                 const std::string& message) {
  if (impl != nullptr && impl->on_state) {
    impl->on_state(state, message);
  }
}

BOOL EngineBeginPaint(rdpContext* context) {
  rdpGdi* gdi = context != nullptr ? context->gdi : nullptr;
  if (gdi != nullptr && gdi->primary != nullptr &&
      gdi->primary->hdc != nullptr && gdi->primary->hdc->hwnd != nullptr &&
      gdi->primary->hdc->hwnd->invalid != nullptr) {
    gdi->primary->hdc->hwnd->invalid->null = TRUE;
  }
  return TRUE;
}

BOOL EngineEndPaint(rdpContext* context) {
  RdpEngineImpl* impl = t_current;
  if (impl == nullptr || context == nullptr || context->gdi == nullptr) {
    return TRUE;
  }

  rdpGdi* gdi = context->gdi;
  if (gdi->primary_buffer == nullptr || gdi->width <= 0 || gdi->height <= 0) {
    return TRUE;
  }

  const uint32_t width = static_cast<uint32_t>(gdi->width);
  const uint32_t height = static_cast<uint32_t>(gdi->height);
  const size_t row_bytes = static_cast<size_t>(width) * 4;
  // Build the next frame off-lock on the RDP worker thread, then swap under
  // frame_mutex in O(1) so CopyFrame on the UI thread is never stalled.
  impl->staging_frame.resize(row_bytes * height);
  for (uint32_t y = 0; y < height; ++y) {
    const uint8_t* source =
        gdi->primary_buffer + static_cast<size_t>(y) * gdi->stride;
    uint8_t* destination =
        impl->staging_frame.data() + static_cast<size_t>(y) * row_bytes;
    std::memcpy(destination, source, row_bytes);
    // FreeRDP does not populate the alpha channel for GDI surfaces. ORing a
    // word at a time is ~4x cheaper than touching every byte.
    uint32_t* pixels = reinterpret_cast<uint32_t*>(destination);
    for (uint32_t x = 0; x < width; ++x) {
      pixels[x] |= 0xFF000000u;
    }
  }

  {
    std::lock_guard<std::mutex> lock(impl->frame_mutex);
    std::swap(impl->frame, impl->staging_frame);
    impl->width = width;
    impl->height = height;
    impl->has_frame = true;
  }

  if (impl->on_frame) {
    impl->on_frame();
  }
  return TRUE;
}

BOOL EngineDesktopResize(rdpContext* context) {
  if (context == nullptr || context->gdi == nullptr ||
      context->settings == nullptr) {
    return TRUE;
  }
  return gdi_resize(
      context->gdi,
      freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopWidth),
      freerdp_settings_get_uint32(context->settings, FreeRDP_DesktopHeight));
}

BOOL EnginePreConnect(freerdp* instance) {
  if (instance == nullptr || instance->context == nullptr) {
    return FALSE;
  }
  rdpSettings* settings = instance->context->settings;
  freerdp_settings_set_uint32(settings, FreeRDP_OsMajorType, OSMAJORTYPE_UNIX);
  freerdp_settings_set_uint32(settings, FreeRDP_OsMinorType,
                              OSMINORTYPE_NATIVE_XSERVER);
  return TRUE;
}

BOOL EnginePostConnect(freerdp* instance) {
  if (instance == nullptr || instance->context == nullptr) {
    return FALSE;
  }
  if (!gdi_init(instance, PIXEL_FORMAT_RGBA32)) {
    return FALSE;
  }

  rdpContext* context = instance->context;
  context->update->BeginPaint = EngineBeginPaint;
  context->update->EndPaint = EngineEndPaint;
  context->update->DesktopResize = EngineDesktopResize;

  RdpEngineImpl* impl = t_current;
  if (impl != nullptr) {
    impl->connected = true;
  }
  return TRUE;
}

void EnginePostDisconnect(freerdp* instance) {
  gdi_free(instance);
}

// Decides whether an untrusted server certificate is accepted.
//
// Without a callback FreeRDP rejects every certificate that is not part of the
// system trust store with a generic TLS error, which the user cannot act on.
// Here the engine accepts certificates the user already trusted for this
// endpoint, honours the "ignore certificate" switch, and otherwise reports the
// fingerprint so the UI can ask for an explicit decision.
DWORD EngineVerifyCertificateEx(freerdp* instance, const char* host, UINT16 port,
                               const char* common_name, const char* subject,
                               const char* issuer, const char* fingerprint,
                               DWORD flags) {
  (void)instance;
  (void)host;
  (void)port;
  (void)common_name;
  (void)issuer;
  (void)flags;
  RdpEngineImpl* impl = t_current;
  const std::string presented = fingerprint != nullptr ? fingerprint : "";
  if (impl == nullptr) {
    return 0;
  }
  if (impl->config.ignore_certificate) {
    return 2;  // Accept for this session only; nothing is persisted.
  }
  if (!impl->config.trusted_fingerprint.empty() &&
      presented == impl->config.trusted_fingerprint) {
    return 2;
  }

  t_certificate.rejected = true;
  t_certificate.fingerprint = presented;
  t_certificate.subject = subject != nullptr ? subject : "";
  return 0;
}

DWORD EngineVerifyChangedCertificateEx(
    freerdp* instance, const char* host, UINT16 port, const char* common_name,
    const char* subject, const char* issuer, const char* new_fingerprint,
    const char* old_subject, const char* old_issuer,
    const char* old_fingerprint, DWORD flags) {
  (void)old_subject;
  (void)old_issuer;
  (void)old_fingerprint;
  return EngineVerifyCertificateEx(instance, host, port, common_name, subject,
                                   issuer, new_fingerprint, flags);
}

// Field diagnostics: written to stderr so they can be captured when the app
// is launched from a terminal, without adding UI or Flutter dependencies.
void LogDiagnostic(const char* format, ...) {
  va_list args;
  va_start(args, format);
  std::fputs("[medlink-rdp] ", stderr);
  std::vfprintf(stderr, format, args);
  std::fputc('\n', stderr);
  std::fflush(stderr);
  va_end(args);
}

void RunEngineInternal(RdpEngineImpl* impl);

void RunEngine(const std::shared_ptr<RdpEngineImpl>& impl) {
  RunEngineInternal(impl.get());
  impl->finished.store(true);
}

void RunEngineInternal(RdpEngineImpl* impl) {
  const RdpEngine::Config& config = impl->config;
  bool failed = false;
  // Older hospital servers are often limited to TLS 1.0/1.1 or weak ciphers
  // and certificates. FreeRDP 3 defaults to TLS 1.2 + security level 2, which
  // fails the handshake before the certificate callback can run. When that
  // happens, retry once with legacy TLS settings instead of reporting a
  // generic TLS error the user cannot act on.
  bool legacy_tls = false;

  while (true) {
    bool retry_legacy_tls = false;
    freerdp* instance = freerdp_new();
    if (instance == nullptr) {
      // Keep the last failure visible to the UI instead of replacing it with a
      // generic disconnected state right after it was reported.
      impl->running = false;
      if (!failed) {
        NotifyState(impl, RdpEngine::State::kFailed,
                    "No se pudo inicializar FreeRDP.");
      }
      return;
    }

    instance->PreConnect = EnginePreConnect;
    instance->PostConnect = EnginePostConnect;
    instance->PostDisconnect = EnginePostDisconnect;
    instance->VerifyCertificateEx = EngineVerifyCertificateEx;
    instance->VerifyChangedCertificateEx = EngineVerifyChangedCertificateEx;
    t_certificate = {};

    if (!freerdp_context_new(instance)) {
      freerdp_free(instance);
      impl->running = false;
      if (!failed) {
        NotifyState(impl, RdpEngine::State::kFailed,
                    "No se pudo crear el contexto RDP.");
      }
      return;
    }

    {
      std::lock_guard<std::mutex> lock(impl->instance_mutex);
      impl->instance = instance;
    }
    t_current = impl;

    {
      std::lock_guard<std::mutex> lock(impl->clipboard_mutex);
      impl->clipboard_event = CreateEvent(nullptr, TRUE, FALSE, nullptr);
    }
    if (instance->context->pubSub != nullptr) {
      PubSub_SubscribeChannelConnected(instance->context->pubSub,
                                      OnChannelConnected);
    }

    rdpSettings* settings = instance->context->settings;

    // Clipboard and audio channels share FreeRDP's global addin provider
    // chain, registered once inside RegisterAudioBackend() so reconnects keep
    // both. Apple builds have no audio backend yet (MEDLINK_DISABLE_AUDIO).
#ifndef MEDLINK_DISABLE_AUDIO
    medlink::RegisterAudioBackend();
#endif
    instance->LoadChannels = freerdp_client_load_channels;
    const char* clipboard_channel = CLIPRDR_SVC_CHANNEL_NAME;
    freerdp_client_add_static_channel(settings, 1, &clipboard_channel);
    freerdp_settings_set_bool(settings, FreeRDP_RedirectClipboard, TRUE);
#ifndef MEDLINK_DISABLE_AUDIO
    const char* audio_channel[] = {"rdpsnd", "sys:medlink", "latency:80"};
    freerdp_client_add_static_channel(settings, 3, audio_channel);
#endif

    bool configured = true;
    configured &= freerdp_settings_set_string(settings, FreeRDP_ServerHostname,
                                              config.host.c_str());
    configured &= freerdp_settings_set_uint32(settings, FreeRDP_ServerPort,
                                              config.port);
    configured &= freerdp_settings_set_string(settings, FreeRDP_Username,
                                              config.username.c_str());
    configured &= freerdp_settings_set_string(settings, FreeRDP_Password,
                                              config.password.c_str());
    configured &= freerdp_settings_set_string(settings, FreeRDP_Domain,
                                              config.domain.c_str());
    configured &= freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth,
                                              config.width);
    configured &= freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight,
                                              config.height);
    configured &= freerdp_settings_set_uint32(settings, FreeRDP_ColorDepth, 32);
    configured &= freerdp_settings_set_bool(
        settings, FreeRDP_IgnoreCertificate,
        config.ignore_certificate ? TRUE : FALSE);
    configured &= freerdp_settings_set_bool(settings, FreeRDP_NlaSecurity, TRUE);
    configured &= freerdp_settings_set_bool(settings, FreeRDP_TlsSecurity, TRUE);
    configured &= freerdp_settings_set_bool(settings, FreeRDP_RdpSecurity, TRUE);
    configured &= freerdp_settings_set_bool(
        settings, FreeRDP_NegotiateSecurityLayer, TRUE);
    if (legacy_tls) {
      configured &= freerdp_settings_set_uint32(
          settings, FreeRDP_TlsSecLevel, FREERDP_TLS_SECLEVEL_0);
      // 0x0301 is TLS 1.0, the lowest version FreeRDP accepts.
      configured &= freerdp_settings_set_uint16(
          settings, FreeRDP_TLSMinVersion, 0x0301);
    }

    if (!configured) {
      failed = true;
      NotifyState(impl, RdpEngine::State::kFailed,
                  "La configuración RDP no es válida.");
      goto cleanup;
    }

    if (!legacy_tls) {
      NotifyState(impl, RdpEngine::State::kConnecting, "");
    }

    if (!freerdp_connect(instance)) {
      const UINT32 code = freerdp_get_last_error(instance->context);
      const char* description = freerdp_get_last_error_string(code);
      LogDiagnostic(
          "connect failed: code=%u (%s) cert_rejected=%s legacy_tls=%s "
          "running=%s",
          code, description != nullptr ? description : "unknown",
          t_certificate.rejected ? "true" : "false",
          legacy_tls ? "true" : "false",
          impl->running.load() ? "true" : "false");
      if (t_certificate.rejected) {
        failed = true;
        LogDiagnostic("certificate rejected; waiting for user confirmation");
        // The payload of this state is the fingerprint the user must confirm.
        NotifyState(impl, RdpEngine::State::kCertificate,
                    t_certificate.fingerprint);
      } else if (!legacy_tls && impl->running.load() &&
                 code == FREERDP_ERROR_TLS_CONNECT_FAILED) {
        retry_legacy_tls = true;
        LogDiagnostic(
            "TLS handshake failed with default policy; retrying with "
            "legacy TLS (seclevel=0, min=TLS1.0)");
      } else {
        failed = true;
        LogDiagnostic("session failed permanently; reporting error to UI");
        NotifyState(impl, RdpEngine::State::kFailed,
                    description != nullptr
                        ? description
                        : "No se pudo conectar al servidor RDP.");
      }
      goto cleanup;
    }

    LogDiagnostic("connected (legacy_tls=%s)",
                  legacy_tls ? "true" : "false");
    NotifyState(impl, RdpEngine::State::kConnected, "");

    while (impl->running.load() &&
           !freerdp_shall_disconnect_context(instance->context)) {
      HANDLE handles[MAXIMUM_WAIT_OBJECTS] = {nullptr};
      DWORD count = freerdp_get_event_handles(instance->context, handles,
                                              MAXIMUM_WAIT_OBJECTS);
      if (count == 0) {
        break;
      }
      const DWORD clipboard_index = count;
      if (impl->clipboard_event != nullptr && count < MAXIMUM_WAIT_OBJECTS) {
        handles[count++] = static_cast<HANDLE>(impl->clipboard_event);
      }
      const DWORD status = WaitForMultipleObjects(count, handles, FALSE, 200);
      if (status == WAIT_FAILED) {
        break;
      }
      if (impl->clipboard_event != nullptr &&
          status == WAIT_OBJECT_0 + clipboard_index) {
        ResetEvent(static_cast<HANDLE>(impl->clipboard_event));
        AnnounceClipboard(impl);
        continue;
      }
      if (!freerdp_check_event_handles(instance->context)) {
        break;
      }
    }

  cleanup:
    // Detach impl->instance under instance_mutex before freerdp_disconnect so
    // concurrent platform-thread input calls cannot touch a tearing-down
    // context.
    impl->connected = false;
    {
      std::lock_guard<std::mutex> lock(impl->instance_mutex);
      impl->instance = nullptr;
    }
    freerdp_disconnect(instance);
    if (instance->context != nullptr && instance->context->pubSub != nullptr) {
      PubSub_UnsubscribeChannelConnected(instance->context->pubSub,
                                        OnChannelConnected);
    }
    {
      std::lock_guard<std::mutex> lock(impl->clipboard_mutex);
      impl->cliprdr_context = nullptr;
      impl->clipboard_ready = false;
      if (impl->clipboard_event != nullptr) {
        CloseHandle(static_cast<HANDLE>(impl->clipboard_event));
        impl->clipboard_event = nullptr;
      }
    }
    t_current = nullptr;
    freerdp_context_free(instance);
    freerdp_free(instance);
    t_certificate = {};

    if (retry_legacy_tls) {
      legacy_tls = true;
      continue;
    }
    break;
  }

  impl->running = false;
  // Keep the last failure visible to the UI instead of replacing it with a
  // generic disconnected state right after it was reported.
  if (!failed) {
    NotifyState(impl, RdpEngine::State::kDisconnected, "");
  }
}

}  // namespace

RdpEngine::RdpEngine() : impl_(std::make_unique<RdpEngineImpl>()) {}

RdpEngine::~RdpEngine() { Stop(); }

void RdpEngine::SetCallbacks(StateCallback on_state, FrameCallback on_frame) {
  impl_->on_state = std::move(on_state);
  impl_->on_frame = std::move(on_frame);
}

void RdpEngine::SetClipboardCallback(ClipboardCallback on_clipboard) {
  impl_->on_clipboard = std::move(on_clipboard);
}

void RdpEngine::SetClipboardText(const std::string& utf8_text) {
  std::lock_guard<std::mutex> lock(impl_->clipboard_mutex);
  impl_->clipboard_text = utf8_text;
  impl_->clipboard_pending = true;
  if (impl_->clipboard_event != nullptr) {
    SetEvent(static_cast<HANDLE>(impl_->clipboard_event));
  }
}

bool RdpEngine::Start(const Config& config) {
  if (impl_->running.load()) {
    return false;
  }
  if (impl_->thread.joinable()) {
    // Do not reuse the engine while a previously detached worker still owns
    // the FreeRDP context.
    if (!impl_->finished.load()) return false;
    impl_->thread.join();
  }

  impl_->config = config;
  {
    std::lock_guard<std::mutex> lock(impl_->frame_mutex);
    impl_->has_frame = false;
    impl_->width = 0;
    impl_->height = 0;
  }
  {
    // Re-announce the last local clipboard after a reconnect.
    std::lock_guard<std::mutex> lock(impl_->clipboard_mutex);
    impl_->clipboard_pending = !impl_->clipboard_text.empty();
  }
  impl_->running = true;
  impl_->finished = false;
  impl_->thread = std::thread(RunEngine, impl_);
  return true;
}

void RdpEngine::Stop() {
  impl_->running = false;

  freerdp* instance = nullptr;
  {
    std::lock_guard<std::mutex> lock(impl_->instance_mutex);
    instance = impl_->instance;
    if (instance != nullptr && instance->context != nullptr) {
      freerdp_abort_connect_context(instance->context);
    }
  }

  if (impl_->thread.joinable()) {
    // Joining a handshake that ignores the abort would freeze the GTK thread
    // while the window closes. Give it a short grace period, then let the
    // worker finish on its own: impl_ is shared, so it stays alive.
    const auto deadline =
        std::chrono::steady_clock::now() + std::chrono::seconds(2);
    while (!impl_->finished.load() &&
           std::chrono::steady_clock::now() < deadline) {
      std::this_thread::sleep_for(std::chrono::milliseconds(20));
    }
    if (impl_->finished.load()) {
      impl_->thread.join();
    } else {
      impl_->thread.detach();
    }
  }
}

bool RdpEngine::IsRunning() const { return impl_->running.load(); }

bool RdpEngine::CopyFrame(uint8_t* destination, uint32_t width,
                          uint32_t height) {
  if (destination == nullptr || width == 0 || height == 0) {
    return false;
  }

  std::lock_guard<std::mutex> lock(impl_->frame_mutex);
  if (!impl_->has_frame || impl_->width == 0 || impl_->height == 0 ||
      impl_->frame.empty()) {
    return false;
  }

  if (width == impl_->width && height == impl_->height) {
    std::memcpy(destination, impl_->frame.data(), impl_->frame.size());
    return true;
  }

  // Scaling copies whole RGBA pixels: one 32-bit assignment per pixel
  // instead of a memcpy call, which dominated CPU time at 1080p.
  const uint32_t* source = reinterpret_cast<const uint32_t*>(impl_->frame.data());
  uint32_t* target = reinterpret_cast<uint32_t*>(destination);
  for (uint32_t y = 0; y < height; ++y) {
    const uint32_t source_y = y * impl_->height / height;
    const uint32_t* source_row = source + source_y * impl_->width;
    uint32_t* target_row = target + static_cast<size_t>(y) * width;
    for (uint32_t x = 0; x < width; ++x) {
      target_row[x] = source_row[x * impl_->width / width];
    }
  }
  return true;
}

bool RdpEngine::GetFrameSize(uint32_t* width, uint32_t* height) const {
  std::lock_guard<std::mutex> lock(impl_->frame_mutex);
  if (!impl_->has_frame || impl_->width == 0 || impl_->height == 0) {
    return false;
  }
  if (width != nullptr) *width = impl_->width;
  if (height != nullptr) *height = impl_->height;
  return true;
}

void RdpEngine::SendMouse(uint16_t flags, uint16_t x, uint16_t y) {
  std::lock_guard<std::mutex> lock(impl_->instance_mutex);
  freerdp* instance = impl_->instance;
  if (instance == nullptr || instance->context == nullptr ||
      instance->context->input == nullptr) {
    return;
  }
  freerdp_input_send_mouse_event(instance->context->input, flags, x, y);
}

void RdpEngine::SendKey(uint16_t flags, uint8_t scancode) {
  std::lock_guard<std::mutex> lock(impl_->instance_mutex);
  freerdp* instance = impl_->instance;
  if (instance == nullptr || instance->context == nullptr ||
      instance->context->input == nullptr) {
    return;
  }
  freerdp_input_send_keyboard_event(instance->context->input, flags, scancode);
}

void RdpEngine::SendUnicode(uint16_t flags, uint16_t codepoint) {
  std::lock_guard<std::mutex> lock(impl_->instance_mutex);
  freerdp* instance = impl_->instance;
  if (instance == nullptr || instance->context == nullptr ||
      instance->context->input == nullptr) {
    return;
  }
  freerdp_input_send_unicode_keyboard_event(instance->context->input, flags,
                                            codepoint);
}

#else  // MEDLINK_HAVE_FREERDP

RdpEngine::RdpEngine() : impl_(std::make_unique<RdpEngineImpl>()) {}

RdpEngine::~RdpEngine() = default;

void RdpEngine::SetCallbacks(StateCallback on_state, FrameCallback on_frame) {
  impl_->on_state = std::move(on_state);
  impl_->on_frame = std::move(on_frame);
}

void RdpEngine::SetClipboardCallback(ClipboardCallback on_clipboard) {
  impl_->on_clipboard = std::move(on_clipboard);
}

void RdpEngine::SetClipboardText(const std::string& utf8_text) {
  (void)utf8_text;
}

bool RdpEngine::Start(const Config& config) {
  impl_->config = config;
  if (impl_->on_state) {
    impl_->on_state(State::kFailed,
                    "El motor RDP embebido no está disponible. Recompila con "
                    "freerdp3-dev y libwinpr3-dev instalados.");
  }
  return false;
}

void RdpEngine::Stop() {}

bool RdpEngine::IsRunning() const { return false; }

bool RdpEngine::CopyFrame(uint8_t* destination, uint32_t width,
                          uint32_t height) {
  (void)destination;
  (void)width;
  (void)height;
  return false;
}

bool RdpEngine::GetFrameSize(uint32_t* width, uint32_t* height) const {
  (void)width;
  (void)height;
  return false;
}

void RdpEngine::SendMouse(uint16_t flags, uint16_t x, uint16_t y) {
  (void)flags;
  (void)x;
  (void)y;
}

void RdpEngine::SendKey(uint16_t flags, uint8_t scancode) {
  (void)flags;
  (void)scancode;
}

void RdpEngine::SendUnicode(uint16_t flags, uint16_t codepoint) {
  (void)flags;
  (void)codepoint;
}

#endif  // MEDLINK_HAVE_FREERDP

}  // namespace medlink
