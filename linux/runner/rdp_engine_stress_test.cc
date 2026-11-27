// Stress and functionality test suite for the embedded FreeRDP engine.
//
// Exercises concurrent engine instances, rapid Start/Stop reconnect cycles,
// stalled TCP tarpit handshakes (verifying Stop() never deadlocks), and
// concurrent input/clipboard traffic without requiring an external RDP server.

#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "rdp_audio.h"
#include "rdp_engine.h"

namespace {

constexpr char kLoopback[] = "127.0.0.1";
constexpr uint16_t kClosedPort = 9;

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
      ::listen(fd, 16) != 0) {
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

bool TestConcurrentAudioRegistration() {
  std::vector<std::thread> threads;
  threads.reserve(8);
  for (int i = 0; i < 8; ++i) {
    threads.emplace_back([]() { medlink::RegisterAudioBackend(); });
  }
  for (auto& t : threads) {
    t.join();
  }
  return true;
}

bool TestRapidReconnectCycles() {
  int listen_fd = -1;
  uint16_t port = 0;
  if (!CreateLoopbackListener(&listen_fd, &port)) {
    std::fprintf(stderr, "FAIL: could not bind loopback socket\n");
    return false;
  }

  std::atomic<bool> stop_server{false};
  std::thread server([&]() {
    while (!stop_server.load()) {
      fd_set readfds;
      FD_ZERO(&readfds);
      FD_SET(listen_fd, &readfds);
      timeval tv{0, 50000};
      const int ready = ::select(listen_fd + 1, &readfds, nullptr, nullptr, &tv);
      if (ready > 0) {
        const int client = ::accept(listen_fd, nullptr, nullptr);
        if (client >= 0) {
          // Close immediately to simulate a mid-handshake TCP reset.
          ::close(client);
        }
      }
    }
  });

  medlink::RdpEngine engine;
  std::atomic<int> callback_count{0};
  engine.SetCallbacks(
      [&](medlink::RdpEngine::State, const std::string&) {
        callback_count.fetch_add(1);
      },
      []() {});

  for (int cycle = 0; cycle < 10; ++cycle) {
    medlink::RdpEngine::Config config;
    config.host = kLoopback;
    config.port = (cycle % 2 == 0) ? port : kClosedPort;
    config.username = "stress";
    config.password = "pass";
    config.width = 1280;
    config.height = 720;

    if (!engine.Start(config)) {
      std::fprintf(stderr, "FAIL: Start() failed on cycle %d\n", cycle);
      stop_server = true;
      server.join();
      ::close(listen_fd);
      return false;
    }

    // Exercise concurrent input and clipboard calls during handshake.
    engine.SetClipboardText("Diagnóstico médico 🏥 ñáéíóú #" +
                            std::to_string(cycle));
    engine.SendMouse(0x0800, static_cast<uint16_t>(cycle * 10), 20);
    engine.SendKey(0, 0x1D);
    engine.SendKey(0x8000, 0x1D);
    engine.SendUnicode(0, 0x00F1);  // ñ

    uint32_t w = 0;
    uint32_t h = 0;
    if (engine.GetFrameSize(&w, &h)) {
      std::fprintf(stderr, "FAIL: unexpected frame before connect\n");
      stop_server = true;
      server.join();
      ::close(listen_fd);
      return false;
    }

    std::this_thread::sleep_for(std::chrono::milliseconds(30));
    engine.Stop();

    if (engine.IsRunning()) {
      std::fprintf(stderr, "FAIL: engine still running after Stop() cycle %d\n",
                   cycle);
      stop_server = true;
      server.join();
      ::close(listen_fd);
      return false;
    }
  }

  stop_server = true;
  server.join();
  ::close(listen_fd);

  if (callback_count.load() == 0) {
    std::fprintf(stderr, "FAIL: no state callbacks emitted during rapid cycles\n");
    return false;
  }
  return true;
}

bool TestTarpitAbortAndInputStress() {
  int listen_fd = -1;
  uint16_t port = 0;
  if (!CreateLoopbackListener(&listen_fd, &port)) {
    std::fprintf(stderr, "FAIL: could not bind tarpit socket\n");
    return false;
  }

  std::mutex clients_mutex;
  std::vector<int> accepted_clients;
  std::atomic<bool> stop_server{false};
  std::thread server([&]() {
    while (!stop_server.load()) {
      fd_set readfds;
      FD_ZERO(&readfds);
      FD_SET(listen_fd, &readfds);
      timeval tv{0, 50000};
      const int ready = ::select(listen_fd + 1, &readfds, nullptr, nullptr, &tv);
      if (ready > 0) {
        const int client = ::accept(listen_fd, nullptr, nullptr);
        if (client >= 0) {
          std::lock_guard<std::mutex> lock(clients_mutex);
          accepted_clients.push_back(client);
        }
      }
    }
  });

  medlink::RdpEngine engine;
  engine.SetCallbacks([](medlink::RdpEngine::State, const std::string&) {},
                      []() {});

  medlink::RdpEngine::Config config;
  config.host = kLoopback;
  config.port = port;
  config.username = "tarpit";
  config.width = 1920;
  config.height = 1080;

  if (!engine.Start(config)) {
    std::fprintf(stderr, "FAIL: Start() failed on tarpit test\n");
    stop_server = true;
    server.join();
    ::close(listen_fd);
    return false;
  }

  // Hammer input/clipboard/frame APIs concurrently while handshake stalls.
  std::atomic<bool> stop_hammer{false};
  const std::string big_clipboard(65536, 'A');
  std::thread hammer([&]() {
    uint8_t dummy[16] = {};
    for (int i = 0; !stop_hammer.load() && i < 500; ++i) {
      engine.SetClipboardText(i % 2 == 0 ? big_clipboard : "");
      engine.SendMouse(0x0800, static_cast<uint16_t>(i % 1920),
                       static_cast<uint16_t>(i % 1080));
      engine.SendKey(0, 0x1E);
      engine.SendUnicode(0, 0x00E1);
      engine.CopyFrame(nullptr, 100, 100);
      engine.CopyFrame(dummy, 0, 100);
      engine.CopyFrame(dummy, 2, 2);
    }
  });

  std::this_thread::sleep_for(std::chrono::milliseconds(150));
  const auto stop_begin = std::chrono::steady_clock::now();
  engine.Stop();
  const auto stop_elapsed = std::chrono::steady_clock::now() - stop_begin;

  stop_hammer = true;
  hammer.join();

  // Release any stalled tarpit client sockets so detached workers finish cleanly.
  stop_server = true;
  server.join();
  {
    std::lock_guard<std::mutex> lock(clients_mutex);
    for (int fd : accepted_clients) {
      ::close(fd);
    }
    accepted_clients.clear();
  }
  ::close(listen_fd);

  // Wait briefly for any detached handshake worker to settle before exit.
  const auto settle_deadline =
      std::chrono::steady_clock::now() + std::chrono::seconds(3);
  while (engine.IsRunning() &&
         std::chrono::steady_clock::now() < settle_deadline) {
    std::this_thread::sleep_for(std::chrono::milliseconds(20));
  }

  if (stop_elapsed > std::chrono::seconds(4)) {
    std::fprintf(stderr, "FAIL: Stop() blocked too long on tarpit (%lld ms)\n",
                 static_cast<long long>(
                     std::chrono::duration_cast<std::chrono::milliseconds>(
                         stop_elapsed)
                         .count()));
    return false;
  }
  return true;
}

bool TestConcurrentEngines() {
  constexpr int kEngineCount = 6;
  std::atomic<int> failures{0};
  std::vector<std::thread> workers;
  workers.reserve(kEngineCount);

  for (int i = 0; i < kEngineCount; ++i) {
    workers.emplace_back([i, &failures]() {
      medlink::RdpEngine engine;
      std::atomic<bool> saw_failure{false};
      engine.SetCallbacks(
          [&](medlink::RdpEngine::State state, const std::string&) {
            if (state == medlink::RdpEngine::State::kFailed ||
                state == medlink::RdpEngine::State::kCertificate) {
              saw_failure = true;
            }
          },
          []() {});

      medlink::RdpEngine::Config config;
      config.host = kLoopback;
      config.port = kClosedPort;
      config.username = "worker_" + std::to_string(i);
      config.width = 1024;
      config.height = 768;

      if (!engine.Start(config)) {
        failures.fetch_add(1);
        return;
      }

      for (int step = 0; step < 50; ++step) {
        engine.SetClipboardText("worker-" + std::to_string(i) + "-" +
                                std::to_string(step));
        engine.SendMouse(0x0800, static_cast<uint16_t>(step * 5),
                         static_cast<uint16_t>(step * 3));
        engine.SendKey(0, 0x1C);
        engine.SendKey(0x8000, 0x1C);
      }

      const auto deadline =
          std::chrono::steady_clock::now() + std::chrono::seconds(10);
      while (!saw_failure.load() &&
             std::chrono::steady_clock::now() < deadline) {
        std::this_thread::sleep_for(std::chrono::milliseconds(20));
      }
      engine.Stop();
      if (!saw_failure.load() || engine.IsRunning()) {
        failures.fetch_add(1);
      }
    });
  }

  for (auto& w : workers) {
    w.join();
  }
  if (failures.load() > 0) {
    std::fprintf(stderr, "FAIL: %d concurrent engine worker(s) failed\n",
                 failures.load());
    return false;
  }
  return true;
}

}  // namespace

int main() {
  if (!TestConcurrentAudioRegistration()) return 1;
  std::printf("PASS: TestConcurrentAudioRegistration\n");

  if (!TestRapidReconnectCycles()) return 1;
  std::printf("PASS: TestRapidReconnectCycles\n");

  if (!TestTarpitAbortAndInputStress()) return 1;
  std::printf("PASS: TestTarpitAbortAndInputStress\n");

  if (!TestConcurrentEngines()) return 1;
  std::printf("PASS: TestConcurrentEngines\n");

  std::printf("ALL STRESS CHECKS PASSED\n");
  return 0;
}
