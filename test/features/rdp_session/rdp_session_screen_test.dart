import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medlink_connect/core/network_diagnostics.dart';
import 'package:medlink_connect/core/rdp_session.dart';
import 'package:medlink_connect/core/settings_storage.dart';
import 'package:medlink_connect/features/rdp_session/rdp_session_screen.dart';
import 'package:mocktail/mocktail.dart';

class MockSettingsStorage extends Mock implements SettingsStorage {}

class MockNetworkDiagnostics extends Mock implements NetworkDiagnostics {}

class FakeRdpSession implements RdpSession {
  FakeRdpSession({
    this.available = true,
    this.startSucceeds = true,
    this.createFails = false,
    this.dropAfterConnect = false,
    this.emitConnectedOnConnect = true,
  });

  bool available;
  bool startSucceeds;
  bool createFails;
  bool emitConnectedOnConnect;

  /// Emulates a server that accepts the connection and drops it right away, so
  /// the screen never sees a `connected` state and its retries add up.
  bool dropAfterConnect;
  bool disposed = false;
  int? destroyedSessionId;
  int connectCount = 0;
  final mouseEvents = <(int flags, int x, int y)>[];
  final keyEvents = <(int flags, int scancode)>[];
  final unicodeEvents = <int>[];

  void emit(RdpSessionEvent event) => _events.add(event);

  final _events = StreamController<RdpSessionEvent>.broadcast();

  String? lastPassword;
  bool? lastIgnoreCertificate;
  String? lastTrustedFingerprint;
  int? lastWidth;
  int? lastHeight;

  final clipboardEvents = StreamController<RdpClipboardEvent>.broadcast();
  final clipboardWrites = <String>[];

  void emitClipboard(RdpClipboardEvent event) => clipboardEvents.add(event);

  @override
  Stream<RdpSessionEvent> get events => _events.stream;

  @override
  Stream<RdpClipboardEvent> get clipboard => clipboardEvents.stream;

  @override
  Future<void> setClipboard({
    required int sessionId,
    required String text,
  }) async {
    clipboardWrites.add(text);
  }

  @override
  Future<bool> isAvailable() async => available;

  @override
  Future<RdpSessionHandle> createSession() async {
    if (createFails) {
      throw StateError('sin sesión');
    }
    return const RdpSessionHandle(sessionId: 5, textureId: 9);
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
    connectCount++;
    lastPassword = password;
    lastIgnoreCertificate = ignoreCertificate;
    lastTrustedFingerprint = trustedFingerprint;
    lastWidth = width;
    lastHeight = height;
    if (!startSucceeds) {
      throw StateError('sin conexión');
    }
    if (!emitConnectedOnConnect) {
      return;
    }
    _events.add(RdpSessionEvent(
      sessionId,
      dropAfterConnect
          ? RdpSessionState.disconnected
          : RdpSessionState.connected,
    ));
  }

  @override
  Future<void> disconnect({required int sessionId}) async {
    _events.add(RdpSessionEvent(sessionId, RdpSessionState.disconnected));
  }

  @override
  Future<void> destroySession({required int sessionId}) async {
    destroyedSessionId = sessionId;
  }

  @override
  Future<void> sendMouse({
    required int sessionId,
    required int flags,
    required int x,
    required int y,
  }) async {
    mouseEvents.add((flags, x, y));
  }

  @override
  Future<void> sendKey({
    required int sessionId,
    required int flags,
    required int scancode,
  }) async {
    keyEvents.add((flags, scancode));
  }

  @override
  Future<void> sendUnicode({
    required int sessionId,
    required int flags,
    required int codepoint,
  }) async {
    unicodeEvents.add(codepoint);
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    await _events.close();
  }
}

void main() {
  const request = RdpSessionRequest(
    host: '10.0.0.8',
    port: 3389,
    username: 'medico',
  );

  Future<void> pumpScreen(
    WidgetTester tester,
    FakeRdpSession session, {
    SettingsStorage? settings,
  }) async {
    final diagnostics = MockNetworkDiagnostics();
    when(() => diagnostics.checkTcpPort(any(), any()))
        .thenAnswer((_) async => 12);
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('es'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: RdpSessionScreen(
          request: request,
          sessionFactory: () => session,
          settings: settings,
          diagnostics: diagnostics,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('shows the unavailable message and disables connect',
      (tester) async {
    final session = FakeRdpSession(available: false);
    await pumpScreen(tester, session);

    expect(
      find.text(
        'El motor RDP embebido no está disponible. Instala freerdp3-dev y '
        'libwinpr3-dev y recompila la app.',
      ),
      findsOneWidget,
    );
    final button = tester.widget<FilledButton>(
      find.byWidgetPredicate((widget) => widget is FilledButton),
    );
    expect(button.onPressed, isNull);
  });

  testWidgets('forwards password and certificate preference on connect',
      (tester) async {
    final session = FakeRdpSession();
    await pumpScreen(tester, session);

    await tester.enterText(find.byType(TextField), 'secreto');
    await tester.tap(find.byType(SwitchListTile));
    await tester.pump();
    await tester.tap(find.text('Conectar'));
    await tester.pumpAndSettle();

    expect(session.lastPassword, 'secreto');
    expect(session.lastIgnoreCertificate, isTrue);
    expect(session.lastTrustedFingerprint, '');
    // The test surface is 800x600 at device pixel ratio 3. The RDP view sits
    // below the 56 px app bar, so the remote desktop matches that area 1:1.
    expect(session.lastWidth, 2400);
    expect(session.lastHeight, (600 - kToolbarHeight) * 3);
    expect(find.byType(Texture), findsOneWidget);
    expect(find.text('Conectado'), findsOneWidget);
  });

  testWidgets('mirrors remote clipboard text into the local clipboard',
      (tester) async {
    final session = FakeRdpSession();
    String? written;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          written =
              (call.arguments as Map<dynamic, dynamic>)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(() {
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    await pumpScreen(tester, session);
    await tester.tap(find.text('Conectar'));
    await tester.pumpAndSettle();

    session.emitClipboard(const RdpClipboardEvent(5, 'hola'));
    await tester.pump();

    expect(written, 'hola');
    // Disposes the screen so the clipboard polling timer is cancelled.
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('shows an error and retry action when connect fails',
      (tester) async {
    final session = FakeRdpSession(startSucceeds: false);
    await pumpScreen(tester, session);

    await tester.tap(find.text('Conectar'));
    await tester.pumpAndSettle();

    expect(find.text('Error de conexión'), findsOneWidget);
    expect(find.textContaining('sin conexión'), findsOneWidget);
    expect(find.text('Reconectar'), findsOneWidget);
    expect(find.text('Abrir con cliente externo'), findsOneWidget);
  });

  testWidgets('sends Ctrl+Alt+Del sequence from the connected toolbar',
      (tester) async {
    final session = FakeRdpSession();
    await pumpScreen(tester, session);

    await tester.tap(find.text('Conectar'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Ctrl+Alt+Del'));
    await tester.pump();

    expect(
      session.keyEvents,
      containsAllInOrder([
        (0, 0x1D),
        (0, 0x38),
        (0x0100, 0x53),
        (0x8100, 0x53),
        (0x8000, 0x38),
        (0x8000, 0x1D),
      ]),
    );
  });

  testWidgets('asks for confirmation when the server certificate is unknown',
      (tester) async {
    final session = FakeRdpSession();
    await pumpScreen(tester, session);

    await tester.tap(find.text('Conectar'));
    await tester.pumpAndSettle();

    session.emit(const RdpSessionEvent(
      5,
      RdpSessionState.certificate,
      message: 'AA:BB:CC',
    ));
    await tester.pumpAndSettle();

    expect(find.text('Certificado del servidor'), findsWidgets);
    expect(find.text('AA:BB:CC'), findsOneWidget);

    await tester.tap(find.text('Confiar y conectar'));
    await tester.pumpAndSettle();

    expect(session.lastTrustedFingerprint, 'AA:BB:CC');
    expect(session.connectCount, 2);
    expect(find.text('Conectado'), findsOneWidget);
  });

  testWidgets('reconnects automatically after an unexpected disconnect',
      (tester) async {
    final session = FakeRdpSession();
    await pumpScreen(tester, session);

    await tester.tap(find.text('Conectar'));
    await tester.pumpAndSettle();
    expect(session.connectCount, 1);

    session.emit(const RdpSessionEvent(5, RdpSessionState.disconnected));
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();

    expect(session.connectCount, 2);
  });

  testWidgets('releases its native session without disposing the injected one',
      (tester) async {
    final session = FakeRdpSession();
    await pumpScreen(tester, session);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();

    // The session comes from dependency injection and is shared, so the screen
    // must destroy only the native session it opened.
    expect(session.disposed, isFalse);
    expect(session.destroyedSessionId, 5);
  });

  testWidgets('rejects the certificate without reconnecting', (tester) async {
    final session = FakeRdpSession();
    await pumpScreen(tester, session);

    await tester.tap(find.text('Conectar'));
    await tester.pumpAndSettle();

    session.emit(const RdpSessionEvent(
      5,
      RdpSessionState.certificate,
      message: 'AA:BB:CC',
    ));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Cancelar'));
    await tester.pumpAndSettle();

    expect(session.connectCount, 1);
    expect(find.text('Desconectado'), findsOneWidget);
    expect(find.text('AA:BB:CC'), findsNothing);
  });

  testWidgets('persists the accepted fingerprint per endpoint', (tester) async {
    final settings = MockSettingsStorage();
    when(() => settings.trustedCertificateFingerprint(any())).thenReturn('');
    when(() => settings.trustCertificateFingerprint(any(), any()))
        .thenAnswer((_) async {});

    final session = FakeRdpSession();
    await pumpScreen(tester, session, settings: settings);

    await tester.tap(find.text('Conectar'));
    await tester.pumpAndSettle();

    session.emit(const RdpSessionEvent(
      5,
      RdpSessionState.certificate,
      message: 'AA:BB:CC',
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Confiar y conectar'));
    await tester.pumpAndSettle();

    verify(() =>
            settings.trustCertificateFingerprint('10.0.0.8:3389', 'AA:BB:CC'))
        .called(1);
  });

  testWidgets('reuses a fingerprint trusted in a previous session',
      (tester) async {
    final settings = MockSettingsStorage();
    when(() => settings.trustedCertificateFingerprint(any()))
        .thenReturn('AA:BB:CC');

    final session = FakeRdpSession();
    await pumpScreen(tester, session, settings: settings);

    await tester.tap(find.text('Conectar'));
    await tester.pumpAndSettle();

    expect(session.lastTrustedFingerprint, 'AA:BB:CC');
    expect(find.text('Conectado'), findsOneWidget);
  });

  testWidgets('stops reconnecting after a manual disconnect', (tester) async {
    final session = FakeRdpSession();
    await pumpScreen(tester, session);

    await tester.tap(find.text('Conectar'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Desconectar'));
    await tester.pumpAndSettle();
    expect(find.text('Desconectado'), findsOneWidget);

    session.emit(const RdpSessionEvent(5, RdpSessionState.disconnected));
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();

    expect(session.connectCount, 1);
  });

  testWidgets('keeps connect enabled when session creation fails transiently',
      (tester) async {
    final session = FakeRdpSession(createFails: true);
    await pumpScreen(tester, session);

    // A transient failure must stay retryable instead of leaving the screen
    // permanently disabled.
    expect(find.textContaining('sin sesión'), findsOneWidget);
    final button = tester.widget<FilledButton>(
      find.byWidgetPredicate((widget) => widget is FilledButton),
    );
    expect(button.onPressed, isNotNull);
    expect(find.text('Abrir con cliente externo'), findsOneWidget);
  });

  testWidgets('forwards pointer input to the remote desktop', (tester) async {
    final session = FakeRdpSession();
    await pumpScreen(tester, session);

    await tester.tap(find.text('Conectar'));
    await tester.pumpAndSettle();

    final center = tester.getCenter(find.byType(Texture));
    await tester.tapAt(center);
    await tester.pump();

    await tester.dragFrom(center, const Offset(40, 30));
    await tester.pump();

    final pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.hover(center));
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, -120)));
    await tester.pump();

    // Press and release of the primary button, the drag move, hover and wheel.
    expect(session.mouseEvents, hasLength(greaterThanOrEqualTo(5)));
    expect(session.mouseEvents.first.$1 & 0x8000, isNonZero);
    expect(
      session.mouseEvents.any((event) => event.$1 == 0x0800),
      isTrue,
    );
    expect(
      session.mouseEvents.any((event) => event.$1 & 0x0200 != 0),
      isTrue,
    );
    // Coordinates are scaled to the remote desktop, not the widget surface.
    expect(session.mouseEvents.first.$2, inInclusiveRange(0, 2399));
  });

  testWidgets('forwards keyboard input as scancodes and unicode',
      (tester) async {
    final session = FakeRdpSession();
    await pumpScreen(tester, session);

    await tester.tap(find.text('Conectar'));
    await tester.pumpAndSettle();

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(session.keyEvents, contains((0, 0x1C)));

    // Command combinations are sent as physical scancodes so they trigger
    // shortcuts on the remote side, and releasing the modifier first still
    // releases the pressed key.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
    await tester.pump();
    expect(
      session.keyEvents,
      containsAllInOrder([
        (0, 0x1D),
        (0, 0x2E),
        (0x8000, 0x1D),
        (0x8000, 0x2E),
      ]),
    );

    await tester.sendKeyEvent(LogicalKeyboardKey.keyA, character: 'a');
    await tester.pump();
    expect(session.unicodeEvents, contains(0x61));
  });

  testWidgets('ignores keys without a mapping or a printable character',
      (tester) async {
    final session = FakeRdpSession();
    await pumpScreen(tester, session);

    await tester.tap(find.text('Conectar'));
    await tester.pumpAndSettle();

    await tester.sendKeyEvent(LogicalKeyboardKey.numLock);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA, character: '\u0001');
    await tester.pump();

    expect(session.keyEvents, isEmpty);
    expect(session.unicodeEvents, isEmpty);
  });

  testWidgets('gives up after three automatic reconnects', (tester) async {
    // The server accepts every attempt but drops it immediately, so the screen
    // never resets its retry counter and must stop after three retries.
    final session = FakeRdpSession(dropAfterConnect: true);
    await pumpScreen(tester, session);

    await tester.tap(find.text('Conectar'));
    await tester.pump();
    expect(session.connectCount, 1);

    for (var attempt = 0; attempt < 3; attempt++) {
      await tester.pump(Duration(seconds: 1 << attempt));
    }
    await tester.pump(const Duration(seconds: 8));

    expect(session.connectCount, 4);
    expect(
      find.textContaining('Reconectando automáticamente (intento 3 de 3)'),
      findsOneWidget,
    );
  });

  testWidgets('cancels pending auto-reconnect once a manual reconnect connects',
      (tester) async {
    final session = FakeRdpSession();
    await pumpScreen(tester, session);

    await tester.tap(find.text('Conectar'));
    await tester.pumpAndSettle();
    expect(session.connectCount, 1);

    // Simulate a late disconnect event (e.g. from tearing down a prior engine)
    // followed immediately by a connected event from a new connection.
    session.emit(const RdpSessionEvent(5, RdpSessionState.disconnected));
    await tester.pump();
    session.emit(const RdpSessionEvent(5, RdpSessionState.connected));
    await tester.pump();

    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();

    expect(session.connectCount, 1);
  });

  testWidgets('keeps connect disabled while native handshake is connecting',
      (tester) async {
    final session = FakeRdpSession(emitConnectedOnConnect: false);
    await pumpScreen(tester, session);

    await tester.tap(find.text('Conectar'));
    await tester.pump();
    session.emit(const RdpSessionEvent(5, RdpSessionState.connecting));
    await tester.pump();

    final button = tester.widget<FilledButton>(
      find.byWidgetPredicate((widget) => widget is FilledButton),
    );
    expect(button.onPressed, isNull);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    session.emit(const RdpSessionEvent(5, RdpSessionState.connected));
    await tester.pumpAndSettle();
    expect(find.byType(Texture), findsOneWidget);
  });

  testWidgets('toggles fullscreen mode with floating toolbar while connected',
      (tester) async {
    final session = FakeRdpSession();
    await pumpScreen(tester, session);

    await tester.tap(find.text('Conectar'));
    await tester.pumpAndSettle();
    expect(find.byType(AppBar), findsOneWidget);

    await tester.tap(find.byTooltip('Pantalla completa'));
    await tester.pumpAndSettle();

    expect(find.byType(AppBar), findsNothing);
    expect(find.byKey(const ValueKey('rdp-fullscreen-bar')), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(session.keyEvents, contains((0, 0x1C)));

    await tester.tap(find.byTooltip('Salir de pantalla completa'));
    await tester.pumpAndSettle();

    expect(find.byType(AppBar), findsOneWidget);
    expect(find.byKey(const ValueKey('rdp-fullscreen-bar')), findsNothing);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(session.keyEvents, contains((0, 0x01)));
  });

  testWidgets('releases pressed keys when remote desktop loses focus',
      (tester) async {
    final session = FakeRdpSession();
    await pumpScreen(tester, session);

    await tester.tap(find.text('Conectar'));
    await tester.pumpAndSettle();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(session.keyEvents, contains((0, 0x1D)));

    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    expect(session.keyEvents, contains((0x8000, 0x1D)));
  });

  testWidgets(
      'releases active mouse button on pointer cancel and encodes wheel',
      (tester) async {
    final session = FakeRdpSession();
    await pumpScreen(tester, session);

    await tester.tap(find.text('Conectar'));
    await tester.pumpAndSettle();

    final center = tester.getCenter(find.byType(Texture));
    final pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.down(center));
    await tester.sendEventToBinding(pointer.cancel());
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, 120)));
    await tester.pump();

    expect(
      session.mouseEvents
          .any((e) => (e.$1 & 0x1000) != 0 && (e.$1 & 0x8000) == 0),
      isTrue,
    );
    expect(
      session.mouseEvents.any((e) => e.$1 == 0x0388),
      isTrue,
    );
  });

  testWidgets(
      'replacing an active connection ignores stale disconnect and keeps fullscreen',
      (tester) async {
    final session = FakeRdpSession(emitConnectedOnConnect: false);
    await pumpScreen(tester, session);

    await tester.tap(find.text('Conectar'));
    await tester.pump();
    session.emit(const RdpSessionEvent(5, RdpSessionState.connecting));
    session.emit(const RdpSessionEvent(5, RdpSessionState.connected));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Pantalla completa'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('rdp-fullscreen-bar')), findsOneWidget);

    // Reconnect while connected (same flow as viewport resize or toolbar refresh).
    await tester.tap(find.byTooltip('Reconectar'));
    await tester.pump();
    expect(session.connectCount, 2);

    // Native Stop() emits a stale disconnected before the new connecting event.
    session.emit(const RdpSessionEvent(5, RdpSessionState.disconnected));
    await tester.pump();
    session.emit(const RdpSessionEvent(5, RdpSessionState.connecting));
    await tester.pump();
    session.emit(const RdpSessionEvent(5, RdpSessionState.connected));
    await tester.pumpAndSettle();

    // No extra auto-reconnect timer was triggered, and fullscreen stays active.
    await tester.pump(const Duration(seconds: 2));
    expect(session.connectCount, 2);
    expect(find.byKey(const ValueKey('rdp-fullscreen-bar')), findsOneWidget);
  });
}
