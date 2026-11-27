import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:flutter_gen/gen_l10n/app_localizations.dart';
import 'package:medlink_connect/core/app_theme.dart';
import 'package:medlink_connect/features/ui/home_controller.dart';
import 'package:medlink_connect/features/ui/widgets/connection_logs_widget.dart';
import 'package:medlink_connect/features/ui/widgets/network_diagnostics_view.dart';
import 'package:medlink_connect/features/ui/widgets/server_selection_panel.dart';
import 'package:medlink_connect/features/ui/widgets/guidance_panel.dart';
import 'package:medlink_connect/features/ui/widgets/connection_action_buttons.dart';
import 'package:medlink_connect/features/ui/widgets/connection_step_indicator.dart';
import 'package:medlink_connect/core/network_diagnostics.dart';
import 'package:medlink_connect/core/route_manager.dart';
import 'package:medlink_connect/core/rdp_launcher.dart';
import 'package:medlink_connect/core/rdp_session.dart';
import 'package:medlink_connect/core/wifi_manager.dart';
import 'package:medlink_connect/core/settings_storage.dart';
import 'package:medlink_connect/core/connection_workflow_service.dart';
import 'package:medlink_connect/core/injection.dart';
import 'package:medlink_connect/core/theme_controller.dart';
import 'package:medlink_connect/features/rdp_session/rdp_session_screen.dart';

class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return ChangeNotifierProvider<HomeController>(
      create: (_) => HomeController(
        settings: getIt.isRegistered<SettingsStorage>()
            ? getIt<SettingsStorage>()
            : null,
        wifiManager:
            getIt.isRegistered<WifiManager>() ? getIt<WifiManager>() : null,
        routeManager: getIt<RouteManager>(),
        networkDiagnostics: getIt<NetworkDiagnostics>(),
        rdpLauncher: getIt<RdpLauncher>(),
        rdpSession:
            getIt.isRegistered<RdpSession>() ? getIt<RdpSession>() : null,
        workflowService: getIt<ConnectionWorkflowService>(),
        l10n: AppLocalizations.of(context)!,
      )..init(),
      child: const _HomeScreenContent(),
    );
  }
}

class _HomeScreenContent extends StatefulWidget {
  const _HomeScreenContent();

  @override
  State<_HomeScreenContent> createState() => _HomeScreenContentState();
}

class _HomeScreenContentState extends State<_HomeScreenContent> {
  HomeController? _controller;
  bool _navigating = false;

  @override
  void initState() {
    super.initState();
    _controller = context.read<HomeController>();
    _controller!.addListener(_handleControllerChange);
  }

  @override
  void dispose() {
    _controller?.removeListener(_handleControllerChange);
    super.dispose();
  }

  void _handleControllerChange() {
    final controller = _controller;
    final request = controller?.pendingSession;
    if (request == null || _navigating) return;

    _navigating = true;
    controller!.consumePendingSession();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        if (!mounted) return;
        await Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => RdpSessionScreen(
              request: request,
              sessionFactory: getIt.isRegistered<RdpSession>()
                  ? () => getIt<RdpSession>()
                  : null,
              settings: getIt.isRegistered<SettingsStorage>()
                  ? getIt<SettingsStorage>()
                  : null,
              launcher: getIt.isRegistered<RdpLauncher>()
                  ? getIt<RdpLauncher>()
                  : null,
              diagnostics: getIt.isRegistered<NetworkDiagnostics>()
                  ? getIt<NetworkDiagnostics>()
                  : null,
            ),
          ),
        );
      } finally {
        if (mounted) {
          controller.consumePendingSession();
          await controller.disconnect();
        }
        _navigating = false;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final controller = context.watch<HomeController>();
    final l10n = AppLocalizations.of(context)!;
    final theme = Theme.of(context);

    final stepColor = switch (controller.step) {
      ConnectionStep.done => AppTheme.successColor(theme.brightness),
      ConnectionStep.error => theme.colorScheme.error,
      _ => theme.colorScheme.primary,
    };

    final stepText = switch (controller.step) {
      ConnectionStep.idle => controller.splitTunnelActive
          ? l10n.statusTunnelActive
          : (controller.loaded ? l10n.statusReady : l10n.statusLoading),
      ConnectionStep.diagnostics => l10n.stepPreparing,
      ConnectionStep.splitTunnel => l10n.stepConfiguringRoutes,
      ConnectionStep.preLaunch => l10n.stepVerifyingTarget,
      ConnectionStep.launchRdp => l10n.stepLaunchingRdp,
      ConnectionStep.done => l10n.stepConnected,
      ConnectionStep.error => l10n.stepError,
    };

    return Container(
      decoration: BoxDecoration(
        gradient: AppTheme.backgroundGradient(Theme.of(context).brightness),
      ),
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          title: Text(l10n.appTitle),
          actions: [
            const _ThemeModeMenu(),
            IconButton(
              tooltip: l10n.resetSettingsTitle,
              onPressed: controller.busy || controller.settings == null
                  ? null
                  : () async {
                      final confirmed = await showDialog<bool>(
                        context: context,
                        builder: (dialogContext) => AlertDialog(
                          title: Text(l10n.resetSettingsTitle),
                          content: Text(l10n.resetSettingsConfirm),
                          actions: [
                            TextButton(
                              onPressed: () =>
                                  Navigator.of(dialogContext).pop(false),
                              child: Text(l10n.cancel),
                            ),
                            FilledButton(
                              onPressed: () =>
                                  Navigator.of(dialogContext).pop(true),
                              child: Text(l10n.resetAction),
                            ),
                          ],
                        ),
                      );
                      if (confirmed == true) {
                        await controller.resetSettings();
                        getIt<ThemeController>().setMode(ThemeMode.system);
                      }
                    },
              icon: const Icon(Icons.restore_outlined),
            ),
            const SizedBox(width: 8),
            Padding(
              padding: const EdgeInsets.only(right: 16.0),
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 300),
                child: Chip(
                  key: ValueKey('${controller.splitTunnelActive}_$stepText'),
                  avatar: Icon(
                    controller.splitTunnelActive
                        ? Icons.vpn_lock
                        : Icons.wifi_protected_setup,
                    size: 18,
                  ),
                  label: Text(stepText),
                  side: BorderSide(color: stepColor),
                ),
              ),
            ),
          ],
        ),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 800),
            child: ListView(
              padding: const EdgeInsets.all(16.0),
              children: [
                Card(
                  elevation: 4,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(20.0),
                    child: Column(
                      children: [
                        Row(
                          children: [
                            AnimatedSwitcher(
                              duration: const Duration(milliseconds: 300),
                              transitionBuilder:
                                  (Widget child, Animation<double> animation) {
                                return ScaleTransition(
                                    scale: animation, child: child);
                              },
                              child: Icon(
                                controller.step == ConnectionStep.done
                                    ? Icons.check_circle
                                    : controller.step == ConnectionStep.error
                                        ? Icons.error
                                        : Icons.circle_outlined,
                                key: ValueKey(controller.step),
                                size: 36,
                                color: stepColor,
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Semantics(
                                container: true,
                                liveRegion: true,
                                label: controller.currentWifiSsid.isEmpty
                                    ? l10n.semanticsConnectionStatus(stepText)
                                    : '${l10n.semanticsConnectionStatus(stepText)}. '
                                        '${l10n.currentWifi(controller.currentWifiSsid)}',
                                child: ExcludeSemantics(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      AnimatedSwitcher(
                                        duration:
                                            const Duration(milliseconds: 300),
                                        child: Text(
                                          stepText,
                                          key: ValueKey(stepText),
                                          style: Theme.of(context)
                                              .textTheme
                                              .titleMedium
                                              ?.copyWith(
                                                fontWeight: FontWeight.w600,
                                                color: stepColor,
                                              ),
                                        ),
                                      ),
                                      if (controller.currentWifiSsid.isNotEmpty)
                                        Text(
                                          l10n.currentWifi(
                                              controller.currentWifiSsid),
                                          style: Theme.of(context)
                                              .textTheme
                                              .bodySmall,
                                        ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 16),
                        ConnectionStepIndicator(controller: controller),
                      ],
                    ),
                  ),
                ),
                GuidancePanel(controller: controller),
                const SizedBox(height: 16),
                const NetworkDiagnosticsView(),
                const SizedBox(height: 16),
                const ServerSelectionPanel(),
                const SizedBox(height: 16),
                ConnectionActionButtons(controller: controller),
                const SizedBox(height: 16),
                const ConnectionLogsWidget(),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ThemeModeMenu extends StatelessWidget {
  const _ThemeModeMenu();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final controller = getIt<ThemeController>();

    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) {
        final mode = controller.mode;
        return PopupMenuButton<ThemeMode>(
          key: const ValueKey('theme-menu'),
          tooltip: l10n.themeModeTitle,
          initialValue: mode,
          onSelected: controller.setMode,
          icon: Icon(
            switch (mode) {
              ThemeMode.light => Icons.light_mode_outlined,
              ThemeMode.dark => Icons.dark_mode_outlined,
              ThemeMode.system => Icons.brightness_auto_outlined,
            },
          ),
          itemBuilder: (context) => [
            _themeItem(
              value: ThemeMode.system,
              current: mode,
              icon: Icons.brightness_auto_outlined,
              label: l10n.themeSystem,
            ),
            _themeItem(
              value: ThemeMode.light,
              current: mode,
              icon: Icons.light_mode_outlined,
              label: l10n.themeLight,
            ),
            _themeItem(
              value: ThemeMode.dark,
              current: mode,
              icon: Icons.dark_mode_outlined,
              label: l10n.themeDark,
            ),
          ],
        );
      },
    );
  }

  PopupMenuItem<ThemeMode> _themeItem({
    required ThemeMode value,
    required ThemeMode current,
    required IconData icon,
    required String label,
  }) {
    final selected = value == current;
    return PopupMenuItem<ThemeMode>(
      key: ValueKey('theme-${value.name}'),
      value: value,
      child: Row(
        children: [
          Icon(icon, size: 20),
          const SizedBox(width: 12),
          Expanded(child: Text(label)),
          if (selected) const Icon(Icons.check, size: 20),
        ],
      ),
    );
  }
}
