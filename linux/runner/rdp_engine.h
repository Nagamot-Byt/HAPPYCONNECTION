#ifndef RDP_ENGINE_H_
#define RDP_ENGINE_H_

#include <cstdint>
#include <functional>
#include <memory>
#include <string>

namespace medlink {

struct RdpEngineImpl;

/// Embedded FreeRDP client engine.
///
/// Runs a FreeRDP connection on a dedicated thread, keeps the latest frame in
/// RGBA format and exposes input helpers. The engine is intentionally free of
/// Flutter types so it can be reused by other frontends.
class RdpEngine {
 public:
  enum class State {
    kDisconnected,
    kConnecting,
    kConnected,
    kCertificate,
    kFailed,
  };

  using StateCallback = std::function<void(State, const std::string&)>;
  using FrameCallback = std::function<void()>;
  /// Receives UTF-8 text copied on the remote desktop.
  using ClipboardCallback = std::function<void(const std::string&)>;

  struct Config {
    std::string host;
    std::string username;
    std::string password;
    std::string domain;
    uint16_t port = 3389;
    uint32_t width = 1280;
    uint32_t height = 720;
    bool ignore_certificate = false;
    /// Fingerprint accepted previously by the user for this endpoint. When it
    /// matches the server certificate the connection proceeds without asking.
    std::string trusted_fingerprint;
  };

  RdpEngine();
  ~RdpEngine();

  RdpEngine(const RdpEngine&) = delete;
  RdpEngine& operator=(const RdpEngine&) = delete;

  // The engine state is reference-counted so Stop() can detach a worker that
  // is stuck in a FreeRDP handshake without freeing memory it still uses.
  void SetCallbacks(StateCallback on_state, FrameCallback on_frame);

  /// Registers the sink for remote clipboard text (UTF-8, never null).
  void SetClipboardCallback(ClipboardCallback on_clipboard);

  /// Publishes local clipboard text (UTF-8) to the remote session. Safe to
  /// call from any thread; the announcement is sent from the RDP thread.
  void SetClipboardText(const std::string& utf8_text);

  /// Starts a connection. Returns false when a session is already running or
  /// when the embedded FreeRDP backend was not compiled in.
  bool Start(const Config& config);

  /// Stops the current session and joins the worker thread.
  void Stop();

  bool IsRunning() const;

  /// Copies the latest frame into `destination` as RGBA, scaling it to the
  /// requested size. Returns false when no frame is available yet.
  bool CopyFrame(uint8_t* destination, uint32_t width, uint32_t height);

  /// Reports the current frame size (0x0 when no frame is available).
  bool GetFrameSize(uint32_t* width, uint32_t* height) const;

  void SendMouse(uint16_t flags, uint16_t x, uint16_t y);
  void SendKey(uint16_t flags, uint8_t scancode);
  void SendUnicode(uint16_t flags, uint16_t codepoint);

 private:
  std::shared_ptr<RdpEngineImpl> impl_;
};

const char* RdpStateName(RdpEngine::State state);

}  // namespace medlink

#endif  // RDP_ENGINE_H_
