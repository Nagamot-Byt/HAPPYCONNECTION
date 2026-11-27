// E2E protocol and addin tests for the embedded FreeRDP 3 engine.
//
// Uses a local X.224 + TLS (libssl.so.3) responder with freshly generated X.509
// certificates to verify:
// 1. Audio (rdpsnd sys:medlink) and clipboard (cliprdr) addin provider chaining.
// 2. Unknown server certificate detection (State::kCertificate + fingerprint).
// 3. TOFU trusted_fingerprint acceptance across TLS negotiation.
// 4. Certificate rotation rejection (new fingerprint != trusted_fingerprint).
// 5. ignore_certificate session-only acceptance.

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

#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wdeprecated-declarations"
#include <freerdp/addin.h>
#include <freerdp/channels/channels.h>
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
    return tls_server_method && ctx_new && ctx_free && use_cert && use_key &&
           ssl_new && ssl_free && set_fd && accept && shutdown;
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

// Spins up a single-connection X.224 + TLS server presenting `cert_path` /
// `key_path`, runs RdpEngine with `config` (overriding port), and captures the
// terminal state and whether SSL_accept succeeded.
bool RunTlsAttempt(const OpenSslApi& ssl_api,
                   const std::string& cert_path,
                   const std::string& key_path,
                   medlink::RdpEngine::Config config,
                   TlsAttemptOutcome* outcome) {
  void* ctx = ssl_api.ctx_new(ssl_api.tls_server_method());
  if (ctx == nullptr) return false;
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
  std::thread server([&]() {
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
          }
          ssl_api.ssl_free(ssl);
        }
      }
    }
    ::close(client);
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

  std::filesystem::remove_all(temp_dir);
  if (!ok) return 1;
  std::printf("ALL E2E CHECKS PASSED\n");
  return 0;
}
