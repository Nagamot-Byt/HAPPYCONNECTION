/// Embedded RDP session abstraction.
///
/// The Linux implementation renders the remote desktop through a Flutter
/// pixel buffer texture (`com.medlinkconnect/rdp_session`). Other platforms do
/// not provide an embedded backend and keep using the external launcher.
enum RdpSessionState {
  idle,
  connecting,
  connected,

  /// The server presented a certificate the user has not trusted yet. The
  /// event message carries the fingerprint, so the UI can ask for a decision.
  certificate,
  disconnected,
  failed,
}

/// Connection parameters shared between the workflow and the session screen.
class RdpSessionRequest {
  const RdpSessionRequest({
    required this.host,
    this.port = 3389,
    this.username = '',
    this.domain = '',
  });

  final String host;
  final int port;
  final String username;
  final String domain;
}

/// Native resources backing a single embedded session.
///
/// Every session owns its own FreeRDP engine and texture, so multiple sessions
/// can run at the same time without interfering with each other.
class RdpSessionHandle {
  const RdpSessionHandle({
    required this.sessionId,
    required this.textureId,
  });

  final int sessionId;
  final int textureId;
}

class RdpSessionEvent {
  const RdpSessionEvent(
    this.sessionId,
    this.state, {
    this.message,
  });

  final int sessionId;
  final RdpSessionState state;
  final String? message;
}

/// Text copied on the remote desktop, so the local clipboard can mirror it.
class RdpClipboardEvent {
  const RdpClipboardEvent(this.sessionId, this.text);

  final int sessionId;
  final String text;
}

abstract class RdpSession {
  /// Emits the native connection lifecycle events for this session.
  Stream<RdpSessionEvent> get events;

  /// Emits text copied inside the remote desktop.
  Stream<RdpClipboardEvent> get clipboard;

  /// Publishes local clipboard text to the remote session.
  Future<void> setClipboard({
    required int sessionId,
    required String text,
  });

  /// Whether this build and platform provide a working embedded engine.
  ///
  /// Returns false when the native backend was not compiled in, so callers can
  /// fall back to an external RDP client instead of failing at connect time.
  Future<bool> isAvailable();

  /// Allocates an independent native session and its Flutter texture.
  Future<RdpSessionHandle> createSession();

  /// Starts an embedded connection. [width] and [height] are the initial remote
  /// desktop dimensions.
  Future<void> connect({
    required int sessionId,
    required RdpSessionRequest request,
    String password = '',
    bool ignoreCertificate = false,
    String trustedFingerprint = '',
    int width = 1280,
    int height = 720,
  });

  Future<void> disconnect({required int sessionId});

  /// Releases the native engine and texture associated with [sessionId].
  Future<void> destroySession({required int sessionId});

  Future<void> sendMouse({
    required int sessionId,
    required int flags,
    required int x,
    required int y,
  });

  Future<void> sendKey({
    required int sessionId,
    required int flags,
    required int scancode,
  });

  Future<void> sendUnicode({
    required int sessionId,
    required int flags,
    required int codepoint,
  });

  /// Releases the channel subscription and any native session owned here.
  Future<void> dispose();
}
