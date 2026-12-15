// E2E protocol and addin tests for the embedded FreeRDP 3 engine.
//
// Uses a local X.224 + TLS (libssl.so.3) responder with freshly generated X.509
// certificates to verify:
// 1. Audio (rdpsnd sys:medlink) and clipboard (cliprdr) addin provider chaining.
// 2. Unknown server certificate detection (State::kCertificate + fingerprint).
// 3. TOFU trusted_fingerprint acceptance across TLS negotiation.
// 4. Certificate rotation rejection (new fingerprint != trusted_fingerprint).
// 5. ignore_certificate session-only acceptance.
// 6. Automatic fallback to legacy TLS for TLS 1.0-only servers.
// 7. Full RDP session handshake with an in-process FreeRDP server: validates
//    credentials received by the server and the engine's kConnected state.
// 8. Rejected credentials: the server denies the connection and the engine
//    reports kFailed with the server error message.

#include <arpa/inet.h>
#include <dlfcn.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <string>
#include <thread>
#include <vector>

#include <winpr/ssl.h>
#include <winpr/synch.h>

#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
#include <freerdp/addin.h>
#include <freerdp/channels/channels.h>
#include <freerdp/crypto/certificate.h>
#include <freerdp/crypto/privatekey.h>
#include <freerdp/error.h>
#include <freerdp/freerdp.h>
#include <freerdp/listener.h>
#include <freerdp/peer.h>
#pragma GCC diagnostic pop

#include "rdp_audio.h"
#include "rdp_engine.h"

namespace {

constexpr char kLoopback[] = "127.0.0.1";
constexpr int kSslFiletypePem = 1;

struct OpenSslApi {
  using Method = const void* (*)();
  using CtxNew = void* (*)(const void*);
  using CtxFree = void (*)(void*);
  using UseCert = int (*)(void*, const char*, int);
  using UseKey = int (*)(void*, const char*, int);
  using SslNew = void* (*)(void*);
  using SslFree = void (*)(void*);
  using SetFd = int (*)(void*, int);
  using Accept = int (*)(void*);
  using Shutdown = int (*)(void*);
  using CtxCtrl = int (*)(void*, int, long, void*);
  using SetCipherList = int (*)(void*, const char*);

  void* handle = nullptr;
  Method tls_server_method = nullptr;
  CtxNew ctx_new = nullptr;
  CtxFree ctx_free = nullptr;
  UseCert use_cert = nullptr;
  UseKey use_key = nullptr;
  SslNew ssl_new = nullptr;
  SslFree ssl_free = nullptr;
  SetFd set_fd = nullptr;
  Accept accept = nullptr;
  Shutdown shutdown = nullptr;
  CtxCtrl ctx_ctrl = nullptr;
  SetCipherList set_cipher_list = nullptr;

  bool Load() {
    handle = dlopen("libssl.so.3", RTLD_NOW | RTLD_LOCAL);
    if (handle == nullptr) return false;
    auto sym = [this](const char* name) { return dlsym(handle, name); };
    tls_server_method = reinterpret_cast<Method>(sym("TLS_server_method"));
    ctx_new = reinterpret_cast<CtxNew>(sym("SSL_CTX_new"));
    ctx_free = reinterpret_cast<CtxFree>(sym("SSL_CTX_free"));
    use_cert = reinterpret_cast<UseCert>(sym("SSL_CTX_use_certificate_file"));
    use_key = reinterpret_cast<UseKey>(sym("SSL_CTX_use_PrivateKey_file"));
    ssl_new = reinterpret_cast<SslNew>(sym("SSL_new"));
    ssl_free = reinterpret_cast<SslFree>(sym("SSL_free"));
    set_fd = reinterpret_cast<SetFd>(sym("SSL_set_fd"));
    accept = reinterpret_cast<Accept>(sym("SSL_accept"));
    shutdown = reinterpret_cast<Shutdown>(sym("SSL_shutdown"));
    ctx_ctrl = reinterpret_cast<CtxCtrl>(sym("SSL_CTX_ctrl"));
    set_cipher_list =
        reinterpret_cast<SetCipherList>(sym("SSL_CTX_set_cipher_list"));
    return tls_server_method && ctx_new && ctx_free && use_cert && use_key &&
           ssl_new && ssl_free && set_fd && accept && shutdown && ctx_ctrl &&
           set_cipher_list;
  }

  ~OpenSslApi() {
    if (handle != nullptr) dlclose(handle);
  }
};

bool GenerateSelfSignedCert(const std::string& cert_path,
                            const std::string& key_path,
                            const char* cn) {
  pid_t pid = ::fork();
  if (pid < 0) return false;
  if (pid == 0) {
    const std::string subj = std::string("/CN=") + cn;
    ::execl("/usr/bin/openssl", "openssl", "req", "-x509", "-newkey",
            "rsa:2048", "-nodes", "-keyout", key_path.c_str(), "-out",
            cert_path.c_str(), "-days", "1", "-subj", subj.c_str(), nullptr);
    ::_exit(127);
  }
  int status = 0;
  if (::waitpid(pid, &status, 0) < 0) return false;
  return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

bool CreateLoopbackListener(int* listen_fd, uint16_t* port) {
  const int fd = ::socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) return false;
  int reuse = 1;
  ::setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));

  sockaddr_in addr{};
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = ::htonl(INADDR_LOOPBACK);
  addr.sin_port = 0;
  if (::bind(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0 ||
      ::listen(fd, 8) != 0) {
    ::close(fd);
    return false;
  }
  socklen_t len = sizeof(addr);
  if (::getsockname(fd, reinterpret_cast<sockaddr*>(&addr), &len) != 0) {
    ::close(fd);
    return false;
  }
  *listen_fd = fd;
  *port = ntohs(addr.sin_port);
  return true;
}

struct TlsAttemptOutcome {
  medlink::RdpEngine::State terminal_state =
      medlink::RdpEngine::State::kDisconnected;
  bool saw_certificate = false;
  bool saw_connected = false;
  std::string fingerprint;
  bool tls_accepted = false;
};

struct FullSessionOutcome {
  medlink::RdpEngine::State terminal_state =
      medlink::RdpEngine::State::kDisconnected;
  bool saw_connected = false;
  bool server_received_credentials = false;
  bool server_post_connect = false;
  bool server_activated = false;
  std::string failure_message;
  std::string username;
  std::string password;
  std::string domain;
};

struct FullServerState {
  std::string cert_path;
  std::string key_path;
  bool reject_credentials = false;
  std::atomic<bool> stop{false};
  std::atomic<bool> credentials_received{false};
  std::atomic<bool> rejected{false};
  std::atomic<bool> post_connect{false};
  std::atomic<bool> activated{false};
  std::string username;
  std::string password;
  std::string domain;
};

const char* SettingString(rdpSettings* settings, FreeRDP_Settings_Keys_String key) {
  const char* value = freerdp_settings_get_string(settings, key);
  return value != nullptr ? value : "";
}

void CaptureCredentials(freerdp_peer* client, FullServerState* state) {
  rdpSettings* settings = client->context->settings;
  state->username = SettingString(settings, FreeRDP_Username);
  state->password = SettingString(settings, FreeRDP_Password);
  state->domain = SettingString(settings, FreeRDP_Domain);
  state->credentials_received.store(true);
}

BOOL OnPeerPostConnect(freerdp_peer* client) {
  auto* state = static_cast<FullServerState*>(client->ContextExtra);
  if (state == nullptr) return FALSE;
  CaptureCredentials(client, state);
  state->post_connect.store(true);
  return TRUE;
}

// Rejects after the Client Info PDU has been parsed, before capabilities
// activation, so the client fails instead of briefly reaching connected.
BOOL OnPeerReachedState(freerdp_peer* client, CONNECTION_STATE connection_state) {
  auto* state = static_cast<FullServerState*>(client->ContextExtra);
  if (state == nullptr || !state->reject_credentials) return TRUE;
  if (connection_state != CONNECTION_STATE_CONNECT_TIME_AUTO_DETECT_REQUEST) {
    return TRUE;
  }
  CaptureCredentials(client, state);
  state->rejected.store(true);
  freerdp_set_error_info(client->context->rdp, ERRINFO_SERVER_DENIED_CONNECTION);
  freerdp_send_error_info(client->context->rdp);
  // Keep the transport alive so the client receives the Error Info PDU and
  // reports the server rejection instead of a generic transport failure.
  return TRUE;
}

BOOL OnPeerActivate(freerdp_peer* client) {
  auto* state = static_cast<FullServerState*>(client->ContextExtra);
  if (state == nullptr) return FALSE;
  state->activated.store(true);
  return TRUE;
}

// Processes a single RDP client connection through FreeRDP's own server stack
// (MCS, security exchange, client info, capability activation) until the
// client disconnects or the test requests shutdown.
void ServePeer(freerdp_peer* client, FullServerState* state) {
  client->ContextExtra = state;
  if (!freerdp_peer_context_new(client)) {
    freerdp_peer_free(client);
    return;
  }

  rdpSettings* settings = client->context->settings;
  bool ready = settings != nullptr;
  if (ready) {
    rdpPrivateKey* key =
        freerdp_key_new_from_file_enc(state->key_path.c_str(), nullptr);
    rdpCertificate* cert =
        freerdp_certificate_new_from_file(state->cert_path.c_str());
    ready = key != nullptr && cert != nullptr &&
            freerdp_settings_set_pointer_len(settings, FreeRDP_RdpServerRsaKey,
                                             key, 1) &&
            freerdp_settings_set_pointer_len(
                settings, FreeRDP_RdpServerCertificate, cert, 1) &&
            freerdp_settings_set_bool(settings, FreeRDP_RdpSecurity, TRUE) &&
            freerdp_settings_set_bool(settings, FreeRDP_TlsSecurity, TRUE) &&
            freerdp_settings_set_bool(settings, FreeRDP_NlaSecurity, FALSE) &&
            freerdp_settings_set_bool(settings, FreeRDP_ExtSecurity, FALSE) &&
            freerdp_settings_set_uint32(
                settings, FreeRDP_EncryptionLevel,
                ENCRYPTION_LEVEL_CLIENT_COMPATIBLE) &&
            freerdp_settings_set_bool(settings, FreeRDP_SuppressOutput, TRUE) &&
            freerdp_settings_set_bool(settings, FreeRDP_SupportErrorInfoPdu,
                                      TRUE) &&
            freerdp_settings_set_uint32(settings, FreeRDP_ColorDepth, 32);
  }

  if (ready) {
    client->ReachedState = OnPeerReachedState;
    client->PostConnect = OnPeerPostConnect;
    client->Activate = OnPeerActivate;
    ready = client->Initialize(client) == TRUE;
  }

  if (ready) {
    while (!state->stop.load()) {
      HANDLE handles[16] = {};
      const DWORD count = client->GetEventHandles(client, handles, 16);
      if (count == 0) break;
      const DWORD status =
          WaitForMultipleObjects(count, handles, FALSE, 100);
      if (status == WAIT_TIMEOUT) continue;
      if (status == WAIT_FAILED) break;
      if (client->CheckFileDescriptor(client) != TRUE) break;
    }
    if (client->Disconnect != nullptr) client->Disconnect(client);
  }

  freerdp_peer_context_free(client);
  freerdp_peer_free(client);
}

BOOL OnPeerAccepted(freerdp_listener* instance, freerdp_peer* client) {
  auto* state = static_cast<FullServerState*>(instance->info);
  if (state != nullptr) ServePeer(client, state);
  return TRUE;
}

bool RunFullRdpSession(const std::string& cert_path,
                       const std::string& key_path,
                       const std::string& trusted_fingerprint,
                       bool reject_credentials,
                       FullSessionOutcome* outcome) {
  static const bool ssl_initialized =
      winpr_InitializeSSL(WINPR_SSL_INIT_DEFAULT) != 0;
  if (!ssl_initialized) return false;

  int listen_fd = -1;
  uint16_t port = 0;
  if (!CreateLoopbackListener(&listen_fd, &port)) return false;

  freerdp_listener* listener = freerdp_listener_new();
  if (listener == nullptr) {
    ::close(listen_fd);
    return false;
  }
  FullServerState state;
  state.cert_path = cert_path;
  state.key_path = key_path;
  state.reject_credentials = reject_credentials;
  listener->info = &state;
  listener->PeerAccepted = OnPeerAccepted;
  if (!listener->OpenFromSocket(listener, listen_fd)) {
    listener->Close(listener);
    freerdp_listener_free(listener);
    ::close(listen_fd);
    return false;
  }

  std::thread server([&]() {
    while (!state.stop.load()) {
      HANDLE handles[16] = {};
      const DWORD count = listener->GetEventHandles(listener, handles, 16);
      if (count == 0) break;
      const DWORD status =
          WaitForMultipleObjects(count, handles, FALSE, 100);
      if (status == WAIT_TIMEOUT) continue;
      if (status == WAIT_FAILED) break;
      if (listener->CheckFileDescriptor(listener) != TRUE) break;
    }
  });

  medlink::RdpEngine engine;
  std::atomic<bool> done{false};
  engine.SetCallbacks(
      [&](medlink::RdpEngine::State s, const std::string& message) {
        if (s == medlink::RdpEngine::State::kConnected) {
          outcome->saw_connected = true;
        }
        const bool terminal = s == medlink::RdpEngine::State::kConnected ||
                              s == medlink::RdpEngine::State::kFailed ||
                              s == medlink::RdpEngine::State::kDisconnected ||
                              s == medlink::RdpEngine::State::kCertificate;
        if (!terminal) return;
        bool expected = false;
        if (done.compare_exchange_strong(expected, true)) {
          outcome->terminal_state = s;
          if (s == medlink::RdpEngine::State::kFailed) {
            outcome->failure_message = message;
          }
        }
      },
      []() {});

  medlink::RdpEngine::Config config;
  config.host = kLoopback;
  config.port = port;
  config.username = "audit";
  config.password = "s3creta";
  config.domain = "HOSPITAL";
  config.trusted_fingerprint = trusted_fingerprint;
  if (!engine.Start(config)) {
    state.stop.store(true);
    server.join();
    listener->Close(listener);
    freerdp_listener_free(listener);
    return false;
  }

  const auto deadline =
      std::chrono::steady_clock::now() + std::chrono::seconds(15);
  while (!done.load() && std::chrono::steady_clock::now() < deadline) {
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
  }

  engine.Stop();
  state.stop.store(true);
  server.join();
  listener->Close(listener);
  freerdp_listener_free(listener);

  outcome->server_received_credentials = state.credentials_received.load();
  outcome->server_post_connect = state.post_connect.load();
  outcome->server_activated = state.activated.load();
  outcome->username = state.username;
  outcome->password = state.password;
  outcome->domain = state.domain;
  return done.load();
}

// Spins up a single-connection X.224 + TLS server presenting `cert_path` /
// `key_path`, runs RdpEngine with `config` (overriding port), and captures the
// terminal state and whether SSL_accept succeeded.
bool RunTlsAttempt(const OpenSslApi& ssl_api,
                   const std::string& cert_path,
                   const std::string& key_path,
                   medlink::RdpEngine::Config config,
                   TlsAttemptOutcome* outcome, bool legacy_server = false) {
  void* ctx = ssl_api.ctx_new(ssl_api.tls_server_method());
  if (ctx == nullptr) return false;
  if (legacy_server) {
    // Restrict the mock server to TLS 1.0 so the engine must fall back from
    // its default TLS 1.2 minimum to complete the handshake.
    // SSL_CTRL_SET_MIN_PROTO_VERSION = 123, SSL_CTRL_SET_MAX_PROTO_VERSION = 124
    if (ssl_api.ctx_ctrl(ctx, 123, 0x0301, nullptr) != 1 ||
        ssl_api.ctx_ctrl(ctx, 124, 0x0301, nullptr) != 1 ||
        ssl_api.set_cipher_list(ctx, "ALL:@SECLEVEL=0") != 1) {
      ssl_api.ctx_free(ctx);
      return false;
    }
  }
  if (ssl_api.use_cert(ctx, cert_path.c_str(), kSslFiletypePem) != 1 ||
      ssl_api.use_key(ctx, key_path.c_str(), kSslFiletypePem) != 1) {
    ssl_api.ctx_free(ctx);
    return false;
  }

  int listen_fd = -1;
  uint16_t port = 0;
  if (!CreateLoopbackListener(&listen_fd, &port)) {
    ssl_api.ctx_free(ctx);
    return false;
  }

  std::atomic<bool> tls_accepted{false};
  const int max_connections = legacy_server ? 2 : 1;
  std::thread server([&]() {
    for (int attempt = 0; attempt < max_connections; ++attempt) {
      fd_set readfds;
      FD_ZERO(&readfds);
      FD_SET(listen_fd, &readfds);
      timeval tv{10, 0};
      if (::select(listen_fd + 1, &readfds, nullptr, nullptr, &tv) <= 0) {
        return;
      }
      const int client = ::accept(listen_fd, nullptr, nullptr);
      if (client < 0) return;

      // Read X.224 Connection Request (TPKT).
      uint8_t req[512] = {};
      const ssize_t n = ::recv(client, req, sizeof(req), 0);
      if (n >= 11 && req[0] == 0x03) {
        // Send X.224 Connection Confirm selecting PROTOCOL_SSL (0x01).
        const uint8_t cc_rsp[19] = {
            0x03, 0x00, 0x00, 0x13,  // TPKT length 19
            0x0E, 0xD0, 0x00, 0x00,  // X.224 CC
            0x12, 0x34, 0x00,        // SRC-REF + class 0
            0x02, 0x00, 0x08, 0x00,  // RDP_NEG_RSP len 8
            0x01, 0x00, 0x00, 0x00   // PROTOCOL_SSL
        };
        const ssize_t sent = ::send(client, cc_rsp, sizeof(cc_rsp), 0);
        if (sent == sizeof(cc_rsp)) {
          void* ssl = ssl_api.ssl_new(ctx);
          if (ssl != nullptr) {
            ssl_api.set_fd(ssl, client);
            if (ssl_api.accept(ssl) == 1) {
              tls_accepted.store(true);
              ssl_api.shutdown(ssl);
              ssl_api.ssl_free(ssl);
              ::close(client);
              return;
            }
            ssl_api.ssl_free(ssl);
          }
        }
      }
      ::close(client);
    }
  });

  medlink::RdpEngine engine;
  std::atomic<bool> done{false};
  engine.SetCallbacks(
      [&](medlink::RdpEngine::State state, const std::string& msg) {
        if (state == medlink::RdpEngine::State::kCertificate) {
          outcome->saw_certificate = true;
          outcome->fingerprint = msg;
          outcome->terminal_state = state;
          done.store(true);
        } else if (state == medlink::RdpEngine::State::kConnected) {
          outcome->saw_connected = true;
          outcome->terminal_state = state;
          done.store(true);
        } else if (state == medlink::RdpEngine::State::kFailed ||
                   state == medlink::RdpEngine::State::kDisconnected) {
          outcome->terminal_state = state;
          done.store(true);
        }
      },
      []() {});

  config.host = kLoopback;
  config.port = port;
  config.username = "audit";
  config.password = "audit";
  if (!engine.Start(config)) {
    ::close(listen_fd);
    server.join();
    ssl_api.ctx_free(ctx);
    return false;
  }

  const auto deadline =
      std::chrono::steady_clock::now() + std::chrono::seconds(10);
  while (!done.load() && std::chrono::steady_clock::now() < deadline) {
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
  }

  engine.Stop();
  ::close(listen_fd);
  server.join();
  ssl_api.ctx_free(ctx);

  outcome->tls_accepted = tls_accepted.load();
  return done.load();
}

bool TestAudioAndClipboardAddinChain() {
  medlink::RegisterAudioBackend();
  // Calling a second time simulates a reconnect and must preserve both addins.
  medlink::RegisterAudioBackend();

  auto provider = freerdp_get_current_addin_provider();
  if (provider == nullptr) {
    std::fprintf(stderr, "FAIL: addin provider is null\n");
    return false;
  }
  if (provider("rdpsnd", "medlink", nullptr, 0) == nullptr) {
    std::fprintf(stderr, "FAIL: rdpsnd sys:medlink addin not registered\n");
    return false;
  }
  if (provider("cliprdr", nullptr, nullptr, 0) == nullptr) {
    std::fprintf(stderr, "FAIL: cliprdr static addin lost after chaining\n");
    return false;
  }
  return true;
}

}  // namespace

int main() {
  if (!TestAudioAndClipboardAddinChain()) return 1;
  std::printf("PASS: TestAudioAndClipboardAddinChain\n");

  OpenSslApi ssl_api;
  if (!ssl_api.Load()) {
    std::fprintf(stderr, "FAIL: could not load libssl.so.3\n");
    return 1;
  }

  const auto temp_dir =
      std::filesystem::temp_directory_path() /
      ("medlink_e2e_" + std::to_string(::getpid()));
  std::filesystem::create_directories(temp_dir);
  const std::string cert_a = (temp_dir / "certA.pem").string();
  const std::string key_a = (temp_dir / "keyA.pem").string();
  const std::string cert_b = (temp_dir / "certB.pem").string();
  const std::string key_b = (temp_dir / "keyB.pem").string();

  bool ok = true;
  if (!GenerateSelfSignedCert(cert_a, key_a, "rdp-a.medlink.local") ||
      !GenerateSelfSignedCert(cert_b, key_b, "rdp-b.medlink.local")) {
    std::fprintf(stderr, "FAIL: openssl cert generation failed\n");
    std::filesystem::remove_all(temp_dir);
    return 1;
  }

  // 1. Unknown cert -> prompts with SHA-256 fingerprint.
  TlsAttemptOutcome unknown_out;
  medlink::RdpEngine::Config cfg_unknown;
  if (!RunTlsAttempt(ssl_api, cert_a, key_a, cfg_unknown, &unknown_out) ||
      !unknown_out.saw_certificate || unknown_out.fingerprint.empty() ||
      unknown_out.saw_connected) {
    std::fprintf(stderr,
                 "FAIL: expected kCertificate with fingerprint on unknown cert\n");
    ok = false;
  } else {
    std::printf("PASS: TestTlsUnknownCertificate (fp=%s)\n",
                unknown_out.fingerprint.c_str());
  }

  // 2. Trusted TOFU fingerprint -> passes TLS verification without prompt.
  TlsAttemptOutcome trusted_out;
  medlink::RdpEngine::Config cfg_trusted;
  cfg_trusted.trusted_fingerprint = unknown_out.fingerprint;
  if (!RunTlsAttempt(ssl_api, cert_a, key_a, cfg_trusted, &trusted_out) ||
      trusted_out.saw_certificate || !trusted_out.tls_accepted) {
    std::fprintf(stderr,
                 "FAIL: expected trusted TOFU cert to pass TLS handshake\n");
    ok = false;
  } else {
    std::printf("PASS: TestTlsTrustedFingerprintAccepted\n");
  }

  // 3. Rotated server cert (certB) with trusted certA -> prompts with certB fp.
  TlsAttemptOutcome rotated_out;
  medlink::RdpEngine::Config cfg_rotated;
  cfg_rotated.trusted_fingerprint = unknown_out.fingerprint;
  if (!RunTlsAttempt(ssl_api, cert_b, key_b, cfg_rotated, &rotated_out) ||
      !rotated_out.saw_certificate || rotated_out.fingerprint.empty() ||
      rotated_out.fingerprint == unknown_out.fingerprint) {
    std::fprintf(stderr,
                 "FAIL: expected rotated cert to trigger kCertificate with new fp\n");
    ok = false;
  } else {
    std::printf("PASS: TestTlsRotatedCertificate (new_fp=%s)\n",
                rotated_out.fingerprint.c_str());
  }

  // 4. ignore_certificate = true -> accepts untrusted/rotated cert for session.
  TlsAttemptOutcome ignored_out;
  medlink::RdpEngine::Config cfg_ignored;
  cfg_ignored.ignore_certificate = true;
  if (!RunTlsAttempt(ssl_api, cert_b, key_b, cfg_ignored, &ignored_out) ||
      ignored_out.saw_certificate || !ignored_out.tls_accepted) {
    std::fprintf(stderr,
                 "FAIL: expected ignore_certificate to pass TLS handshake\n");
    ok = false;
  } else {
    std::printf("PASS: TestTlsIgnoreCertificate\n");
  }

  // 5. TLS 1.0-only server -> automatic legacy TLS retry completes handshake.
  TlsAttemptOutcome legacy_out;
  medlink::RdpEngine::Config cfg_legacy;
  cfg_legacy.ignore_certificate = true;
  if (!RunTlsAttempt(ssl_api, cert_a, key_a, cfg_legacy, &legacy_out,
                     /*legacy_server=*/true) ||
      legacy_out.saw_certificate || !legacy_out.tls_accepted) {
    std::fprintf(stderr,
                 "FAIL: expected legacy TLS server to pass after retry\n");
    ok = false;
  } else {
    std::printf("PASS: TestLegacyTlsFallback\n");
  }

  // 6. Full RDP session: server receives credentials and client reaches
  //    kConnected after completing the FreeRDP connection sequence.
  FullSessionOutcome session_out;
  const bool session_done = RunFullRdpSession(cert_a, key_a,
                                              unknown_out.fingerprint, false,
                                              &session_out);
  if (!session_done || !session_out.saw_connected ||
      session_out.terminal_state != medlink::RdpEngine::State::kConnected ||
      !session_out.server_received_credentials ||
      !session_out.server_post_connect || !session_out.server_activated ||
      session_out.username != "audit" || session_out.password != "s3creta" ||
      session_out.domain != "HOSPITAL") {
    std::fprintf(stderr,
                 "FAIL: full RDP session (connected=%d credentials=%d "
                 "post_connect=%d activated=%d user='%s' domain='%s' "
                 "password='%s')\n",
                 session_out.saw_connected ? 1 : 0,
                 session_out.server_received_credentials ? 1 : 0,
                 session_out.server_post_connect ? 1 : 0,
                 session_out.server_activated ? 1 : 0,
                 session_out.username.c_str(), session_out.domain.c_str(),
                 session_out.password.c_str());
    ok = false;
  } else {
    std::printf(
        "PASS: TestRdpSessionCredentialsAndConnected (user=%s domain=%s)\n",
        session_out.username.c_str(), session_out.domain.c_str());
  }

  // 7. Rejected credentials: the server receives the Client Info PDU, refuses
  //    the session before activation, and the engine must report kFailed with
  //    an error message (never kConnected).
  FullSessionOutcome rejected_out;
  const bool rejected_done = RunFullRdpSession(
      cert_a, key_a, unknown_out.fingerprint, true, &rejected_out);
  const char* expected_reject_message =
      freerdp_get_last_error_string(FREERDP_ERROR_CONNECT_TRANSPORT_FAILED);
  if (!rejected_done || rejected_out.saw_connected ||
      rejected_out.terminal_state != medlink::RdpEngine::State::kFailed ||
      !rejected_out.server_received_credentials ||
      rejected_out.server_activated || rejected_out.username != "audit" ||
      rejected_out.password != "s3creta" ||
      rejected_out.domain != "HOSPITAL" ||
      rejected_out.failure_message.empty() ||
      expected_reject_message == nullptr ||
      rejected_out.failure_message != expected_reject_message) {
    std::fprintf(stderr,
                 "FAIL: rejected credentials (connected=%d state_failed=%d "
                 "credentials=%d activated=%d message='%s' expected='%s')\n",
                 rejected_out.saw_connected ? 1 : 0,
                 rejected_out.terminal_state ==
                         medlink::RdpEngine::State::kFailed
                     ? 1
                     : 0,
                 rejected_out.server_received_credentials ? 1 : 0,
                 rejected_out.server_activated ? 1 : 0,
                 rejected_out.failure_message.c_str(),
                 expected_reject_message != nullptr ? expected_reject_message
                                                   : "");
    ok = false;
  } else {
    std::printf("PASS: TestRdpSessionRejectedCredentials (message=%s)\n",
                rejected_out.failure_message.c_str());
  }

  std::filesystem::remove_all(temp_dir);
  if (!ok) return 1;
  std::printf("ALL E2E CHECKS PASSED\n");
  return 0;
}
