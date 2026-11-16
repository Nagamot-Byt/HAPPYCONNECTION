import 'package:get_it/get_it.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:injectable/injectable.dart';
import 'injection.config.dart';
import 'rdp_session.dart';
import 'settings_storage.dart';
import 'theme_controller.dart';
import '../features/rdp_session/default_rdp_session.dart';

final getIt = GetIt.instance;

@InjectableInit(
  initializerName: 'init',
  preferRelativeImports: true,
  asExtension: true,
)
Future<void> configureDependencies() async {
  await getIt.init();
  if (!getIt.isRegistered<ThemeController>()) {
    getIt.registerLazySingleton<ThemeController>(
      () => ThemeController(getIt<SettingsStorage>()),
    );
  }
  if (!getIt.isRegistered<RdpSession>()) {
    getIt.registerLazySingleton<RdpSession>(() => DefaultRdpSession());
  }
}

@module
abstract class AppModule {
  @preResolve
  Future<SharedPreferences> get prefs => SharedPreferences.getInstance();
}
