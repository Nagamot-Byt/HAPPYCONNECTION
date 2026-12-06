import 'dart:async';

import 'package:flutter/services.dart';
import 'package:medlink_connect/core/exceptions.dart';
import 'package:medlink_connect/core/rdp_session.dart';

/// Shared method channel for embedded RDP sessions.
///
/// The channel is installed once and fans out state events to every active
/// [DefaultRdpSession]. This keeps multiple sessions independent: each one
/// filters the events that belong to its own native session id.
class _RdpSessionChannel {
  static const MethodChannel channel =
      MethodChannel('com.medlinkconnect/rdp_session');

  static final StreamController<RdpSessionEvent> _events =
      StreamController<RdpSessionEvent>.broadcast();
  static final StreamController<RdpClipboardEvent> _clipboard =
      StreamController<RdpClipboardEvent>.broadcast();

  static bool _handlerInstalled = false;

  static Stream<RdpSessionEvent> get events => _events.stream;
  static Stream<RdpClipboardEvent> get clipboard => _clipboard.stream;

  static void ensureHandler() {
    if (_handlerInstalled) return;
    _handlerInstalled = true;
    channel.setMethodCallHandler(_handleMethodCall);
  }

  static Future<dynamic> _handleMethodCall(MethodCall call) async {
    final arguments = call.arguments;
    final map = arguments is Map ? arguments : const <dynamic, dynamic>{};
    final sessionId = map['sessionId'];
    if (sessionId is! int) return null;

    if (call.method == 'onClipboard') {
      final text = map['text'] as String?;
      if (text != null && text.isNotEmpty && !_clipboard.isClosed) {
        _clipboard.add(RdpClipboardEvent(sessionId, text));
      }
      return null;
    }
    if (call.method != 'onState') return null;

    final state = _stateFrom(map['state'] as String?);
    final message = map['message'] as String?;
    if (!_events.isClosed) {
      _events.add(RdpSessionEvent(
        sessionId,
        state,
        message: message == null || message.isEmpty ? null : message,
      ));
    }
    return null;
  }

  static RdpSessionState _stateFrom(String? value) {
    return switch (value) {
      'connecting' => RdpSessionState.connecting,
      'connected' => RdpSessionState.connected,
      'certificate' => RdpSessionState.certificate,
      'disconnected' => RdpSessionState.disconnected,
      'failed' => RdpSessionState.failed,
      _ => RdpSessionState.idle,
    };
  }
}

/// [RdpSession] implementation backed by the native FreeRDP engine exposed
/// through the `com.medlinkconnect/rdp_session` method channel.
class DefaultRdpSession implements RdpSession {
  DefaultRdpSession();

  final StreamController<RdpSessionEvent> _events =
      StreamController<RdpSessionEvent>.broadcast();
  final StreamController<RdpClipboardEvent> _clipboard =
      StreamController<RdpClipboardEvent>.broadcast();

  /// Event subscription per native session. Each session filters its own
  /// events, so several sessions can run at the same time without the newest
  /// one cancelling the subscription of the previous ones.
  final Map<int, StreamSubscription<RdpSessionEvent>> _subscriptions = {};
  final Map<int, StreamSubscription<RdpClipboardEvent>>
      _clipboardSubscriptions = {};

  /// Native sessions created through this instance and not destroyed yet.
  final Set<int> _ownedSessionIds = {};

  @override
  Stream<RdpSessionEvent> get events => _events.stream;

  @override
  Stream<RdpClipboardEvent> get clipboard => _clipboard.stream;

  @override
  Future<bool> isAvailable() async {
    try {
      _RdpSessionChannel.ensureHandler();
      final result = await _RdpSessionChannel.channel
          .invokeMethod<bool>('isEmbeddedRdpAvailable');
      return result ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<RdpSessionHandle> createSession() async {
    try {
      _RdpSessionChannel.ensureHandler();
      final result = await _RdpSessionChannel.channel
          .invokeMethod<Map<dynamic, dynamic>>('createSession');
      final sessionId = result?['sessionId'];
      final textureId = result?['textureId'];
      if (sessionId is! int || textureId is! int) {
        throw const RdpLaunchException(
          'No se pudo crear la sesión RDP embebida.',
        );
      }

      _ownedSessionIds.add(sessionId);
      await _subscriptions[sessionId]?.cancel();
      _subscriptions[sessionId] = _RdpSessionChannel.events
          .where((event) => event.sessionId == sessionId)
          .listen((event) {
        if (!_events.isClosed) {
          _events.add(event);
        }
      });
      await _clipboardSubscriptions[sessionId]?.cancel();
      _clipboardSubscriptions[sessionId] = _RdpSessionChannel.clipboard
          .where((event) => event.sessionId == sessionId)
          .listen((event) {
        if (!_clipboard.isClosed) {
          _clipboard.add(event);
        }
      });

      return RdpSessionHandle(sessionId: sessionId, textureId: textureId);
    } on MissingPluginException {
      throw const RdpLaunchException(
        'El motor RDP embebido no está disponible en esta plataforma.',
      );
    } on PlatformException catch (e) {
      throw RdpLaunchException(
        e.message?.isNotEmpty == true
            ? e.message!
            : 'No se pudo crear la sesión RDP embebida.',
      );
    }
  }

  @override
  Future<void> connect({
    required int sessionId,
    required RdpSessionRequest request,
    String password = '',
    bool ignoreCertificate = false,
    String trustedFingerprint = '',
    int width = 1280,
    int height = 720,
  }) async {
    try {
      final started =
          await _RdpSessionChannel.channel.invokeMethod<bool>('connect', {
        'sessionId': sessionId,
        'host': request.host,
        'port': request.port,
        'username': request.username,
        'password': password,
        'domain': request.domain,
        'ignoreCertificate': ignoreCertificate,
        'trustedFingerprint': trustedFingerprint,
        'width': width,
        'height': height,
      });
      if (started != true) {
        throw const RdpLaunchException(
          'No se pudo iniciar la sesión RDP embebida. Verifica que la app se '
          'haya compilado con freerdp3-dev y libwinpr3-dev.',
        );
      }
    } on MissingPluginException {
      throw const RdpLaunchException(
        'El motor RDP embebido no está disponible en esta plataforma.',
      );
    } on PlatformException catch (e) {
      throw RdpLaunchException(
        e.message?.isNotEmpty == true
            ? e.message!
            : 'No se pudo iniciar la sesión RDP embebida.',
      );
    }
  }

  @override
  Future<void> disconnect({required int sessionId}) async {
    try {
      await _RdpSessionChannel.channel
          .invokeMethod<void>('disconnect', {'sessionId': sessionId});
    } on MissingPluginException {
      // Nothing to disconnect without the native backend.
    } on PlatformException {
      // Disconnecting is best-effort.
    }
  }

  @override
  Future<void> setClipboard({
    required int sessionId,
    required String text,
  }) async {
    await _send('setClipboard', {
      'sessionId': sessionId,
      'text': text,
    });
  }

  @override
  Future<void> destroySession({required int sessionId}) async {
    await _subscriptions.remove(sessionId)?.cancel();
    await _clipboardSubscriptions.remove(sessionId)?.cancel();
    _ownedSessionIds.remove(sessionId);
    try {
      await _RdpSessionChannel.channel
          .invokeMethod<void>('destroySession', {'sessionId': sessionId});
    } on MissingPluginException {
      // Nothing to destroy without the native backend.
    } on PlatformException {
      // Destroying is best-effort.
    }
  }

  @override
  Future<void> sendMouse({
    required int sessionId,
    required int flags,
    required int x,
    required int y,
  }) async {
    await _send('sendMouse', {
      'sessionId': sessionId,
      'flags': flags,
      'x': x,
      'y': y,
    });
  }

  @override
  Future<void> sendKey({
    required int sessionId,
    required int flags,
    required int scancode,
  }) async {
    await _send('sendKey', {
      'sessionId': sessionId,
      'flags': flags,
      'scancode': scancode,
    });
  }

  @override
  Future<void> sendUnicode({
    required int sessionId,
    required int flags,
    required int codepoint,
  }) async {
    await _send('sendUnicode', {
      'sessionId': sessionId,
      'flags': flags,
      'codepoint': codepoint,
    });
  }

  Future<void> _send(String method, Map<String, Object?> arguments) async {
    try {
      await _RdpSessionChannel.channel.invokeMethod<void>(method, arguments);
    } on MissingPluginException {
      // Input is best-effort; the session screen is not shown without a
      // working backend anyway.
    } on PlatformException {
      // Ignore transient input errors.
    }
  }

  @override
  Future<void> dispose() async {
    for (final subscription in _subscriptions.values) {
      await subscription.cancel();
    }
    _subscriptions.clear();
    for (final subscription in _clipboardSubscriptions.values) {
      await subscription.cancel();
    }
    _clipboardSubscriptions.clear();

    for (final sessionId in _ownedSessionIds.toList(growable: false)) {
      await destroySession(sessionId: sessionId);
    }
    _ownedSessionIds.clear();

    await _clipboard.close();
    await _events.close();
  }
}
