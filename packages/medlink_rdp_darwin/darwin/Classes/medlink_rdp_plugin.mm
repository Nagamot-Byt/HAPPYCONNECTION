#import "MedlinkRdpPlugin.h"

#import <CoreVideo/CoreVideo.h>

#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "../engine/rdp_engine.h"

#if TARGET_OS_OSX
#import <Cocoa/Cocoa.h>
#endif

namespace {

struct Session;

/// Shared state for one native session. Callbacks hold a shared_ptr to it, so
/// the engine worker can outlive a destroyed session without touching freed
/// memory (mirrors the reference-counted helpers of the Linux plugin).
struct CallbackContext {
  __strong FlutterMethodChannel* channel = nil;
  __strong id<FlutterTextureRegistry> registry = nil;
  int64_t sessionId = 0;
  int64_t textureId = 0;
  std::atomic<bool> alive{true};
};

struct Session {
  int64_t id = 0;
  medlink::RdpEngine engine;
  std::atomic<bool> destroyed{false};
  std::atomic<bool> framePending{false};
  std::mutex frameTimeMutex;
  std::chrono::steady_clock::time_point lastFrameTime{};
  std::shared_ptr<CallbackContext> callback;
};

void PostState(const std::shared_ptr<CallbackContext>& ctx,
               medlink::RdpEngine::State state, const std::string& message) {
  if (ctx == nullptr || !ctx->alive.load()) return;
  const int64_t sessionId = ctx->sessionId;
  NSString* stateName = [NSString stringWithUTF8String:medlink::RdpStateName(state)];
  if (stateName == nil) stateName = @"";
  NSString* text = [NSString stringWithUTF8String:message.c_str()];
  if (text == nil) text = @"";
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!ctx->alive.load()) return;
    FlutterMethodChannel* channel = ctx->channel;
    if (channel == nil) return;
    [channel invokeMethod:@"onState"
               arguments:@{
                 @"sessionId" : @(sessionId),
                 @"state" : stateName,
                 @"message" : text,
               }];
  });
}

void PostClipboard(const std::shared_ptr<CallbackContext>& ctx,
                   const std::string& text) {
  if (ctx == nullptr || !ctx->alive.load()) return;
  const int64_t sessionId = ctx->sessionId;
  NSString* value = [NSString stringWithUTF8String:text.c_str()];
  if (value == nil) value = @"";
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!ctx->alive.load()) return;
    FlutterMethodChannel* channel = ctx->channel;
    if (channel == nil) return;
    [channel invokeMethod:@"onClipboard"
               arguments:@{
                 @"sessionId" : @(sessionId),
                 @"text" : value,
               }];
  });
}

void PostFrame(const std::shared_ptr<CallbackContext>& ctx,
               const std::shared_ptr<Session>& session) {
  if (ctx == nullptr || session == nullptr || !ctx->alive.load() ||
      session->destroyed.load()) {
    return;
  }
  // Coalesce bursts of paint events into a single frame notification.
  if (session->framePending.exchange(true)) return;

  // Cap texture notifications at ~60 fps. The latest frame stays in the
  // engine, so skipping an intermediate notification loses nothing.
  {
    std::lock_guard<std::mutex> lock(session->frameTimeMutex);
    const auto now = std::chrono::steady_clock::now();
    if (session->lastFrameTime.time_since_epoch().count() != 0 &&
        now - session->lastFrameTime < std::chrono::milliseconds(15)) {
      session->framePending.store(false);
      return;
    }
    session->lastFrameTime = now;
  }

  const int64_t textureId = ctx->textureId;
  dispatch_async(dispatch_get_main_queue(), ^{
    if (!ctx->alive.load() || session->destroyed.load()) {
      session->framePending.store(false);
      return;
    }
    session->framePending.store(false);
    id<FlutterTextureRegistry> registry = ctx->registry;
    if (registry != nil) {
      [registry textureFrameAvailable:textureId];
    }
  });
}

int64_t IntArgument(NSDictionary* args, NSString* key, int64_t fallback) {
  id value = args[key];
  if ([value isKindOfClass:[NSNumber class]]) {
    return [value longLongValue];
  }
  return fallback;
}

BOOL BoolArgument(NSDictionary* args, NSString* key, BOOL fallback) {
  id value = args[key];
  if ([value isKindOfClass:[NSNumber class]]) {
    return [value boolValue];
  }
  return fallback;
}

NSString* StringArgument(NSDictionary* args, NSString* key) {
  id value = args[key];
  if ([value isKindOfClass:[NSString class]]) {
    return value;
  }
  return nil;
}

}  // namespace

/// FlutterTexture backed by the latest RGBA frame of an embedded RDP session.
/// The engine outputs RGBA; Flutter expects BGRA, so the copy swaps channels.
@interface MedlinkRdpTexture : NSObject <FlutterTexture>
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
- (void)detachSession;
@end

@implementation MedlinkRdpTexture {
  std::mutex _mutex;
  std::shared_ptr<Session> _session;
  uint32_t _width;
  uint32_t _height;
  std::vector<uint8_t> _rgba;
}

- (instancetype)initWithSession:(std::shared_ptr<Session>)session {
  self = [super init];
  if (self) {
    _session = session;
    _width = 1280;
    _height = 720;
  }
  return self;
}

- (void)detachSession {
  std::lock_guard<std::mutex> lock(_mutex);
  _session.reset();
}

- (CVPixelBufferRef)copyPixelBuffer {
  std::lock_guard<std::mutex> lock(_mutex);
  const std::shared_ptr<Session> session = _session;
  uint32_t width = _width;
  uint32_t height = _height;
  if (session != nullptr) {
    uint32_t frameWidth = 0;
    uint32_t frameHeight = 0;
    if (session->engine.GetFrameSize(&frameWidth, &frameHeight) &&
        frameWidth > 0 && frameHeight > 0) {
      width = frameWidth;
      height = frameHeight;
      _width = width;
      _height = height;
    }
  }
  if (width == 0 || height == 0) return nullptr;

  NSDictionary* attributes = @{
    (__bridge NSString*)kCVPixelBufferIOSurfacePropertiesKey : @{},
  };
  CVPixelBufferRef buffer = nullptr;
  const CVReturn created =
      CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                          kCVPixelFormatType_32BGRA,
                          (__bridge CFDictionaryRef)attributes, &buffer);
  if (created != kCVReturnSuccess || buffer == nullptr) {
    return nullptr;
  }

  CVPixelBufferLockBaseAddress(buffer, 0);
  uint8_t* base = static_cast<uint8_t*>(CVPixelBufferGetBaseAddress(buffer));
  const size_t bytesPerRow = CVPixelBufferGetBytesPerRow(buffer);
  if (base != nullptr && bytesPerRow >= static_cast<size_t>(width) * 4) {
    _rgba.resize(static_cast<size_t>(width) * height * 4);
    const bool hasFrame =
        session != nullptr && session->engine.CopyFrame(_rgba.data(), width, height);
    for (uint32_t y = 0; y < height; ++y) {
      uint8_t* dst = base + static_cast<size_t>(y) * bytesPerRow;
      if (!hasFrame) {
        std::memset(dst, 0, static_cast<size_t>(width) * 4);
        continue;
      }
      const uint8_t* src =
          _rgba.data() + static_cast<size_t>(y) * width * 4;
      for (uint32_t x = 0; x < width; ++x) {
        dst[x * 4 + 0] = src[x * 4 + 2];
        dst[x * 4 + 1] = src[x * 4 + 1];
        dst[x * 4 + 2] = src[x * 4 + 0];
        dst[x * 4 + 3] = 0xFF;
      }
    }
  }
  CVPixelBufferUnlockBaseAddress(buffer, 0);
  return buffer;
}

@end

@implementation MedlinkRdpPlugin {
  std::map<int64_t, std::shared_ptr<Session>> _sessions;
  NSMutableDictionary<NSNumber*, MedlinkRdpTexture*>* _textures;
  __strong id<FlutterTextureRegistry> _registry;
  __strong FlutterMethodChannel* _channel;
  int64_t _nextSessionId;
}

+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar>*)registrar {
  FlutterMethodChannel* channel =
      [FlutterMethodChannel methodChannelWithName:@"com.medlinkconnect/rdp_session"
                                  binaryMessenger:registrar.messenger];
  MedlinkRdpPlugin* instance =
      [[MedlinkRdpPlugin alloc] initWithRegistrar:registrar channel:channel];
  [registrar addMethodCallDelegate:instance channel:channel];
}

- (instancetype)initWithRegistrar:(NSObject<FlutterPluginRegistrar>*)registrar
                          channel:(FlutterMethodChannel*)channel {
  self = [super init];
  if (self) {
    _registry = registrar.textures;
    _channel = channel;
    _textures = [NSMutableDictionary dictionary];
    _nextSessionId = 1;
  }
  return self;
}

- (void)dealloc {
  [self teardown];
}

- (void)teardown {
  for (auto& entry : _sessions) {
    const std::shared_ptr<Session>& session = entry.second;
    session->destroyed.store(true);
    if (session->callback != nullptr) {
      session->callback->alive.store(false);
    }
    session->engine.Stop();
    if (session->callback != nullptr &&
        session->callback->textureId != 0 && _registry != nil) {
      MedlinkRdpTexture* texture = _textures[@(entry.first)];
      if (texture != nil) [texture detachSession];
      [_registry unregisterTexture:session->callback->textureId];
    }
  }
  _sessions.clear();
  [_textures removeAllObjects];
  _registry = nil;
}

- (void)destroySessionById:(int64_t)sessionId {
  auto it = _sessions.find(sessionId);
  if (it == _sessions.end()) return;
  const std::shared_ptr<Session> session = it->second;
  session->destroyed.store(true);
  if (session->callback != nullptr) {
    session->callback->alive.store(false);
  }
  session->engine.Stop();
  if (session->callback != nullptr &&
      session->callback->textureId != 0 && _registry != nil) {
    MedlinkRdpTexture* texture = _textures[@(sessionId)];
    if (texture != nil) [texture detachSession];
    [_registry unregisterTexture:session->callback->textureId];
  }
  [_textures removeObjectForKey:@(sessionId)];
  _sessions.erase(it);
}

- (void)createSessionWithResult:(FlutterResult)result {
  auto session = std::make_shared<Session>();
  const int64_t sessionId = _nextSessionId++;
  session->id = sessionId;

  auto ctx = std::make_shared<CallbackContext>();
  ctx->channel = _channel;
  ctx->registry = _registry;
  ctx->sessionId = sessionId;
  session->callback = ctx;

  MedlinkRdpTexture* texture =
      [[MedlinkRdpTexture alloc] initWithSession:session];
  const int64_t textureId = [_registry registerTexture:texture];
  if (textureId == 0) {
    result([FlutterError errorWithCode:@"texture"
                               message:@"No se pudo registrar la textura RDP."
                               details:nil]);
    return;
  }
  ctx->textureId = textureId;
  _textures[@(sessionId)] = texture;

  const std::weak_ptr<Session> weakSession = session;
  session->engine.SetCallbacks(
      [ctx](medlink::RdpEngine::State state, const std::string& message) {
        PostState(ctx, state, message);
      },
      [ctx, weakSession]() {
        if (const auto alive = weakSession.lock()) {
          PostFrame(ctx, alive);
        }
      });
  session->engine.SetClipboardCallback([ctx](const std::string& text) {
    PostClipboard(ctx, text);
  });

  _sessions[sessionId] = session;
  result(@{@"sessionId" : @(sessionId), @"textureId" : @(textureId)});
}

- (void)handleMethodCall:(FlutterMethodCall*)call result:(FlutterResult)result {
  NSString* method = call.method;
  NSDictionary* args =
      [call.arguments isKindOfClass:[NSDictionary class]]
          ? (NSDictionary*)call.arguments
          : @{};

  if ([method isEqualToString:@"isEmbeddedRdpAvailable"]) {
#ifdef MEDLINK_HAVE_FREERDP
    result(@YES);
#else
    result(@NO);
#endif
    return;
  }

  if ([method isEqualToString:@"createSession"]) {
    [self createSessionWithResult:result];
    return;
  }

  const int64_t sessionId = IntArgument(args, @"sessionId", 0);
  auto it = _sessions.find(sessionId);

  if ([method isEqualToString:@"connect"]) {
    if (it == _sessions.end()) {
      result([FlutterError errorWithCode:@"session"
                                 message:@"La sesión RDP ya no existe."
                                 details:nil]);
      return;
    }
    NSString* host = StringArgument(args, @"host");
    if (host == nil || host.length == 0) {
      result([FlutterError errorWithCode:@"argument"
                                 message:@"El host RDP es obligatorio."
                                 details:nil]);
      return;
    }

    const std::shared_ptr<Session> session = it->second;
    medlink::RdpEngine::Config config;
    config.host = host.UTF8String;
    NSString* username = StringArgument(args, @"username");
    NSString* password = StringArgument(args, @"password");
    NSString* domain = StringArgument(args, @"domain");
    NSString* trusted = StringArgument(args, @"trustedFingerprint");
    config.username = username != nil ? username.UTF8String : "";
    config.password = password != nil ? password.UTF8String : "";
    config.domain = domain != nil ? domain.UTF8String : "";
    config.trusted_fingerprint = trusted != nil ? trusted.UTF8String : "";
    config.port = static_cast<uint16_t>(IntArgument(args, @"port", 3389));
    config.width = static_cast<uint32_t>(IntArgument(args, @"width", 1280));
    config.height = static_cast<uint32_t>(IntArgument(args, @"height", 720));
    if (config.width == 0) config.width = 1280;
    if (config.height == 0) config.height = 720;
    config.ignore_certificate = BoolArgument(args, @"ignoreCertificate", NO);

    if (session->engine.IsRunning()) {
      session->engine.Stop();
    }
    const bool started = session->engine.Start(config);
    result(@(started));
    return;
  }

  if ([method isEqualToString:@"disconnect"]) {
    if (it != _sessions.end()) {
      it->second->engine.Stop();
    }
    result(@YES);
    return;
  }

  if ([method isEqualToString:@"destroySession"]) {
    [self destroySessionById:sessionId];
    result(@YES);
    return;
  }

  if ([method isEqualToString:@"setClipboard"]) {
    NSString* text = StringArgument(args, @"text");
    if (it != _sessions.end() && text != nil) {
      it->second->engine.SetClipboardText(text.UTF8String);
    }
    result(@YES);
    return;
  }

  if ([method isEqualToString:@"sendMouse"]) {
    if (it != _sessions.end()) {
      const auto flags = static_cast<uint16_t>(IntArgument(args, @"flags", 0));
      const auto x = static_cast<uint16_t>(IntArgument(args, @"x", 0));
      const auto y = static_cast<uint16_t>(IntArgument(args, @"y", 0));
      it->second->engine.SendMouse(flags, x, y);
    }
    result(@YES);
    return;
  }

  if ([method isEqualToString:@"sendKey"]) {
    if (it != _sessions.end()) {
      const auto flags = static_cast<uint16_t>(IntArgument(args, @"flags", 0));
      const auto scancode =
          static_cast<uint8_t>(IntArgument(args, @"scancode", 0));
      it->second->engine.SendKey(flags, scancode);
    }
    result(@YES);
    return;
  }

  if ([method isEqualToString:@"sendUnicode"]) {
    if (it != _sessions.end()) {
      const auto flags = static_cast<uint16_t>(IntArgument(args, @"flags", 0));
      const auto codepoint =
          static_cast<uint16_t>(IntArgument(args, @"codepoint", 0));
      it->second->engine.SendUnicode(flags, codepoint);
    }
    result(@YES);
    return;
  }

  result(FlutterMethodNotImplemented);
}

@end
