import 'dart:async';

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
import 'package:medlink_connect/features/rdp_session/remote_desktop_view.dart';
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

  /// Available RDP view area in physical pixels, reported by the view.
  Size? _viewportPhysicalSize;

  /// Result of the automatic troubleshooting run after a failed connection.
  String? _troubleshootHint;
  bool _troubleshootRunning = false;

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
  bool _replacingConnection = false;

  /// Native session whose events belong to this screen. A replacement swaps
  /// it so events from the previous engine are ignored instead of racing the
  /// new handshake.
  int? _liveSessionId;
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
    if (event.sessionId != _liveSessionId) return;
    if (event.state == RdpSessionState.disconnected && _replacingConnection) {
      // Replacing a live engine (resize or manual reconnect) stops the old
      // worker first, which posts a stale disconnected event before the new
      // handshake starts. Ignore it so we do not burn retry attempts or exit
      // fullscreen.
      _replacingConnection = false;
      return;
    }
    if (event.state != RdpSessionState.disconnected) {
      _replacingConnection = false;
    }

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
        _troubleshootHint = null;
        _startClipboardSync();
      case RdpSessionState.connecting:
        _retryTimer?.cancel();
      case RdpSessionState.disconnected:
        _scheduleReconnect();
      case RdpSessionState.idle:
        break;
      case RdpSessionState.failed:
        // Self-integrated troubleshooting: probe the endpoint and explain the
        // likely cause instead of leaving only a generic error message.
        unawaited(_runAutoTroubleshoot());
    }
    if (event.state != RdpSessionState.connected) {
      _stopClipboardSync();
      if (_fullscreen && event.state != RdpSessionState.connecting) {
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

  /// Sends the connection request sized to the physical RDP view area, so the
  /// remote desktop is drawn 1:1 without blur or nearest-neighbour aliasing.
  ({int width, int height}) _targetDesktopSize() {
    final reported = _viewportPhysicalSize;
    if (reported != null && !reported.isEmpty) {
      return (
        width: reported.width.round().clamp(640, 3840),
        height: reported.height.round().clamp(480, 2160),
      );
    }
    final view = View.maybeOf(context);
    final ratio = view?.devicePixelRatio ?? 1.0;
    final media = MediaQuery.maybeOf(context);
    final size = media?.size;
    if (size == null || size.isEmpty) {
      return (width: _fallbackWidth, height: _fallbackHeight);
    }
    // Before the first frame the view has not reported its size yet. Subtract
    // the app bar and status bar so the initial request already matches the
    // area the desktop will occupy.
    final chrome =
        _fullscreen ? 0.0 : kToolbarHeight + (media?.padding.top ?? 0);
    final availableHeight = (size.height - chrome).clamp(1.0, size.height);
    final width = (size.width * ratio).round().clamp(640, 3840);
    final height = (availableHeight * ratio).round().clamp(480, 2160);
    return (width: width, height: height);
  }

  /// Automatic troubleshooting after a failed connection: checks TCP reachability
  /// to the RDP endpoint and turns the result into an actionable hint.
  Future<void> _runAutoTroubleshoot() async {
    if (_troubleshootRunning) return;
    _troubleshootRunning = true;
    if (mounted) setState(() => _troubleshootHint = null);
    final host = widget.request.host;
    final port = widget.request.port;
    try {
      final probe = await _diagnostics
          .checkTcpPortDetailed(host, port)
          .timeout(const Duration(seconds: 8));
      if (!mounted) return;
      final l10n = AppLocalizations.of(context);
      if (l10n == null) return;
      setState(() {
        _troubleshootHint = probe.succeeded
            ? l10n.rdpTroubleshootTcpOk(host, port, probe.value ?? 0)
            : l10n.rdpTroubleshootTcpFail(host, port);
      });
    } catch (_) {
      if (!mounted) return;
      final l10n = AppLocalizations.of(context);
      if (l10n == null) return;
      setState(
          () => _troubleshootHint = l10n.rdpTroubleshootTcpFail(host, port));
    } finally {
      _troubleshootRunning = false;
    }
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
        _liveSessionId = handle.sessionId;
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
    _resizeTimer?.cancel();
    final target = _targetDesktopSize();
    _password = _passwordController.text;
    _manualDisconnect = false;
    final replacingLiveConnection = _state == RdpSessionState.connected;
    _replacingConnection = replacingLiveConnection;
    setState(() {
      _busy = true;
      _state = RdpSessionState.connecting;
      _message = null;
      _desktopWidth = target.width;
      _desktopHeight = target.height;
    });

    try {
      if (replacingLiveConnection) {
        // Retire the old engine and create a fresh native session, so its
        // late `disconnected` event carries a different session id.
        final previous = _handle;
        _handle = null;
        _liveSessionId = null;
        _creating = null;
        if (previous != null) {
          try {
            await _session.destroySession(sessionId: previous.sessionId);
          } catch (_) {
            // The old engine may already be gone; a new one is created below.
          }
        }
      }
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
      _replacingConnection = false;
      if (!mounted) return;
      if (_fullscreen) {
        _setFullscreen(false);
      }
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
    _replacingConnection = false;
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
    if (size.isEmpty) return;
    _viewportPhysicalSize = size;
    if (_state != RdpSessionState.connected || _busy) return;
    final target = _targetDesktopSize();
    final deltaWidth = (target.width - _desktopWidth).abs();
    final deltaHeight = (target.height - _desktopHeight).abs();
    if (deltaWidth < 32 && deltaHeight < 32) return;
    _resizeTimer?.cancel();
    _resizeTimer = Timer(const Duration(milliseconds: 500), () {
      if (!mounted || _state != RdpSessionState.connected || _busy) return;
      // A manual reconnect or another resize may already have applied the new
      // size while this timer was pending.
      final latest = _targetDesktopSize();
      if ((latest.width - _desktopWidth).abs() < 32 &&
          (latest.height - _desktopHeight).abs() < 32) {
        return;
      }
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
                  if (connected)
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: Tooltip(
                        message: l10n.rdpResolutionLabel(
                          _desktopWidth,
                          _desktopHeight,
                        ),
                        child: Text(
                          l10n.rdpResolutionLabel(
                            _desktopWidth,
                            _desktopHeight,
                          ),
                          style: Theme.of(context).textTheme.labelSmall,
                        ),
                      ),
                    ),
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
                  RemoteDesktopView(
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
                if (_state == RdpSessionState.failed ||
                    _troubleshootHint != null) ...[
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          _troubleshootRunning
                              ? l10n.rdpTroubleshootRunning
                              : (_troubleshootHint ?? ''),
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                      TextButton.icon(
                        onPressed: connecting || _troubleshootRunning
                            ? null
                            : _runAutoTroubleshoot,
                        icon: const Icon(Icons.troubleshoot, size: 18),
                        label: Text(l10n.rdpTroubleshootButton),
                      ),
                    ],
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
