import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:medlink_connect/core/app_theme.dart';
import 'package:medlink_connect/core/network_diagnostics.dart';
import 'package:medlink_connect/core/rdp_launcher.dart';
import 'package:medlink_connect/core/rdp_session.dart';
import 'package:medlink_connect/core/settings_storage.dart';
import 'package:medlink_connect/features/health_check/default_network_diagnostics.dart';
import 'package:medlink_connect/features/rdp_launcher/default_rdp_launcher.dart';
import 'package:medlink_connect/features/rdp_session/default_rdp_session.dart';
import 'package:medlink_connect/features/rdp_session/keyboard_mapping.dart';
import 'package:medlink_connect/features/ui/widgets/glass_container.dart';

/// Full screen embedded RDP session.
///
/// The remote desktop is rendered through a Flutter texture. Mouse and keyboard
/// input are forwarded to the native FreeRDP engine.
class RdpSessionScreen extends StatefulWidget {
  const RdpSessionScreen({
    super.key,
    required this.request,
    this.sessionFactory,
    this.settings,
    this.launcher,
    this.diagnostics,
  });

  final RdpSessionRequest request;

  /// Overridable for tests; production uses the native channel-backed session.
  final RdpSession Function()? sessionFactory;

  /// Stores the certificate fingerprints the user accepted. When null the
  /// decision only applies to the current session.
  final SettingsStorage? settings;

  /// Used for the external-client fallback when the embedded engine fails.
  final RdpLauncher? launcher;

  /// Used to revalidate connectivity before an automatic reconnect.
  final NetworkDiagnostics? diagnostics;

  @override
  State<RdpSessionScreen> createState() => _RdpSessionScreenState();
}

class _RdpSessionScreenState extends State<RdpSessionScreen> {
  static const int _fallbackWidth = 1280;
  static const int _fallbackHeight = 720;
  static const int _maxAutoReconnects = 3;

  late final RdpSession _session;

  /// True when this screen created its own session and must dispose it. When
  /// the session comes from dependency injection it is shared, so the screen
  /// only destroys the native session it opened.
  late final bool _ownsSession;
  late final RdpLauncher _launcher;
  late final NetworkDiagnostics _diagnostics;
  final FocusNode _desktopFocusNode = FocusNode(debugLabel: 'rdp-session');
  final TextEditingController _passwordController = TextEditingController();

  StreamSubscription<RdpSessionEvent>? _subscription;
  StreamSubscription<RdpClipboardEvent>? _clipboardSubscription;
  Timer? _clipboardTimer;
  String _lastClipboardText = '';
  Future<RdpSessionHandle?>? _creating;
  RdpSessionHandle? _handle;
  RdpSessionState _state = RdpSessionState.idle;
  String? _message;
  bool _busy = false;
  bool _ignoreCertificate = false;

  /// Permanent: the build has no embedded engine. Only this state disables
  /// the connect button; transient failures stay retryable.
  bool _sessionUnavailable = false;
  bool _sessionCreationFailed = false;
  Timer? _resizeTimer;

  /// Remote desktop size, in physical pixels of the target display.
  int _desktopWidth = _fallbackWidth;
  int _desktopHeight = _fallbackHeight;

  /// Fingerprint the user already accepted for this endpoint.
  String _trustedFingerprint = '';
  bool _certificateDialogVisible = false;

  /// Credentials are kept in memory only, so an automatic reconnect can reuse
  /// them without persisting the password anywhere.
  String _password = '';

  bool _manualDisconnect = false;
  bool _fullscreen = false;
  int _reconnectAttempts = 0;
  Timer? _retryTimer;

  @override
  void initState() {
    super.initState();
    _ownsSession = widget.sessionFactory == null;
    _session = widget.sessionFactory?.call() ?? DefaultRdpSession();
    _launcher = widget.launcher ?? DefaultRdpLauncher();
    _diagnostics = widget.diagnostics ?? DefaultNetworkDiagnostics();
    _trustedFingerprint = _endpointFingerprint();
    _subscription = _session.events.listen(_handleEvent);
    _clipboardSubscription = _session.clipboard.listen(_onRemoteClipboard);
    _creating = _createSession();
  }

  @override
  void dispose() {
    if (_fullscreen) {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
    }
    _retryTimer?.cancel();
    _resizeTimer?.cancel();
    _clipboardTimer?.cancel();
    _clipboardSubscription?.cancel();
    _subscription?.cancel();
    final handle = _handle;
    if (_ownsSession) {
      unawaited(_session.dispose());
    } else if (handle != null) {
      unawaited(_session.destroySession(sessionId: handle.sessionId));
    }
    _desktopFocusNode.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  String get _endpoint => '${widget.request.host}:${widget.request.port}';

  /// Fingerprint stored for this endpoint, if the user trusted it before.
  String _endpointFingerprint() {
    try {
      return widget.settings?.trustedCertificateFingerprint(_endpoint) ?? '';
    } catch (_) {
      return '';
    }
  }

  void _handleEvent(RdpSessionEvent event) {
    if (!mounted) return;
    setState(() {
      _state = event.state;
      _message = event.message;
    });

    switch (event.state) {
      case RdpSessionState.certificate:
        _retryTimer?.cancel();
        unawaited(_askAboutCertificate(event.message ?? ''));
      case RdpSessionState.connected:
        _retryTimer?.cancel();
        _reconnectAttempts = 0;
        _startClipboardSync();
      case RdpSessionState.connecting:
        _retryTimer?.cancel();
      case RdpSessionState.disconnected:
        _scheduleReconnect();
      case RdpSessionState.idle:
      case RdpSessionState.failed:
        break;
    }
    if (event.state != RdpSessionState.connected) {
      _stopClipboardSync();
      if (_fullscreen) {
        _setFullscreen(false);
      }
    }
  }

  /// Asks the user to accept the server certificate and remembers the answer
  /// for this endpoint, so the next connection does not fail again.
  Future<void> _askAboutCertificate(String fingerprint) async {
    if (!mounted || _certificateDialogVisible) return;
    final l10n = AppLocalizations.of(context);
    if (l10n == null) return;

    _certificateDialogVisible = true;
    final previousTrusted = _trustedFingerprint;
    final trusted = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: Text(l10n.rdpSessionCertificateRequired),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.rdpSessionCertificateBody),
            const SizedBox(height: 12),
            SelectableText(
              fingerprint.isEmpty
                  ? l10n.rdpSessionCertificateUnknown
                  : fingerprint,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(l10n.rdpSessionCertificateCancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(l10n.rdpSessionCertificateTrust),
          ),
        ],
      ),
    );
    _certificateDialogVisible = false;
    if (!mounted) return;

    if (trusted != true) {
      setState(() {
        _state = RdpSessionState.idle;
        _message = null;
      });
      return;
    }

    _trustedFingerprint = fingerprint;
    try {
      await widget.settings?.trustCertificateFingerprint(
        _endpoint,
        fingerprint,
      );
    } catch (_) {
      // Persisting the decision is best-effort; the in-memory value still
      // lets the current session connect.
    }
    if (_trustedFingerprint != previousTrusted) {
      _reconnectAttempts = 0;
    }
    await _connect();
  }

  /// Retries a dropped connection with exponential backoff instead of sending
  /// the user back to the credentials form.
  void _scheduleReconnect() {
    if (_manualDisconnect || _sessionUnavailable) return;
    if (_reconnectAttempts >= _maxAutoReconnects) return;
    if (_handle == null) return;

    final seconds = 1 << _reconnectAttempts;
    _reconnectAttempts++;
    _retryTimer?.cancel();
    _retryTimer = Timer(Duration(seconds: seconds), () async {
      if (!mounted || _manualDisconnect) return;
      // Reconnecting blindly after the Wi-Fi changed only burns the retry
      // budget. Confirm the endpoint is reachable first; if it is not, tell
      // the user to reconnect instead of failing silently.
      if (!await _endpointReachable()) {
        if (!mounted) return;
        setState(() {
          _state = RdpSessionState.failed;
          _message = AppLocalizations.of(context)?.rdpSessionNetworkLost;
        });
        return;
      }
      if (!mounted || _manualDisconnect) return;
      unawaited(_connect());
    });
  }

  Future<bool> _endpointReachable() async {
    try {
      final latency = await _diagnostics
          .checkTcpPort(widget.request.host, widget.request.port)
          .timeout(const Duration(seconds: 8));
      return latency != null;
    } catch (_) {
      // Diagnostics are best-effort: never block a reconnect on them.
      return true;
    }
  }

  /// Sends the connection request sized to the physical display, so the remote
  /// desktop is not upscaled (and blurred) on HiDPI screens.
  ({int width, int height}) _targetDesktopSize() {
    final view = View.maybeOf(context);
    final ratio = view?.devicePixelRatio ?? 1.0;
    final size = MediaQuery.maybeSizeOf(context);
    if (size == null || size.isEmpty) {
      return (width: _fallbackWidth, height: _fallbackHeight);
    }
    final width = (size.width * ratio).round().clamp(640, 3840);
    final height = (size.height * ratio).round().clamp(480, 2160);
    return (width: width, height: height);
  }

  Future<RdpSessionHandle?> _createSession() async {
    _sessionCreationFailed = false;
    try {
      if (!await _session.isAvailable()) {
        if (mounted) {
          setState(() {
            _state = RdpSessionState.failed;
            _sessionUnavailable = true;
          });
        }
        return null;
      }
      final handle =
          await _session.createSession().timeout(const Duration(seconds: 15));
      if (!mounted) {
        await _session.destroySession(sessionId: handle.sessionId);
        return null;
      }
      setState(() {
        _handle = handle;
        _sessionCreationFailed = false;
      });
      return handle;
    } on TimeoutException {
      if (mounted) {
        setState(() {
          _state = RdpSessionState.failed;
          // Recoverable: the native engine may be busy or the app was
          // starting. Keep the button enabled so the user can retry.
          _sessionCreationFailed = true;
          _message = AppLocalizations.of(context)?.rdpSessionCreateTimeout;
        });
      }
      return null;
    } catch (error) {
      if (mounted) {
        setState(() {
          _state = RdpSessionState.failed;
          _sessionCreationFailed = true;
          _message = '$error';
        });
      }
      return null;
    }
  }

  /// Reuses the created session, retrying creation after a transient failure
  /// instead of leaving the screen permanently unusable.
  Future<RdpSessionHandle?> _ensureSession() async {
    final existing = _handle;
    if (existing != null) return existing;
    final pending = _creating;
    if (pending != null) {
      final handle = await pending;
      if (handle != null) return handle;
    }
    final retry = _createSession();
    _creating = retry;
    return retry;
  }

  Future<void> _connect() async {
    if (_busy || _state == RdpSessionState.connecting) return;
    _retryTimer?.cancel();
    final target = _targetDesktopSize();
    _password = _passwordController.text;
    _manualDisconnect = false;
    setState(() {
      _busy = true;
      _state = RdpSessionState.connecting;
      _message = null;
      _desktopWidth = target.width;
      _desktopHeight = target.height;
    });

    try {
      final handle = await _ensureSession();
      if (handle == null) {
        throw StateError('No se pudo crear la sesión RDP embebida.');
      }
      await _session.connect(
        sessionId: handle.sessionId,
        request: widget.request,
        password: _password,
        ignoreCertificate: _ignoreCertificate,
        trustedFingerprint: _trustedFingerprint,
        width: _desktopWidth,
        height: _desktopHeight,
      );
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _state = RdpSessionState.failed;
        _message = '$error';
      });
    } finally {
      if (mounted) {
        setState(() => _busy = false);
      }
    }
  }

  /// Mirrors local clipboard changes to the remote desktop while connected.
  void _startClipboardSync() {
    _clipboardTimer?.cancel();
    unawaited(_syncLocalClipboard());
    _clipboardTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      unawaited(_syncLocalClipboard());
    });
  }

  void _stopClipboardSync() {
    _clipboardTimer?.cancel();
    _clipboardTimer = null;
  }

  Future<void> _syncLocalClipboard() async {
    final handle = _handle;
    if (handle == null || _state != RdpSessionState.connected) return;
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text ?? '';
      if (text.isEmpty || text == _lastClipboardText) return;
      _lastClipboardText = text;
      await _session.setClipboard(sessionId: handle.sessionId, text: text);
    } catch (_) {
      // The clipboard is best-effort; the session must keep working.
    }
  }

  Future<void> _onRemoteClipboard(RdpClipboardEvent event) async {
    final handle = _handle;
    if (handle == null || event.sessionId != handle.sessionId) return;
    if (event.text.isEmpty || event.text == _lastClipboardText) return;
    _lastClipboardText = event.text;
    try {
      await Clipboard.setData(ClipboardData(text: event.text));
    } catch (_) {
      // Writing the local clipboard is best-effort.
    }
  }

  Future<void> _sendCtrlAltDel() async {
    final handle = _handle;
    if (handle == null || _state != RdpSessionState.connected) return;
    const keys = <(int scancode, bool extended)>[
      (0x1D, false), // Left Ctrl
      (0x38, false), // Left Alt
      (0x53, true), // Delete
    ];
    for (final key in keys) {
      await _session.sendKey(
        sessionId: handle.sessionId,
        flags: key.$2 ? 0x0100 : 0,
        scancode: key.$1,
      );
    }
    for (final key in keys.reversed) {
      await _session.sendKey(
        sessionId: handle.sessionId,
        flags: 0x8000 | (key.$2 ? 0x0100 : 0),
        scancode: key.$1,
      );
    }
    _requestDesktopFocus();
  }

  void _requestDesktopFocus() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _state == RdpSessionState.connected) {
        _desktopFocusNode.requestFocus();
      }
    });
  }

  Future<void> _disconnect() async {
    _manualDisconnect = true;
    _stopClipboardSync();
    _retryTimer?.cancel();
    if (_fullscreen) {
      _setFullscreen(false);
    }
    final handle = _handle;
    if (handle != null) {
      await _session.disconnect(sessionId: handle.sessionId);
    }
    if (!mounted) return;
    setState(() {
      _state = RdpSessionState.disconnected;
      _message = null;
    });
  }

  Future<void> _forgetTrustedCertificate() async {
    try {
      await widget.settings?.forgetCertificateFingerprint(_endpoint);
    } catch (_) {
      // Forgetting is best-effort; the in-memory value is still cleared.
    }
    if (!mounted) return;
    setState(() => _trustedFingerprint = '');
  }

  /// Escapes the dead end of an embedded engine that cannot start by opening
  /// the same target with the system RDP client.
  Future<void> _launchExternal() async {
    final l10n = AppLocalizations.of(context);
    try {
      var available = await _launcher.isRdpClientAvailable();
      if (!available) {
        available = await _launcher.ensureRdpClientInstalled() == true;
      }
      if (!available) {
        if (!mounted) return;
        setState(() {
          _message = l10n?.rdpSessionExternalUnavailable;
        });
        return;
      }
      await _launcher.launchRdp(
        host: widget.request.host,
        port: widget.request.port,
        username:
            widget.request.username.isEmpty ? null : widget.request.username,
        domain: widget.request.domain.isEmpty ? null : widget.request.domain,
      );
    } catch (error) {
      if (!mounted) return;
      setState(() => _message = '$error');
    }
  }

  /// Requests a new remote resolution after the window stopped resizing.
  ///
  /// FreeRDP only exposes display changes at connect time in this engine, so a
  /// significant viewport change reconnects with the new physical size instead
  /// of stretching a lower resolution (which blurs text).
  void _onViewportChanged(Size size) {
    if (_state != RdpSessionState.connected || _busy) return;
    final target = _targetDesktopSize();
    final deltaWidth = (target.width - _desktopWidth).abs();
    final deltaHeight = (target.height - _desktopHeight).abs();
    if (deltaWidth < 160 && deltaHeight < 120) return;
    _resizeTimer?.cancel();
    _resizeTimer = Timer(const Duration(milliseconds: 700), () {
      if (!mounted || _state != RdpSessionState.connected || _busy) return;
      unawaited(_connect());
    });
  }

  void _setFullscreen(bool enabled) {
    if (_fullscreen == enabled) return;
    setState(() => _fullscreen = enabled);
    unawaited(
      SystemChrome.setEnabledSystemUIMode(
        enabled ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
      ),
    );
    if (_state == RdpSessionState.connected) {
      _requestDesktopFocus();
    }
  }

  String _statusText(AppLocalizations l10n) {
    return switch (_state) {
      RdpSessionState.idle => l10n.rdpSessionDisconnected,
      RdpSessionState.connecting => l10n.rdpSessionConnecting,
      RdpSessionState.connected => l10n.rdpSessionConnected,
      RdpSessionState.certificate => l10n.rdpSessionCertificateRequired,
      RdpSessionState.disconnected => l10n.rdpSessionDisconnected,
      RdpSessionState.failed => l10n.rdpSessionFailed,
    };
  }

  List<Widget> _buildSessionActions(
    AppLocalizations l10n, {
    required bool fullscreen,
  }) {
    return [
      IconButton(
        tooltip: 'Ctrl+Alt+Del',
        onPressed: _sendCtrlAltDel,
        icon: const Icon(Icons.keyboard_alt_outlined),
      ),
      IconButton(
        tooltip: fullscreen
            ? l10n.rdpSessionExitFullscreen
            : l10n.rdpSessionFullscreen,
        onPressed: () => _setFullscreen(!fullscreen),
        icon: Icon(fullscreen ? Icons.fullscreen_exit : Icons.fullscreen),
      ),
      IconButton(
        tooltip: l10n.rdpSessionReconnect,
        onPressed:
            _busy || _state == RdpSessionState.connecting ? null : _connect,
        icon: const Icon(Icons.refresh),
      ),
      IconButton(
        tooltip: l10n.rdpSessionDisconnect,
        onPressed: _disconnect,
        icon: const Icon(Icons.link_off),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final handle = _handle;
    final connected = _state == RdpSessionState.connected && handle != null;
    final showFullscreen = connected && _fullscreen;

    return Container(
      decoration: showFullscreen
          ? null
          : BoxDecoration(
              gradient:
                  AppTheme.backgroundGradient(Theme.of(context).brightness),
            ),
      child: Scaffold(
        backgroundColor: showFullscreen ? Colors.black : Colors.transparent,
        appBar: showFullscreen
            ? null
            : AppBar(
                title: Text(
                  l10n.rdpSessionTitle,
                  overflow: TextOverflow.ellipsis,
                ),
                actions: [
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Chip(
                      avatar: Icon(
                        connected ? Icons.circle : Icons.circle_outlined,
                        size: 12,
                        color: connected ? Colors.green : Colors.grey,
                      ),
                      label: Text(_statusText(l10n)),
                    ),
                  ),
                  if (connected)
                    ExcludeFocus(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: _buildSessionActions(l10n, fullscreen: false),
                      ),
                    ),
                  const SizedBox(width: 8),
                ],
              ),
        body: connected
            ? Stack(
                fit: StackFit.expand,
                children: [
                  _RemoteDesktop(
                    focusNode: _desktopFocusNode,
                    session: _session,
                    sessionId: handle.sessionId,
                    textureId: handle.textureId,
                    desktopWidth: _desktopWidth,
                    desktopHeight: _desktopHeight,
                    onViewportSize: _onViewportChanged,
                  ),
                  if (showFullscreen)
                    Positioned(
                      top: 8,
                      right: 12,
                      child: ExcludeFocus(
                        child: Material(
                          key: const ValueKey('rdp-fullscreen-bar'),
                          color: Colors.black.withValues(alpha: 0.72),
                          borderRadius: BorderRadius.circular(24),
                          child: IconTheme(
                            data: const IconThemeData(color: Colors.white),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children:
                                  _buildSessionActions(l10n, fullscreen: true),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              )
            : _buildConnectPanel(l10n),
      ),
    );
  }

  Widget _buildConnectPanel(AppLocalizations l10n) {
    final theme = Theme.of(context);
    final connecting = _busy || _state == RdpSessionState.connecting;
    final target = widget.request.username.isEmpty
        ? '${widget.request.host}:${widget.request.port}'
        : '${widget.request.username}@${widget.request.host}:${widget.request.port}';

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: GlassContainer(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Icon(Icons.desktop_windows_outlined,
                    size: 48, color: theme.colorScheme.primary),
                const SizedBox(height: 12),
                Text(
                  target,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleMedium,
                ),
                const SizedBox(height: 20),
                TextField(
                  controller: _passwordController,
                  obscureText: true,
                  enabled: !connecting,
                  decoration: InputDecoration(
                    labelText: l10n.rdpSessionPasswordLabel,
                    helperText: l10n.rdpSessionPasswordHint,
                  ),
                  onSubmitted: (_) => _connect(),
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(l10n.rdpSessionIgnoreCertificate),
                  subtitle: Text(l10n.rdpSessionIgnoreCertificateHint),
                  value: _ignoreCertificate,
                  onChanged: connecting
                      ? null
                      : (value) => setState(() => _ignoreCertificate = value),
                ),
                if (_trustedFingerprint.isNotEmpty && !connecting)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TextButton.icon(
                      onPressed: _forgetTrustedCertificate,
                      icon: const Icon(Icons.lock_reset, size: 18),
                      label: Text(l10n.rdpSessionForgetCertificate),
                    ),
                  ),
                if (_sessionUnavailable) ...[
                  const SizedBox(height: 12),
                  Text(
                    l10n.rdpSessionNotAvailable,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ],
                if (_sessionUnavailable ||
                    _sessionCreationFailed ||
                    _state == RdpSessionState.failed) ...[
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed: _busy ? null : _launchExternal,
                    icon: const Icon(Icons.open_in_new),
                    label: Text(l10n.rdpSessionOpenExternal),
                  ),
                ],
                if (_message != null) ...[
                  const SizedBox(height: 16),
                  Text(
                    _state == RdpSessionState.certificate
                        ? l10n.rdpSessionCertificateBody
                        : _message!,
                    style: TextStyle(color: theme.colorScheme.error),
                  ),
                ],
                if (_reconnectAttempts > 0 &&
                    _state != RdpSessionState.connected) ...[
                  const SizedBox(height: 12),
                  Text(
                    l10n.rdpSessionReconnecting(_reconnectAttempts),
                    style: theme.textTheme.bodySmall,
                  ),
                ],
                const SizedBox(height: 20),
                FilledButton.icon(
                  onPressed:
                      connecting || _sessionUnavailable ? null : _connect,
                  icon: connecting
                      ? SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: theme.colorScheme.onSurface
                                .withValues(alpha: 0.6),
                          ),
                        )
                      : const Icon(Icons.play_arrow),
                  label: Text(
                    _state == RdpSessionState.failed
                        ? l10n.rdpSessionReconnect
                        : l10n.rdpSessionConnect,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _RemoteDesktop extends StatefulWidget {
  const _RemoteDesktop({
    required this.focusNode,
    required this.session,
    required this.sessionId,
    required this.textureId,
    required this.desktopWidth,
    required this.desktopHeight,
    this.onViewportSize,
  });

  final FocusNode focusNode;
  final RdpSession session;
  final int sessionId;
  final int textureId;
  final int desktopWidth;
  final int desktopHeight;
  final void Function(Size size)? onViewportSize;

  @override
  State<_RemoteDesktop> createState() => _RemoteDesktopState();
}

class _RemoteDesktopState extends State<_RemoteDesktop> {
  final Map<PhysicalKeyboardKey, ({int code, bool extended})>
      _pressedScancodes = {};
  int _activeButton = 0;
  int _lastX = 0;
  int _lastY = 0;
  Size? _lastReportedSize;

  void _releasePressedKeys() {
    if (_pressedScancodes.isEmpty) return;
    final pressed = _pressedScancodes.values.toList(growable: false);
    _pressedScancodes.clear();
    for (final scancode in pressed) {
      final flags = 0x8000 | (scancode.extended ? 0x0100 : 0);
      unawaited(widget.session.sendKey(
        sessionId: widget.sessionId,
        flags: flags,
        scancode: scancode.code,
      ));
    }
  }

  int? _buttonFlag(int buttons) {
    if (buttons & kPrimaryButton != 0) return 0x1000;
    if (buttons & kSecondaryButton != 0) return 0x2000;
    if (buttons & kMiddleMouseButton != 0) return 0x4000;
    return null;
  }

  void _sendMouse(PointerEvent event, Size size, int flags) {
    if (size.isEmpty) return;
    final x = ((event.localPosition.dx / size.width) * widget.desktopWidth)
        .clamp(0, widget.desktopWidth - 1)
        .round();
    final y = ((event.localPosition.dy / size.height) * widget.desktopHeight)
        .clamp(0, widget.desktopHeight - 1)
        .round();
    _lastX = x;
    _lastY = y;
    unawaited(widget.session.sendMouse(
      sessionId: widget.sessionId,
      flags: flags,
      x: x,
      y: y,
    ));
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    final isDown = event is KeyDownEvent;
    final isRepeat = event is KeyRepeatEvent;
    final isUp = event is KeyUpEvent;
    if (!isDown && !isRepeat && !isUp) {
      return KeyEventResult.ignored;
    }

    if (isUp) {
      final tracked = _pressedScancodes.remove(event.physicalKey);
      if (tracked != null) {
        final flags = 0x8000 | (tracked.extended ? 0x0100 : 0);
        unawaited(widget.session.sendKey(
          sessionId: widget.sessionId,
          flags: flags,
          scancode: tracked.code,
        ));
        return KeyEventResult.handled;
      }
    }

    final keyboard = HardwareKeyboard.instance;
    final hasCommandModifier = keyboard.isControlPressed ||
        keyboard.isAltPressed ||
        keyboard.isMetaPressed;
    // Shortcuts must follow the physical key position: a logical key is
    // layout-dependent, so Ctrl+Z on an es-ES keyboard could otherwise send
    // the wrong scancode. Plain text still uses Unicode events, which is what
    // makes accents and ñ work with the remote layout.
    final physicalScancode = hasCommandModifier
        ? scancodeForHidUsage(event.physicalKey.usbHidUsage)
        : null;
    var scancode = _scancodeFor(event.logicalKey) ?? physicalScancode;
    if (scancode == null && hasCommandModifier) {
      scancode = _printableScancodeFor(event.logicalKey);
    }
    if (scancode != null) {
      if (isDown || isRepeat) {
        _pressedScancodes[event.physicalKey] = scancode;
      }
      final flags = (isUp ? 0x8000 : 0) | (scancode.extended ? 0x0100 : 0);
      unawaited(widget.session.sendKey(
        sessionId: widget.sessionId,
        flags: flags,
        scancode: scancode.code,
      ));
      return KeyEventResult.handled;
    }

    if (isDown || isRepeat) {
      final character = event.character;
      if (character != null && character.isNotEmpty) {
        var sent = false;
        for (final rune in character.runes) {
          if (rune >= 0x20 && rune != 0x7F && rune <= 0xFFFF) {
            unawaited(widget.session.sendUnicode(
              sessionId: widget.sessionId,
              flags: 0,
              codepoint: rune,
            ));
            unawaited(widget.session.sendUnicode(
              sessionId: widget.sessionId,
              flags: 0x8000,
              codepoint: rune,
            ));
            sent = true;
          }
        }
        if (sent) return KeyEventResult.handled;
      }
    }

    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final aspectRatio = widget.desktopWidth / widget.desktopHeight;

    return ColoredBox(
      color: Colors.black,
      child: Center(
        child: AspectRatio(
          aspectRatio: aspectRatio,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final size = Size(constraints.maxWidth, constraints.maxHeight);
              final viewport = MediaQuery.maybeSizeOf(context) ?? size;
              final onViewportSize = widget.onViewportSize;
              if (onViewportSize != null && viewport != _lastReportedSize) {
                _lastReportedSize = viewport;
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  onViewportSize(size);
                });
              }
              return Listener(
                onPointerDown: (event) {
                  widget.focusNode.requestFocus();
                  final button = _buttonFlag(event.buttons) ?? 0x1000;
                  _activeButton = button;
                  _sendMouse(event, size, 0x8000 | button);
                },
                onPointerHover: (event) {
                  _sendMouse(event, size, 0x0800);
                },
                onPointerMove: (event) {
                  final flags =
                      _activeButton != 0 ? 0x0800 | _activeButton : 0x0800;
                  _sendMouse(event, size, flags);
                },
                onPointerUp: (event) {
                  _sendMouse(
                      event, size, _activeButton != 0 ? _activeButton : 0x1000);
                  _activeButton = 0;
                },
                onPointerCancel: (event) {
                  if (_activeButton != 0) {
                    _sendMouse(event, size, _activeButton);
                    _activeButton = 0;
                  }
                },
                onPointerSignal: (event) {
                  if (event is PointerScrollEvent) {
                    final scrollingUp = event.scrollDelta.dy < 0;
                    // 9-bit signed wheel delta in RDP TS_POINTER_EVENT:
                    // +120 = 0x0078, -120 = 0x0188 (PTR_FLAGS_WHEEL_NEGATIVE | (-120 & 0xFF)).
                    final rotation =
                        scrollingUp ? 120 : (0x0100 | ((-120) & 0xFF));
                    unawaited(widget.session.sendMouse(
                      sessionId: widget.sessionId,
                      flags: 0x0200 | rotation,
                      x: _lastX,
                      y: _lastY,
                    ));
                  }
                },
                child: Focus(
                  focusNode: widget.focusNode,
                  autofocus: true,
                  onFocusChange: (hasFocus) {
                    if (!hasFocus) {
                      _releasePressedKeys();
                    }
                  },
                  onKeyEvent: _onKeyEvent,
                  // The remote desktop is requested at the physical resolution
                  // of the window, so nearest-neighbour keeps text crisp.
                  child: Texture(
                    textureId: widget.textureId,
                    filterQuality: FilterQuality.none,
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

({int code, bool extended})? _printableScancodeFor(LogicalKeyboardKey key) {
  final us = <LogicalKeyboardKey, int>{
    LogicalKeyboardKey.keyA: 0x1E,
    LogicalKeyboardKey.keyB: 0x30,
    LogicalKeyboardKey.keyC: 0x2E,
    LogicalKeyboardKey.keyD: 0x20,
    LogicalKeyboardKey.keyE: 0x12,
    LogicalKeyboardKey.keyF: 0x21,
    LogicalKeyboardKey.keyG: 0x22,
    LogicalKeyboardKey.keyH: 0x23,
    LogicalKeyboardKey.keyI: 0x17,
    LogicalKeyboardKey.keyJ: 0x24,
    LogicalKeyboardKey.keyK: 0x25,
    LogicalKeyboardKey.keyL: 0x26,
    LogicalKeyboardKey.keyM: 0x32,
    LogicalKeyboardKey.keyN: 0x31,
    LogicalKeyboardKey.keyO: 0x18,
    LogicalKeyboardKey.keyP: 0x19,
    LogicalKeyboardKey.keyQ: 0x10,
    LogicalKeyboardKey.keyR: 0x13,
    LogicalKeyboardKey.keyS: 0x1F,
    LogicalKeyboardKey.keyT: 0x14,
    LogicalKeyboardKey.keyU: 0x16,
    LogicalKeyboardKey.keyV: 0x2F,
    LogicalKeyboardKey.keyW: 0x11,
    LogicalKeyboardKey.keyX: 0x2D,
    LogicalKeyboardKey.keyY: 0x15,
    LogicalKeyboardKey.keyZ: 0x2C,
    LogicalKeyboardKey.digit1: 0x02,
    LogicalKeyboardKey.digit2: 0x03,
    LogicalKeyboardKey.digit3: 0x04,
    LogicalKeyboardKey.digit4: 0x05,
    LogicalKeyboardKey.digit5: 0x06,
    LogicalKeyboardKey.digit6: 0x07,
    LogicalKeyboardKey.digit7: 0x08,
    LogicalKeyboardKey.digit8: 0x09,
    LogicalKeyboardKey.digit9: 0x0A,
    LogicalKeyboardKey.digit0: 0x0B,
    LogicalKeyboardKey.minus: 0x0C,
    LogicalKeyboardKey.equal: 0x0D,
    LogicalKeyboardKey.bracketLeft: 0x1A,
    LogicalKeyboardKey.bracketRight: 0x1B,
    LogicalKeyboardKey.backslash: 0x2B,
    LogicalKeyboardKey.semicolon: 0x27,
    LogicalKeyboardKey.quote: 0x28,
    LogicalKeyboardKey.comma: 0x33,
    LogicalKeyboardKey.period: 0x34,
    LogicalKeyboardKey.slash: 0x35,
    LogicalKeyboardKey.backquote: 0x29,
  };
  final code = us[key];
  return code == null ? null : (code: code, extended: false);
}

({int code, bool extended})? _scancodeFor(LogicalKeyboardKey key) {
  if (key == LogicalKeyboardKey.enter) {
    return (code: 0x1C, extended: false);
  }
  if (key == LogicalKeyboardKey.numpadEnter) {
    return (code: 0x1C, extended: true);
  }
  if (key == LogicalKeyboardKey.backspace) {
    return (code: 0x0E, extended: false);
  }
  if (key == LogicalKeyboardKey.tab) {
    return (code: 0x0F, extended: false);
  }
  if (key == LogicalKeyboardKey.escape) {
    return (code: 0x01, extended: false);
  }
  if (key == LogicalKeyboardKey.space) {
    return (code: 0x39, extended: false);
  }
  if (key == LogicalKeyboardKey.arrowUp) {
    return (code: 0x48, extended: true);
  }
  if (key == LogicalKeyboardKey.arrowDown) {
    return (code: 0x50, extended: true);
  }
  if (key == LogicalKeyboardKey.arrowLeft) {
    return (code: 0x4B, extended: true);
  }
  if (key == LogicalKeyboardKey.arrowRight) {
    return (code: 0x4D, extended: true);
  }
  if (key == LogicalKeyboardKey.insert) {
    return (code: 0x52, extended: true);
  }
  if (key == LogicalKeyboardKey.delete) {
    return (code: 0x53, extended: true);
  }
  if (key == LogicalKeyboardKey.home) {
    return (code: 0x47, extended: true);
  }
  if (key == LogicalKeyboardKey.end) {
    return (code: 0x4F, extended: true);
  }
  if (key == LogicalKeyboardKey.pageUp) {
    return (code: 0x49, extended: true);
  }
  if (key == LogicalKeyboardKey.pageDown) {
    return (code: 0x51, extended: true);
  }
  if (key == LogicalKeyboardKey.shiftLeft) {
    return (code: 0x2A, extended: false);
  }
  if (key == LogicalKeyboardKey.shiftRight) {
    return (code: 0x36, extended: false);
  }
  if (key == LogicalKeyboardKey.controlLeft) {
    return (code: 0x1D, extended: false);
  }
  if (key == LogicalKeyboardKey.controlRight) {
    return (code: 0x1D, extended: true);
  }
  if (key == LogicalKeyboardKey.altLeft) {
    return (code: 0x38, extended: false);
  }
  if (key == LogicalKeyboardKey.altRight) {
    return (code: 0x38, extended: true);
  }
  if (key == LogicalKeyboardKey.metaLeft) {
    return (code: 0x5B, extended: true);
  }
  if (key == LogicalKeyboardKey.metaRight) {
    return (code: 0x5C, extended: true);
  }
  if (key == LogicalKeyboardKey.capsLock) {
    return (code: 0x3A, extended: false);
  }
  if (key == LogicalKeyboardKey.f1) return (code: 0x3B, extended: false);
  if (key == LogicalKeyboardKey.f2) return (code: 0x3C, extended: false);
  if (key == LogicalKeyboardKey.f3) return (code: 0x3D, extended: false);
  if (key == LogicalKeyboardKey.f4) return (code: 0x3E, extended: false);
  if (key == LogicalKeyboardKey.f5) return (code: 0x3F, extended: false);
  if (key == LogicalKeyboardKey.f6) return (code: 0x40, extended: false);
  if (key == LogicalKeyboardKey.f7) return (code: 0x41, extended: false);
  if (key == LogicalKeyboardKey.f8) return (code: 0x42, extended: false);
  if (key == LogicalKeyboardKey.f9) return (code: 0x43, extended: false);
  if (key == LogicalKeyboardKey.f10) return (code: 0x44, extended: false);
  if (key == LogicalKeyboardKey.f11) return (code: 0x57, extended: false);
  if (key == LogicalKeyboardKey.f12) return (code: 0x58, extended: false);
  return null;
}
