import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:medlink_connect/core/injection.dart';
import 'package:medlink_connect/core/rdp_session.dart';
import 'package:medlink_connect/core/wifi_manager.dart';
import 'package:medlink_connect/features/rdp_session/default_rdp_session.dart';
import 'package:medlink_connect/features/rdp_session/rdp_session_screen.dart';
import 'package:medlink_connect/features/ui/home_controller.dart';
import 'package:medlink_connect/features/ui/widgets/network_diagnostics_view.dart';
import 'package:medlink_connect/main.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _expectWifiUi = bool.fromEnvironment('EXPECT_WIFI_UI');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  const diagnosticsChannel =
      MethodChannel('com.medlinkconnect/network_diagnostics');
  const routeChannel = MethodChannel('com.medlinkconnect/route_manager');
  const rdpSessionChannel = MethodChannel('com.medlinkconnect/rdp_session');

  testWidgets('app boots with native plugins registered', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await configureDependencies();

    await tester.pumpWidget(const MedLinkConnectApp());
    await tester.pump(const Duration(seconds: 2));

    expect(find.text('MedLink Connect'), findsOneWidget);
  });

  testWidgets('diagnostics plugin reaches a local TCP socket', (tester) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    server.listen((socket) => socket.destroy());

    final latency = await diagnosticsChannel.invokeMethod<int>(
      'checkTcpPort',
      {'host': '127.0.0.1', 'port': server.port},
    );

    expect(latency, isA<int>());
    expect(latency, greaterThanOrEqualTo(0));
  });

  testWidgets('route plugin exposes read-only network information',
      (tester) async {
    final interfaces = await routeChannel.invokeMethod<List<dynamic>>(
      'listInterfaces',
    );
    final info = await routeChannel.invokeMethod<Map<dynamic, dynamic>>(
      'getPrimaryDefaultRouteInfo',
    );

    expect(interfaces, isNotNull);
    expect(interfaces, isNotEmpty);
    expect(info, isNotNull);
    expect(info, contains('interfaceName'));
  });

  testWidgets('embedded RDP session plugin reports availability and texture',
      (tester) async {
    final available =
        await rdpSessionChannel.invokeMethod<bool>('isEmbeddedRdpAvailable');
    expect(available, isNotNull);
    if (Platform.isLinux && available == true) {
      final session = DefaultRdpSession();
      final events = <RdpSessionEvent>[];
      final sub = session.events.listen(events.add);

      final handle = await session.createSession();
      expect(handle.sessionId, greaterThan(0));
      expect(handle.textureId, greaterThanOrEqualTo(0));

      await session.connect(
        sessionId: handle.sessionId,
        request: const RdpSessionRequest(
          host: '127.0.0.1',
          port: 9,
          username: 'integration',
        ),
        width: 1280,
        height: 720,
      );

      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!events.any((e) =>
              e.state == RdpSessionState.failed ||
              e.state == RdpSessionState.disconnected) &&
          DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }

      expect(
        events.map((e) => e.state),
        containsAllInOrder(
            [RdpSessionState.connecting, RdpSessionState.failed]),
      );

      await session.sendMouse(
          sessionId: handle.sessionId, flags: 0x0800, x: 10, y: 10);
      await session.sendKey(
          sessionId: handle.sessionId, flags: 0, scancode: 0x1C);
      await session.sendUnicode(
          sessionId: handle.sessionId, flags: 0, codepoint: 0x00F1);
      await session.setClipboard(sessionId: handle.sessionId, text: 'audit');
      await session.disconnect(sessionId: handle.sessionId);

      await sub.cancel();
      await session.dispose();
    }
  });

  testWidgets('RdpSessionScreen opens natively and exposes external fallback',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    if (!getIt.isRegistered<RdpSession>()) {
      await configureDependencies();
    }
    await tester.pumpWidget(
      const MaterialApp(
        locale: Locale('es'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: RdpSessionScreen(
          request: RdpSessionRequest(
            host: '127.0.0.1',
            port: 9,
            username: 'integration',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle(const Duration(seconds: 2));

    expect(find.byType(TextField), findsOneWidget);
    final connectFinder = find.bySubtype<FilledButton>();
    expect(connectFinder, findsOneWidget);
    await tester.tap(connectFinder);

    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (find.bySubtype<OutlinedButton>().evaluate().isEmpty &&
        DateTime.now().isBefore(deadline)) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.bySubtype<OutlinedButton>(), findsOneWidget);
  });

  testWidgets(
    'wifi dropdown lists scanned networks and connects',
    skip: !_expectWifiUi,
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      if (!getIt.isRegistered<WifiManager>()) {
        await configureDependencies();
      }

      await tester.pumpWidget(const MedLinkConnectApp());
      await tester.pump(const Duration(seconds: 1));

      final diagnosticsFinder = find.byType(NetworkDiagnosticsView);
      expect(diagnosticsFinder, findsOneWidget);
      final controller = Provider.of<HomeController>(
        tester.element(diagnosticsFinder),
        listen: false,
      );

      final scanDeadline = DateTime.now().add(const Duration(seconds: 30));
      while (controller.wifiNetworks.isEmpty &&
          controller.wifiScanError == null &&
          DateTime.now().isBefore(scanDeadline)) {
        await tester.pump(const Duration(milliseconds: 500));
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
      expect(controller.wifiScanError, isNull);
      expect(controller.wifiNetworks, isNotEmpty);
      final dropdownFinder = find.byType(DropdownButton<String>).first;
      final dropdown = tester.widget<DropdownButton<String>>(dropdownFinder);
      expect(dropdown.items, isNotNull);
      expect(dropdown.items!.length, controller.wifiNetworks.length + 1);
      for (final ssid in controller.wifiNetworks) {
        expect(
          dropdown.items!.any((item) => item.value == ssid),
          isTrue,
          reason: 'Falta la red $ssid en el desplegable',
        );
      }

      final current = await controller.wifiManager!.getCurrentConnectionInfo();
      expect(current.ssid, isNotEmpty);
      controller.selectedWifiSsid = current.ssid;
      controller.manualWifiCtrl.text = current.ssid;
      await tester.pump();

      final connectButton = find.byIcon(Icons.wifi);
      expect(connectButton, findsOneWidget);
      await tester.ensureVisible(connectButton);
      await tester.tap(connectButton);
      await tester.pump();

      final connectDeadline = DateTime.now().add(const Duration(seconds: 60));
      while (controller.busy && DateTime.now().isBefore(connectDeadline)) {
        await tester.pump(const Duration(milliseconds: 500));
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }

      expect(controller.busy, isFalse);
      expect(controller.guidanceIsError, isFalse);
      expect(controller.currentWifiSsid, current.ssid);
      expect(controller.gatewayCtrl.text.trim(), isNotEmpty);
      expect(controller.ifaceCtrl.text.trim(), isNotEmpty);
    },
  );
}
