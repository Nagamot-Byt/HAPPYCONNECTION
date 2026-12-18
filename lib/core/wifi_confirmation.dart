import 'dart:async';

import 'package:medlink_connect/core/connection_attempt.dart';
import 'package:medlink_connect/core/wifi_manager.dart';

/// Result of confirming that the device really associated with [ssid].
class WifiConfirmation {
  const WifiConfirmation({
    required this.info,
    required this.stable,
  });

  final WifiConnectionInfo info;

  /// True when two consecutive reads reported the target SSID with interface
  /// data. False means the last read matched but the details never settled.
  final bool stable;
}

/// Single source of truth for confirming a Wi-Fi association.
///
/// Previously the workflow polled once per second and accepted the first
/// match, while the coordinator required two stable reads with a different
/// backoff. Both paths now share this helper so "Conectar Wi-Fi" and
/// "Conectar y abrir RDP" behave the same on an unstable network.
Future<WifiConfirmation?> waitForWifiAssociation({
  required Future<WifiConnectionInfo?> Function() read,
  required String ssid,
  bool requireNetworkDetails = true,
  int maxAttempts = 12,
  FutureOr<void> Function()? onWaitingDetails,
  FutureOr<void> Function(WifiConnectionInfo info)? onConfirmed,
  ConnectionAttempt? attempt,
}) async {
  WifiConnectionInfo? lastMatch;
  var stableAttempts = 0;
  for (var attemptIndex = 0; attemptIndex < maxAttempts; attemptIndex++) {
    final delay = Duration(
      milliseconds: attemptIndex == 0 ? 900 : 1400,
    );
    if (attempt != null) {
      await attempt.delay(delay);
    } else {
      await Future<void>.delayed(delay);
    }

    final info = attempt != null ? await attempt.guard(read()) : await read();
    if (info == null) continue;
    if (info.ssid != ssid) {
      stableAttempts = 0;
      continue;
    }
    lastMatch = info;

    if (requireNetworkDetails) {
      final hasInterface = info.interfaceName.trim().isNotEmpty;
      // The gateway can arrive later than the association (DHCP) or be absent
      // on a network without a default route. Confirm with the interface and
      // let the caller resolve the gateway from the routing table if needed.
      if (!hasInterface) {
        if (attemptIndex == 0 ||
            attemptIndex == 3 ||
            attemptIndex == 6 ||
            attemptIndex == 9) {
          await onWaitingDetails?.call();
        }
        stableAttempts = 0;
        continue;
      }
    }

    stableAttempts++;
    if (stableAttempts >= 2) {
      await onConfirmed?.call(info);
      return WifiConfirmation(info: info, stable: true);
    }
  }

  if (lastMatch != null) {
    return WifiConfirmation(info: lastMatch, stable: false);
  }
  return null;
}
