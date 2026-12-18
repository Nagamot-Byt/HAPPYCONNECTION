import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_gen/gen_l10n/app_localizations_es.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:medlink_connect/core/connection_attempt.dart';
import 'package:medlink_connect/core/connection_workflow_service.dart';
import 'package:medlink_connect/core/network_diagnostics.dart';
import 'package:medlink_connect/core/rdp_launcher.dart';
import 'package:medlink_connect/core/rdp_session.dart';
import 'package:medlink_connect/core/route_manager.dart';
import 'package:medlink_connect/core/settings_storage.dart';
import 'package:medlink_connect/core/wifi_manager.dart';
import 'package:medlink_connect/features/rdp_session/default_rdp_session.dart';
import 'package:medlink_connect/features/rdp_session/rdp_session_screen.dart';
import 'package:medlink_connect/features/ui/home_controller.dart';
import 'package:mocktail/mocktail.dart';

class MockNetworkDiagnostics extends Mock implements NetworkDiagnostics {}

class MockRouteManager extends Mock implements RouteManager {}

class MockRdpLauncher extends Mock implements RdpLauncher {}

class MockWifiManager extends Mock implements WifiManager {}

class MockSettingsStorage extends Mock implements SettingsStorage {}

class _StressRdpSession implements RdpSession {
  final _events = StreamController<RdpSessionEvent>.broadcast();
  final _clipboard = StreamController<RdpClipboardEvent>.broadcast();

  int connectCount = 0;
  int disconnectCount = 0;
  int destroyedSessionId = -1;
  final mouseEvents = <(int flags, int x, int y)>[];
  final keyEvents = <(int flags, int scancode)>[];
  final unicodeEvents = <(int flags, int codepoint)>[];
  final clipboardWrites = <String>[];
  Completer<RdpSessionHandle>? createCompleter;

  @override
  Stream<RdpSessionEvent> get events => _events.stream;

  @override
  Stream<RdpClipboardEvent> get clipboard => _clipboard.stream;

  void emitState(RdpSessionState state, {String? message, int sessionId = 1}) {
    if (!_events.isClosed) {
      _events.add(RdpSessionEvent(sessionId, state, message: message));
    }
  }

  void emitClipboard(String text, {int sessionId = 1}) {
    if (!_clipboard.isClosed) {
      _clipboard.add(RdpClipboardEvent(sessionId, text));
    }
  }

  @override
  Future<bool> isAvailable() async => true;

  @override
  Future<RdpSessionHandle> createSession() async {
    if (createCompleter != null) {
      return createCompleter!.future;
    }
    return const RdpSessionHandle(sessionId: 1, textureId: 99);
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
    emitState(RdpSessionState.connected, sessionId: sessionId);
  }

  @override
  Future<void> disconnect({required int sessionId}) async {
    disconnectCount++;
    emitState(RdpSessionState.disconnected, sessionId: sessionId);
  }

  @override
  Future<void> destroySession({required int sessionId}) async {
    destroyedSessionId = sessionId;
  }

  @override
  Future<void> setClipboard({
    required int sessionId,
    required String text,
  }) async {
    clipboardWrites.add(text);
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
    unicodeEvents.add((flags, codepoint));
  }

  @override
  Future<void> dispose() async {
    await _clipboard.close();
    await _events.close();
  }
}

void main() {
  const request = RdpSessionRequest(
    host: '10.10.20.30',
    port: 3389,
    username: 'clinico',
    domain: 'HOSPITAL',
  );

  Future<void> pumpSessionScreen(
    WidgetTester tester,
    _StressRdpSession session, {
    Size surfaceSize = const Size(800, 600),
    RdpLauncher? launcher,
  }) async {
    final diagnostics = MockNetworkDiagnostics();
    when(() => diagnostics.checkTcpPort(any(), any()))
        .thenAnswer((_) async => 5);
    await tester.binding.setSurfaceSize(surfaceSize);
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('es'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: RdpSessionScreen(
          request: request,
          sessionFactory: () => session,
          diagnostics: diagnostics,
          launcher: launcher,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  group('RdpSessionScreen stress and functionality', () {
    testWidgets('handles high-frequency pointer and keyboard bursts accurately',
        (tester) async {
      final session = _StressRdpSession();
      await pumpSessionScreen(tester, session);

      await tester.tap(find.text('Conectar'));
      await tester.pumpAndSettle();

      final box = tester.renderObject<RenderBox>(find.byType(Texture));
      final topLeft = box.localToGlobal(Offset.zero);
      final size = box.size;
      final pointer = TestPointer(1, PointerDeviceKind.mouse);

      // 200 hover + boundary clamping checks + scroll bursts.
      for (var i = 0; i < 200; i++) {
        final dx = 1.0 + (i % 20) * ((size.width - 2.0) / 19.0);
        final dy = 1.0 + (i % 10) * ((size.height - 2.0) / 9.0);
        await tester
            .sendEventToBinding(pointer.hover(topLeft + Offset(dx, dy)));
      }
      await tester
          .sendEventToBinding(pointer.hover(topLeft + const Offset(0.5, 0.5)));
      await tester.sendEventToBinding(
          pointer.hover(topLeft + Offset(size.width - 0.5, size.height - 0.5)));
      for (var i = 0; i < 50; i++) {
        await tester.sendEventToBinding(
            pointer.scroll(Offset(0, i.isEven ? -120 : 120)));
      }

      // Keyboard burst: shortcuts, modifier-first release, accents, emoji (>0xFFFF ignored).
      for (var i = 0; i < 40; i++) {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyZ);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyZ);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyN, character: 'ñ');
        await tester.sendKeyEvent(LogicalKeyboardKey.keyA, character: 'á');
        await tester.sendKeyEvent(LogicalKeyboardKey.keyE, character: '€');
        await tester.sendKeyEvent(LogicalKeyboardKey.space, character: '🏥');
      }
      await tester.pump();

      expect(session.mouseEvents.length, greaterThanOrEqualTo(252));
      for (final event in session.mouseEvents) {
        expect(event.$2, inInclusiveRange(0, 2399));
        expect(event.$3, inInclusiveRange(0, 1799));
      }
      // Every pressed Ctrl (0x1D) and Z (0x2C) has matching down + up events.
      expect(
        session.keyEvents.where((e) => e == (0, 0x1D)).length,
        40,
      );
      expect(
        session.keyEvents.where((e) => e == (0x8000, 0x1D)).length,
        40,
      );
      expect(
        session.keyEvents.where((e) => e == (0, 0x2C)).length,
        40,
      );
      expect(
        session.keyEvents.where((e) => e == (0x8000, 0x2C)).length,
        40,
      );
      expect(session.unicodeEvents.where((e) => e == (0, 0x00F1)).length, 40);
      expect(
          session.unicodeEvents.where((e) => e == (0x8000, 0x00F1)).length, 40);
      expect(session.unicodeEvents.where((e) => e == (0, 0x00E1)).length, 40);
      expect(session.unicodeEvents.where((e) => e == (0, 0x20AC)).length, 40);
      expect(session.unicodeEvents.any((e) => e.$2 > 0xFFFF), isFalse);
      expect(tester.takeException(), isNull);
    });

    testWidgets('debounces rapid viewport resizes into a single reconnect',
        (tester) async {
      final session = _StressRdpSession();
      await pumpSessionScreen(tester, session,
          surfaceSize: const Size(800, 600));

      await tester.tap(find.text('Conectar'));
      await tester.pumpAndSettle();
      expect(session.connectCount, 1);

      // Simulate 10 rapid window drag-resize frames. Changing the surface size
      // rebuilds the layout, which is how a real window resize reaches the
      // remote view's LayoutBuilder (changing physicalSize alone does not
      // relayout while a fixed test surface size is pinned).
      for (var step = 1; step <= 10; step++) {
        await tester.binding.setSurfaceSize(
          Size(800 + step * 30.0, 600 + step * 20.0),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }

      // Let the 500ms debounce timer fire once.
      await tester.pump(const Duration(milliseconds: 800));
      await tester.pumpAndSettle();

      expect(session.connectCount, 2);
      expect(tester.takeException(), isNull);
    });

    testWidgets('survives rapid state storm and disposal during async create',
        (tester) async {
      final session = _StressRdpSession();
      final pendingCreate = Completer<RdpSessionHandle>();
      session.createCompleter = pendingCreate;

      await pumpSessionScreen(tester, session);

      // Unmount while createSession is still awaiting native response.
      await tester.pumpWidget(const SizedBox.shrink());
      pendingCreate
          .complete(const RdpSessionHandle(sessionId: 42, textureId: 7));
      await tester.pumpAndSettle();

      expect(session.destroyedSessionId, 42);
      expect(tester.takeException(), isNull);
    });

    testWidgets('deduplicates rapid remote and local clipboard storms',
        (tester) async {
      final session = _StressRdpSession();
      var localClipboard = '';
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            localClipboard =
                (call.arguments as Map<dynamic, dynamic>)['text'] as String? ??
                    '';
          } else if (call.method == 'Clipboard.getData') {
            return <String, dynamic>{'text': localClipboard};
          }
          return null;
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      await pumpSessionScreen(tester, session);
      await tester.tap(find.text('Conectar'));
      await tester.pumpAndSettle();

      // Emit 30 identical + 10 distinct remote clipboard bursts.
      for (var i = 0; i < 30; i++) {
        session.emitClipboard('HC-9001');
      }
      for (var i = 0; i < 10; i++) {
        session.emitClipboard('Paciente-$i');
      }
      await tester.pump(const Duration(seconds: 3));

      expect(localClipboard, 'Paciente-9');
      // Remote clipboard text mirrored locally must NOT echo back to remote.
      expect(session.clipboardWrites, isEmpty);

      // Now simulate local user copying new text locally.
      localClipboard = 'Receta-local';
      await tester.pump(const Duration(seconds: 2));
      expect(session.clipboardWrites, ['Receta-local']);
      expect(tester.takeException(), isNull);
    });
  });

  group('DefaultRdpSession channel multiplexing under pressure', () {
    const channel = MethodChannel('com.medlinkconnect/rdp_session');
    const codec = StandardMethodCodec();

    test('isolates 400 interleaved state and clipboard events across sessions',
        () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var nextId = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'createSession') {
          nextId += 10;
          return <String, int>{'sessionId': nextId, 'textureId': nextId * 2};
        }
        return true;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      final first = DefaultRdpSession();
      final second = DefaultRdpSession();
      final h1 = await first.createSession();
      final h2 = await second.createSession();

      final s1States = <RdpSessionEvent>[];
      final s2States = <RdpSessionEvent>[];
      final s1Clips = <RdpClipboardEvent>[];
      final s2Clips = <RdpClipboardEvent>[];

      final sub1 = first.events.listen(s1States.add);
      final sub2 = second.events.listen(s2States.add);
      final csub1 = first.clipboard.listen(s1Clips.add);
      final csub2 = second.clipboard.listen(s2Clips.add);

      for (var i = 0; i < 100; i++) {
        for (final target in [h1.sessionId, h2.sessionId]) {
          await messenger.handlePlatformMessage(
            channel.name,
            codec.encodeMethodCall(MethodCall('onState', {
              'sessionId': target,
              'state': i.isEven ? 'connected' : 'connecting',
              'message': 'msg-$target-$i',
            })),
            (_) {},
          );
          await messenger.handlePlatformMessage(
            channel.name,
            codec.encodeMethodCall(MethodCall('onClipboard', {
              'sessionId': target,
              'text': 'clip-$target-$i',
            })),
            (_) {},
          );
        }
      }
      await Future<void>.delayed(Duration.zero);

      expect(s1States, hasLength(100));
      expect(s2States, hasLength(100));
      expect(s1Clips, hasLength(100));
      expect(s2Clips, hasLength(100));
      expect(s1States.every((e) => e.sessionId == h1.sessionId), isTrue);
      expect(s2States.every((e) => e.sessionId == h2.sessionId), isTrue);

      await first.dispose();

      // Disposing first must leave second receiving events cleanly.
      await messenger.handlePlatformMessage(
        channel.name,
        codec.encodeMethodCall(MethodCall('onState', {
          'sessionId': h2.sessionId,
          'state': 'disconnected',
          'message': '',
        })),
        (_) {},
      );
      await Future<void>.delayed(Duration.zero);
      expect(s2States.last.state, RdpSessionState.disconnected);

      await sub1.cancel();
      await sub2.cancel();
      await csub1.cancel();
      await csub2.cancel();
      await second.dispose();
    });
  });

  group('Workflow stress: rapid cancel and embedded/external switching', () {
    test('handles repeated cancel and mode switching without dangling routes',
        () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      try {
        final settings = MockSettingsStorage();
        final wifi = MockWifiManager();
        final route = MockRouteManager();
        final diag = MockNetworkDiagnostics();
        final launcher = MockRdpLauncher();
        final rdpSession = _StressRdpSession();
        final workflow = ConnectionWorkflowService(
          route,
          diag,
          launcher,
          wifiManager: wifi,
        );

        when(() => settings.init()).thenAnswer((_) async {});
        when(() => settings.save()).thenAnswer((_) async {});
        when(() => settings.gateway).thenReturn('192.168.10.1');
        when(() => settings.interfaceName).thenReturn('wlan0');
        when(() => settings.rdpHost).thenReturn('10.20.30.40');
        when(() => settings.rdpPort).thenReturn(3389);
        when(() => settings.rdpUsername).thenReturn('medico');
        when(() => settings.rdpDomain).thenReturn('');
        when(() => settings.rdpProfile).thenReturn('adaptive');
        when(() => settings.preferMostStableServer).thenReturn(false);
        when(() => settings.preferEmbeddedRdp).thenReturn(true);
        when(() => settings.preferEmbeddedRdp = any()).thenReturn(true);
        when(() => settings.wifiSsid).thenReturn('HOSPITAL');
        when(() => settings.selectedServerPresetId).thenReturn('manual');
        when(() => settings.pendingSplitTunnelCleanup).thenReturn(null);
        when(() => settings.setPendingSplitTunnelCleanup(
              subnets: any(named: 'subnets'),
              gateway: any(named: 'gateway'),
              interfaceName: any(named: 'interfaceName'),
            )).thenAnswer((_) async {});
        when(() => settings.clearPendingSplitTunnelCleanup())
            .thenAnswer((_) async {});
        when(() => settings.gateway = any()).thenReturn('');
        when(() => settings.interfaceName = any()).thenReturn('');
        when(() => settings.rdpHost = any()).thenReturn('');
        when(() => settings.rdpPort = any()).thenReturn(3389);
        when(() => settings.rdpUsername = any()).thenReturn('');
        when(() => settings.rdpDomain = any()).thenReturn('');
        when(() => settings.rdpProfile = any()).thenReturn('');
        when(() => settings.preferMostStableServer = any()).thenReturn(false);
        when(() => settings.wifiSsid = any()).thenReturn('');
        when(() => settings.selectedServerPresetId = any()).thenReturn('');

        when(() => wifi.scanNetworks()).thenAnswer((_) async => ['HOSPITAL']);
        when(() => wifi.getCurrentConnectionInfo()).thenAnswer(
          (_) async => const WifiConnectionInfo(
            ssid: 'HOSPITAL',
            interfaceName: 'wlan0',
            gateway: '192.168.10.1',
          ),
        );
        when(() => route.enableSplitTunnel(
              hospitalSubnets: any(named: 'hospitalSubnets'),
              gateway: any(named: 'gateway'),
              interfaceName: any(named: 'interfaceName'),
            )).thenAnswer((_) async => 'OK');
        when(() => route.verifyRoutes(
              hospitalSubnets: any(named: 'hospitalSubnets'),
              gateway: any(named: 'gateway'),
              interfaceName: any(named: 'interfaceName'),
            )).thenAnswer((_) async => []);
        when(() => route.disableSplitTunnel()).thenAnswer((_) async => 'OK');
        when(() => diag.ping(any())).thenAnswer((_) async => 4);
        when(() => diag.checkTcpPort(any(), any())).thenAnswer((_) async => 6);
        when(() => launcher.isRdpClientAvailable())
            .thenAnswer((_) async => true);
        when(() => launcher.preLaunch()).thenAnswer((_) async => true);
        when(() => launcher.launchRdp(
              host: any(named: 'host'),
              port: any(named: 'port'),
              username: any(named: 'username'),
              domain: any(named: 'domain'),
              profile: any(named: 'profile'),
              measuredLatencyMs: any(named: 'measuredLatencyMs'),
            )).thenAnswer((_) async => 'launched');

        final controller = HomeController(
          settings: settings,
          wifiManager: wifi,
          routeManager: route,
          networkDiagnostics: diag,
          rdpLauncher: launcher,
          rdpSession: rdpSession,
          workflowService: workflow,
          l10n: AppLocalizationsEs(),
        );
        await controller.init();

        // 1) Embedded connection succeeds and prepares pendingSession.
        await controller.connect();
        expect(controller.pendingSession?.host, '10.20.30.40');
        expect(controller.splitTunnelActive, isTrue);
        controller.consumePendingSession();
        await controller.disconnect();
        expect(controller.splitTunnelActive, isFalse);

        // 2) Switch to external client and verify external launcher path runs.
        controller.preferEmbeddedRdp = false;
        await controller.connect();
        expect(controller.pendingSession, isNull);
        verify(() => launcher.launchRdp(
              host: '10.20.30.40',
              port: 3389,
              username: 'medico',
              domain: null,
              profile: 'adaptive',
              measuredLatencyMs: 6,
            )).called(1);
        await controller.disconnect();

        // 3) Pre-cancelled ConnectionAttempt rolls back immediately if needed.
        final attempt = ConnectionAttempt()..cancel();
        final states = await workflow
            .connect(
              host: '10.20.30.40',
              user: 'medico',
              domain: '',
              selectedWifi: 'HOSPITAL',
              gateway: '192.168.10.1',
              iface: 'wlan0',
              resolvedPort: 3389,
              attempt: attempt,
              useEmbeddedSession: true,
            )
            .toList();
        expect(states.last.isCancelled, isTrue);

        controller.dispose();
        await rdpSession.dispose();
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });
}
