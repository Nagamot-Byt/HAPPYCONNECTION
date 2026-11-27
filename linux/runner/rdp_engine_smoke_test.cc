// Smoke test for the embedded FreeRDP engine.
//
// It does not need an RDP server: it connects to a closed local port and checks
// that the engine reports the lifecycle, never claims to be connected, and that
// Stop() joins the worker thread without hanging.

#include <atomic>
#include <chrono>
#include <cstdio>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "rdp_engine.h"

namespace {

constexpr char kHost[] = "127.0.0.1";
constexpr uint16_t kClosedPort = 9;  // discard: nothing listens here.
constexpr auto kTimeout = std::chrono::seconds(15);

}  // namespace

int main() {
  medlink::RdpEngine engine;

  std::mutex mutex;
  std::vector<std::pair<medlink::RdpEngine::State, std::string>> states;
  std::atomic<bool> saw_connected{false};
  std::atomic<bool> saw_failure{false};

  engine.SetCallbacks(
      [&](medlink::RdpEngine::State state, const std::string& message) {
        {
          std::lock_guard<std::mutex> lock(mutex);
          states.emplace_back(state, message);
        }
        if (state == medlink::RdpEngine::State::kConnected) {
          saw_connected = true;
        }
        if (state == medlink::RdpEngine::State::kFailed ||
            state == medlink::RdpEngine::State::kCertificate) {
          saw_failure = true;
        }
      },
      []() {});

  medlink::RdpEngine::Config config;
  config.host = kHost;
  config.port = kClosedPort;
  config.username = "smoke";
  config.width = 800;
  config.height = 600;

  if (!engine.Start(config)) {
    std::fprintf(stderr, "FAIL: Start() rejected a fresh engine\n");
    return 1;
  }

  const auto deadline = std::chrono::steady_clock::now() + kTimeout;
  while (std::chrono::steady_clock::now() < deadline) {
    if (saw_failure.load()) break;
    std::this_thread::sleep_for(std::chrono::milliseconds(50));
  }

  engine.Stop();

  if (!saw_failure.load()) {
    std::fprintf(stderr, "FAIL: the engine never reported a failure\n");
    return 1;
  }
  if (saw_connected.load()) {
    std::fprintf(stderr, "FAIL: connected to a closed port\n");
    return 1;
  }
  if (engine.IsRunning()) {
    std::fprintf(stderr, "FAIL: the engine is still running after Stop()\n");
    return 1;
  }

  // Re-running on the same engine exercises addin provider preservation and
  // clean state reset across reconnects.
  saw_failure = false;
  saw_connected = false;
  if (!engine.Start(config)) {
    std::fprintf(stderr, "FAIL: Start() rejected a stopped engine on reconnect\n");
    return 1;
  }
  const auto reconnect_deadline = std::chrono::steady_clock::now() + kTimeout;
  while (std::chrono::steady_clock::now() < reconnect_deadline) {
    if (saw_failure.load()) break;
    std::this_thread::sleep_for(std::chrono::milliseconds(50));
  }
  engine.Stop();
  if (!saw_failure.load() || saw_connected.load() || engine.IsRunning()) {
    std::fprintf(stderr, "FAIL: second Start()/Stop() cycle behaved unexpectedly\n");
    return 1;
  }

  {
    std::lock_guard<std::mutex> lock(mutex);
    if (states.empty()) {
      std::fprintf(stderr, "FAIL: no state was reported\n");
      return 1;
    }
    std::printf("states:");
    for (const auto& entry : states) {
      std::printf(" %s", medlink::RdpStateName(entry.first));
      if (!entry.second.empty()) {
        std::printf("(%s)", entry.second.c_str());
      }
    }
    std::printf("\n");
  }

  std::printf("OK\n");
  return 0;
}
