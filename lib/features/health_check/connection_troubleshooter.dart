import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:medlink_connect/core/input_sanitizer.dart';
import 'package:medlink_connect/core/network_diagnostics.dart';
import 'package:medlink_connect/core/rdp_launcher.dart';
import 'package:medlink_connect/core/route_manager.dart';
import 'package:medlink_connect/core/wifi_manager.dart';

/// Ejecuta los diagnósticos rápidos y la revisión integral de conectividad
/// (Wi-Fi, gateway/interfaz, rutas `/32`, cliente RDP, ping y TCP) para
/// [HomeController].
class ConnectionTroubleshooter {
  ConnectionTroubleshooter({
    required this.routeManager,
    required this.networkDiagnostics,
    required this.rdpLauncher,
    required this.l10n,
    required this.onLog,
  });

  final RouteManager routeManager;
  final NetworkDiagnostics networkDiagnostics;
  final RdpLauncher rdpLauncher;
  final AppLocalizations l10n;
  final void Function(String message, {bool isError}) onLog;

  /// Diagnóstico rápido: limpia cachés DNS/ARP y ejecuta ping al objetivo.
  Future<void> runQuickDiagnostics({
    required String rdpHost,
    required String gateway,
  }) async {
    try {
      final dns = await networkDiagnostics.flushDns();
      onLog(dns);
    } catch (e) {
      onLog(l10n.logDnsCacheError('$e'), isError: true);
    }
    try {
      final cache = await networkDiagnostics.clearNetworkCaches();
      onLog(cache);
    } catch (e) {
      onLog(l10n.logArpCacheError('$e'), isError: true);
    }
    final target = _resolveDiagnosticTarget(rdpHost: rdpHost, gateway: gateway);
    if (target == null) {
      onLog(l10n.logDiagnosticsTargetMissing, isError: true);
      return;
    }
    try {
      await _pingTarget(target, useIcmpLabel: false);
    } catch (e) {
      onLog(l10n.logPingFailed(target, '$e'), isError: true);
    }
  }

  /// Revisión integral paso a paso; devuelve la lista de hallazgos accionables.
  Future<List<String>> runFullCheck({
    required bool isWifiSupported,
    required bool requiresNetworkConfig,
    required bool supportsRouteChanges,
    required bool preferMostStableServer,
    bool embeddedRdpActive = false,
    required ({String gateway, String iface}) Function() readNetworkValues,
    required void Function(String gateway, String iface) applyNetworkValues,
    required String Function() readRdpHost,
    required int Function() resolvePort,
    required Future<WifiConnectionInfo?> Function() syncWifiInfo,
    required Future<void> Function() selectBestServer,
    required Future<List<String>> Function(String host) resolveHostCidrs,
    required Future<int?> Function(String host, int port) measureTcp,
    required String Function(int? latencyMs) describeAdaptiveProfile,
  }) async {
    final findings = <String>[];
    var (:gateway, :iface) = readNetworkValues();
    gateway = gateway.trim();
    iface = iface.trim();

    WifiConnectionInfo? wifiInfo;
    if (isWifiSupported) {
      wifiInfo = await syncWifiInfo();
      final updated = readNetworkValues();
      gateway = updated.gateway.trim();
      iface = updated.iface.trim();

      if (wifiInfo == null || wifiInfo.ssid.trim().isEmpty) {
        onLog(l10n.logNoActiveWifiError, isError: true);
        findings.add(l10n.findingNoActiveWifi);
      } else {
        onLog(
          l10n.logCurrentWifiSummary(
            wifiInfo.ssid,
            wifiInfo.interfaceName.isEmpty
                ? l10n.valueNotAvailable
                : wifiInfo.interfaceName,
            wifiInfo.gateway.isEmpty
                ? l10n.valueNotAvailable
                : wifiInfo.gateway,
          ),
        );
      }
    }

    if (gateway.isEmpty || iface.isEmpty) {
      try {
        final info = await routeManager.getPrimaryDefaultRouteInfo();
        gateway = gateway.isEmpty ? (info['gateway'] ?? '').trim() : gateway;
        iface = iface.isEmpty ? (info['interfaceName'] ?? '').trim() : iface;
        if (gateway.isNotEmpty || iface.isNotEmpty) {
          applyNetworkValues(gateway, iface);
        }
      } catch (_) {}
    }

    final network = _validateNetworkConfig(
      gateway: gateway,
      iface: iface,
      requiresNetworkConfig: requiresNetworkConfig,
      findings: findings,
    );

    if (preferMostStableServer &&
        wifiInfo != null &&
        wifiInfo.ssid.trim().isNotEmpty) {
      await selectBestServer();
    }

    final rawHost = readRdpHost().trim();
    final resolvedPort = resolvePort();

    final routeSubnets = await _resolveSubnets(
      rawHost: rawHost,
      supportsRouteChanges: supportsRouteChanges,
      network: network,
      resolveHostCidrs: resolveHostCidrs,
      findings: findings,
    );

    final available =
        embeddedRdpActive || await rdpLauncher.isRdpClientAvailable();
    onLog(
      available ? l10n.logRdpClientAvailable : l10n.logRdpClientUnavailable,
      isError: !available,
    );
    if (!available) {
      findings.add(l10n.findingRdpClientUnavailable);
    }

    if (supportsRouteChanges &&
        routeSubnets != null &&
        network.gateway != null &&
        network.iface != null) {
      final missingRoutes = await routeManager.verifyRoutes(
        hospitalSubnets: routeSubnets,
        gateway: network.gateway!,
        interfaceName: network.iface!,
      );
      if (missingRoutes.isEmpty) {
        onLog(l10n.logRoutesPresent);
      } else {
        final routes = missingRoutes.join(', ');
        onLog(l10n.logRoutesMissing(routes), isError: true);
        findings.add(l10n.findingRoutesMissing(routes));
      }
    }

    final resolvedHost = _validateRdpHost(rawHost, findings);
    if (resolvedHost != null) {
      await _probeHost(
        host: resolvedHost,
        port: resolvedPort,
        measureTcp: measureTcp,
        describeAdaptiveProfile: describeAdaptiveProfile,
        findings: findings,
      );
    }

    return findings;
  }

  String? _resolveDiagnosticTarget({
    required String rdpHost,
    required String gateway,
  }) {
    final trimmedHost = rdpHost.trim();
    if (trimmedHost.isNotEmpty) {
      try {
        return InputSanitizer.sanitizeHostname(
          trimmedHost,
          fieldName: l10n.rdpServer,
        );
      } on ArgumentError catch (e) {
        onLog(
          l10n.logInvalidConfiguration(l10n.rdpServer, '$e'),
          isError: true,
        );
        return null;
      }
    }
    final trimmedGateway = gateway.trim();
    if (trimmedGateway.isNotEmpty) {
      try {
        return InputSanitizer.sanitizeIpv4(
          trimmedGateway,
          fieldName: l10n.gateway,
        );
      } on ArgumentError catch (e) {
        onLog(
          l10n.logInvalidConfiguration(l10n.gateway, '$e'),
          isError: true,
        );
        return null;
      }
    }
    return null;
  }

  ({String? gateway, String? iface}) _validateNetworkConfig({
    required String gateway,
    required String iface,
    required bool requiresNetworkConfig,
    required List<String> findings,
  }) {
    if (gateway.isEmpty || iface.isEmpty) {
      if (requiresNetworkConfig) {
        onLog(l10n.logMissingGatewayInterface, isError: true);
        findings.add(l10n.findingMissingGatewayInterface);
      }
      return (gateway: null, iface: null);
    }

    String? safeGateway;
    String? safeIface;
    try {
      safeGateway = InputSanitizer.sanitizeIpv4(
        gateway,
        fieldName: l10n.gateway,
      );
    } on ArgumentError catch (e) {
      onLog(
        l10n.logInvalidConfiguration(l10n.gateway, '$e'),
        isError: true,
      );
      findings.add(l10n.findingInvalidConfiguration(l10n.gateway));
    }
    try {
      safeIface = InputSanitizer.sanitizeInterfaceName(
        iface,
        fieldName: l10n.networkInterface,
      );
    } on ArgumentError catch (e) {
      onLog(
        l10n.logInvalidConfiguration(l10n.networkInterface, '$e'),
        isError: true,
      );
      findings.add(l10n.findingInvalidConfiguration(l10n.networkInterface));
    }
    if (safeGateway != null && safeIface != null) {
      onLog(l10n.logBaseConfigReady(safeGateway, safeIface));
    }
    return (gateway: safeGateway, iface: safeIface);
  }

  Future<List<String>?> _resolveSubnets({
    required String rawHost,
    required bool supportsRouteChanges,
    required ({String? gateway, String? iface}) network,
    required Future<List<String>> Function(String host) resolveHostCidrs,
    required List<String> findings,
  }) async {
    if (!supportsRouteChanges ||
        network.gateway == null ||
        network.iface == null ||
        rawHost.isEmpty) {
      return null;
    }
    try {
      final autoCidrs = await resolveHostCidrs(rawHost);
      if (autoCidrs.isEmpty) return null;
      return InputSanitizer.sanitizeSubnets(
        autoCidrs,
        fieldName: l10n.hospitalSubnets,
        allowEmpty: true,
      );
    } on ArgumentError catch (e) {
      onLog(
        l10n.logInvalidConfiguration(l10n.hospitalSubnets, '$e'),
        isError: true,
      );
      findings.add(l10n.findingInvalidConfiguration(l10n.hospitalSubnets));
    } catch (_) {
      // Sin resolución DNS no se pueden verificar rutas automáticas.
    }
    return null;
  }

  String? _validateRdpHost(String rawHost, List<String> findings) {
    if (rawHost.isEmpty) {
      onLog(l10n.logMissingRdpHost, isError: true);
      findings.add(l10n.findingMissingRdpHost);
      return null;
    }
    try {
      return InputSanitizer.sanitizeHostname(
        rawHost,
        fieldName: l10n.rdpServer,
      );
    } on ArgumentError catch (e) {
      onLog(
        l10n.logInvalidConfiguration(l10n.rdpServer, '$e'),
        isError: true,
      );
      findings.add(l10n.findingInvalidConfiguration(l10n.rdpServer));
      return null;
    }
  }

  Future<void> _pingTarget(String target, {required bool useIcmpLabel}) async {
    final ping = await networkDiagnostics.ping(target);
    if (ping != null) {
      onLog(
        useIcmpLabel
            ? l10n.logIcmpResult(target, ping)
            : l10n.logPingResult(target, ping),
      );
    } else if (networkDiagnostics.lastProbeError != null) {
      onLog(
        l10n.logPingFailed(target, networkDiagnostics.lastProbeError!),
        isError: true,
      );
    } else {
      onLog(
        useIcmpLabel
            ? l10n.logIcmpUnreachable(target)
            : l10n.logPingUnreachable(target),
        isError: true,
      );
    }
  }

  Future<void> _probeHost({
    required String host,
    required int port,
    required Future<int?> Function(String host, int port) measureTcp,
    required String Function(int? latencyMs) describeAdaptiveProfile,
    required List<String> findings,
  }) async {
    await _pingTarget(host, useIcmpLabel: true);
    final tcp = await measureTcp(host, port);
    if (tcp != null) {
      onLog(l10n.logTcpOpen(port, host, tcp, describeAdaptiveProfile(tcp)));
      return;
    }
    final probeError = networkDiagnostics.lastProbeError;
    onLog(
      '${l10n.logTcpFailed(port, host)}'
      '${probeError == null ? '' : ' ${l10n.logCauseLabel(probeError)}'}',
      isError: true,
    );
    findings.add(l10n.findingRdpDidNotRespond(port));
  }
}
