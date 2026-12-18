# Changelog

Todas las versiones relevantes de MedLink Connect.

## [Unreleased]

### Añadido

- Motor RDP embebido (FreeRDP 3) para macOS e iOS mediante el plugin local
  `packages/medlink_rdp_darwin`, con el mismo canal
  `com.medlinkconnect/rdp_session` que Linux: textura Flutter basada en
  `CVPixelBuffer`, portapapeles, certificados TOFU, entrada de ratón y
  teclado y eventos de estado.
- El diagnóstico automático tras un fallo y el ajuste de resolución al
  redimensionar se aplican también en macOS/iOS cuando el motor embebido está
  disponible.
- Script `scripts/bundle_macos_freerdp.sh` y compilación de macOS con FreeRDP
  de Homebrew; los workflows de macOS instalan `freerdp`.

## [0.2.1] - 2026-12-07

### Añadido

- Protocolo de validación en campo para el piloto hospitalario en Windows y
  Linux (`docs/PILOTO_PRUEBAS_CAMPO.md`).
- Gate de calidad (`quality-gate`), verificación de artefactos `.deb`/Windows/APK,
  notas automáticas desde `CHANGELOG.md`, compilación `.aab` y soporte opcional
  de firma de release Android en `.github/workflows/build-desktop.yml`.

### Cambiado

- Refactorización ARQ-01: extracción de `RemoteDesktopView`
  (`lib/features/rdp_session/remote_desktop_view.dart`), tablas de teclado en
  `lib/features/rdp_session/keyboard_mapping.dart` y `ConnectionTroubleshooter`
  (`lib/features/health_check/connection_troubleshooter.dart`) desde
  `RdpSessionScreen` y `HomeController`, manteniendo intactas las APIs públicas.
- Actualización de `README.md` y `dist/README_INSTALADORES.md` para reflejar el
  cliente FreeRDP 3 embebido en Linux, el uso de `passwd-file` temporal en
  `nmcli` y la versión `0.2.1`.

## [0.2.0] - 2026-12-06

### Añadido

- Backend de audio `rdpsnd` (`sys:medlink`) para sesiones RDP embebidas en Linux
  mediante carga dinámica de `libasound.so.2` (`rdp_audio.cc`), manteniendo
  encadenado el proveedor de canales estáticos entre reconexiones.
- Modo pantalla completa en `RdpSessionScreen` con barra flotante
  (`ExcludeFocus` y retención de foco en el escritorio remoto), botones de
  `Ctrl+Alt+Del` y reconexión manual en barra, y selector persistente para
  alternar entre cliente RDP integrado y externo (`preferEmbeddedRdp`).
- Callback `VerifyChangedCertificateEx` en `rdp_engine.cc` para gestionar
  rotación de certificados y huellas previas mediante flujo TOFU.
- Suites de pruebas de presión y E2E:
  - `linux/runner/rdp_engine_stress_test.cc`: registro concurrente de audio,
    ciclos rápidos de reconexión/reset TCP, aborto en socket tarpit bajo carga
    de portapapeles/entrada y 6 motores paralelos.
  - `linux/runner/rdp_engine_e2e_test.cc`: negociación real X.224 + TLS
    (`libssl.so.3` + certificados X.509 con `openssl`) validando certificado
    desconocido, aceptación TOFU, rotación y `ignore_certificate`, además de la
    cadena `rdpsnd`/`cliprdr` (ejecutados en `ctest` y `verify_freerdp_build.sh --stress`).
  - `test/features/rdp_session/rdp_session_stress_test.dart`: ráfagas de
    entrada, debounce de redimensionamiento, desmontaje durante creación
    asíncrona, deduplicación de portapapeles, multiplexado multisesión y
    alternancia embebido/externo (`317` pruebas Flutter).
  - `integration_test/app_integration_test.dart` ampliado con ciclo de vida de
    `DefaultRdpSession` y `RdpSessionScreen` sobre `com.medlinkconnect/rdp_session`.

### Corregido

- Condición de carrera en `clipboard_event` protegida con `clipboard_mutex` y
  guarda `Session::destroyed` en `rdp_session_plugin.cc` para evitar notificar
  frames tras destruir una sesión.
- Reenvío de movimiento sin clic (`onPointerHover`), liberación segura de teclas
  cuando el modificador se suelta primero (`_pressedScancodes`), cancelación de
  `_retryTimer` al reconectar y bloqueo de UI durante el handshake `connecting`.
- Endurecimiento nativo multiplataforma: descarga asíncrona de llamadas en
  Windows/Linux, timeouts con `CancelIoEx`/`timeout -k 3`, limpieza de secretos
  Wi-Fi en memoria (`SecureZeroMemory` / borrado volátil PSK), `ioScope` en
  Android, `NWPathMonitor` en iOS y acotamiento de `runShellSync` en macOS.

## [Sin publicar] - 2026-11-09

### Añadido

- Cliente RDP embebido para Linux basado en FreeRDP 3 y una textura de
  Flutter (`com.medlinkconnect/rdp_session`): sesión independiente por
  conexión, entrada de ratón/teclado, escalado nativo del frame y detección
  en tiempo de ejecución de la capacidad del motor. Si el binario se compiló
  sin FreeRDP, la app avisa y usa el cliente externo.
- Portapapeles de texto entre el escritorio local y la sesión RDP embebida
  mediante el canal `cliprdr` de FreeRDP: el texto copiado en remoto llega al
  portapapeles local y los cambios locales se anuncian al servidor (sondeo de
  2 s, solo texto).
- Atajos de teclado por posición física (USB HID → PS/2 set 1), de modo que
  Ctrl+C, Ctrl+V o Alt+Tab funcionan en teclados no-US; el texto normal sigue
  enviándose como Unicode para respetar la distribución remota.
- Opción de aceptar certificados no confiables por sesión (desactivada por
  defecto) y mensajes localizados para el motor no disponible.
- `scripts/verify_freerdp_build.sh`: compila y ejecuta el motor contra las
  bibliotecas reales de FreeRDP 3 sin instalar paquetes ni usar root.
- Opción CMake `MEDLINK_REQUIRE_FREERDP`, conectada a la variable de entorno
  del mismo nombre: `scripts/build_linux.sh` la activa por defecto, de modo
  que un empaquetado sin `freerdp3-dev`/`libwinpr3-dev` falla con instrucciones
  en vez de distribuir un binario que siempre cae al cliente externo. Para
  permitir ese modo se usa `MEDLINK_ALLOW_EXTERNAL_RDP=1`.
- El `.deb` declara `libfreerdp3-3` y `libwinpr3-3` cuando el binario enlaza
  FreeRDP, recomienda `freerdp3-x11` y el CI instala las cabeceras.
- Instalación del cliente externo en segundo plano con timeout, sin bloquear
  el hilo de UI, y aviso `ldd` en el instalador portable.
- Pruebas de `DefaultRdpSession` y de la pantalla de sesión RDP, además de la
  rama embebida del workflow y la detección de capacidad en `HomeController`.
- Pruebas de integración con `integration_test`:
  - arranque real de la app con los plugins nativos registrados;
  - conexión TCP real contra un socket local mediante el canal de diagnóstico;
  - lectura real de interfaces y ruta por defecto mediante el canal de rutas.
- Pruebas de integración opt-in para red hospitalaria real:
  `RDP_TEST_HOST`, `RDP_TEST_PORT`, `EXPECT_WIFI`, `ROUTE_TEST_CIDR`,
  `ROUTE_TEST_GATEWAY` y `ROUTE_TEST_INTERFACE`.
- Firmado de release Android mediante `android/key.properties` (plantilla en
  `android/key.properties.example`); si falta el archivo se usa la clave de
  depuración para builds locales.
- Auditoría de conectividad y estado del proyecto con calificación 834/1000:
  `docs/audits/AUDITORIA_2026-11-09.md`.
- Job `build-android` en CI (Java 17 + Flutter 3.27.4) que compila
  `flutter build apk --release` y publica el APK como artefacto, para validar
  Android en cada push/PR sin depender de un SDK local.
- CI: job `build-linux` con `MEDLINK_REQUIRE_FREERDP=1` que compila el motor
  embebido y ejecuta el smoke test nativo con `ctest`; job `macos` que compila
  y empaqueta el `.app`; los workflows se disparan también en ramas
  `build/**`, `feat/**` y `fix/**`, no solo en `master`/`main`.
- Test nativo `rdp_engine_smoke_test` (CTest) que arranca el motor contra un
  puerto local cerrado y verifica el ciclo de estados y que `Stop()` no cuelga.
- Suite ampliada a 296 pruebas: cubre el arranque `main()`, el flujo completo
  de pasos del workflow, el diálogo de restablecer ajustes, fallos de
  DNS/ICMP/TCP con causa, selección de servidor con error, cliente/manejador
  RDP ausente, Wi-Fi que nunca confirma, fallback de gateway y
  `checkTcpPortDetailed`.

### Cambiado

- Túnel dividido sin configuración manual: se eliminó el campo «Subredes del
  hospital». Ahora la app resuelve el servidor RDP (preset o IP) y crea rutas
  `/32` automáticas vía el gateway hospitalario; si la resolución falla,
  continúa sin túnel. La verificación de rutas del solucionador también usa
  esas rutas automáticas.
- ARQ-01: el estado y la lógica Wi-Fi de `HomeController` se extrajeron a
  `WifiConnectionCoordinator` (escaneo de SSIDs, conexión actual, confirmación
  del SSID objetivo y resolución de la selección) y la selección de presets de
  servidor a `ServerPresetSelector` (catálogo hospitalario, aplicación y
  diagnóstico de latencia TCP con reintentos). La API pública del controlador
  no cambia y este pasa de 1380 a 1190 líneas.
- `flutter_secure_storage` migrado de 9.2.4 a 10.3.4: el backend macOS pasa a
  `flutter_secure_storage_darwin` (el paquete `..._macos` está discontinuado) y
  se retira `encryptedSharedPreferences` (obsoleto en Android). La API de
  `SettingsStorage` no cambia.

### Eliminado

- Bridge nativo stub `medlink_rdp_bridge` (`jni_bridge.cpp`,
  `engine_bridge.c`, `RdpBridge.kt`) ya no se empaqueta en el APK Android: nada
  lo invocaba y su stub simulaba conexiones RDP.
- PoC aislado de RDP móvil eliminado del repositorio: `lib/mobile_rdp/`,
  `native/bridge/` e `ios/Runner/RDP/` no estaban referenciados por la app, el
  build ni el proyecto Xcode. El submódulo `native/freerdp` se conserva como
  referencia y sigue fuera de los instaladores.
- `ndkVersion` y TODO de plantilla retirados de `android/app/build.gradle.kts`
  al desaparecer el único build nativo de la app.

### Corregido

- Cuelgues de conexión (auditoría 2026-11-15): toda operación de plataforma
  pasa por `ConnectionAttempt`, con presupuesto global de 75 s y cancelación
  explícita. Las rutas usan `run_privileged_timeout` (30 s) y el código 124 se
  reporta como «tiempo máximo excedido» en vez de dejar la UI esperando. Hay
  botón **Cancelar** durante el intento y el túnel se revierte al cancelar.
- La auto-selección de servidor ya no sustituye el host por el primer preset
  cuando ninguno responde: conserva el host actual y avisa, en lugar de
  garantizar un timeout posterior.
- La sesión embebida distingue fallos transitorios de un motor ausente: un
  fallo al crear la sesión ya no deshabilita el botón para siempre, se puede
  reintentar y aparece «Abrir con cliente externo» (Remmina/xfreerdp).
- La reconexión automática comprueba antes que el host siga siendo alcanzable
  por TCP; si la red cambió, lo dice en lugar de agotar reintentos a ciegas.
- Cambiar el tamaño de la ventana solicita una nueva resolución remota
  (reconexión con debounce), en vez de estirar la imagen con filtro
  nearest-neighbour.
- Ciclo de vida del motor nativo: los callbacks idle de frames ya no capturan
  el plugin (posible use-after-free al cerrar o hacer hot restart), las
  texturas se desregistran al destruir, los frames se limitan a ~30 fps y
  `Stop()` espera como máximo 2 s antes de abandonar el hilo de forma segura.
- El pipeline de frames usa una conversión vectorizada (palabra de 32 bits en
  vez de bucle por byte) y el escalado copia píxeles completos.
- Confirmación Wi-Fi unificada entre «Conectar Wi-Fi» y «Conectar y abrir RDP»
  (dos lecturas estables, mismo backoff) y caché de diagnóstico de 30 s para
  no sondear dos veces la misma red.
- El cliente externo ya no se instala con `apt-get`/root durante el arranque:
  solo se instala cuando el usuario pide conectar o abre el fallback externo.
- El rollback del túnel verifica que no queden rutas activas y las muestra con
  una advertencia si el `ip route del` no las retiró todas.
- `_cidrCovers` ya no considera que una ruta `/0` cubre cualquier destino.
- Catálogo de presets configurable por despliegue con
  `--dart-define=MEDLINK_SERVER_PRESETS='[...]'`, manteniendo el catálogo HUV
  como valor por defecto.
- Certificados RDP: el motor registra `VerifyCertificateEx` y reporta estado
  `certificate` con la huella del servidor. La app pide confirmación explícita,
  recuerda la huella aceptada por `host:puerto` y la reutiliza, en lugar de
  fallar con un error TLS genérico. La contraseña nunca se persiste.
- La sesión embebida se abre a la resolución física de la ventana (× ratio de
  píxeles) y se dibuja con filtro nearest-neighbour, así que el escritorio
  remoto deja de verse ampliado y borroso en pantallas HiDPI.
- Si la conexión se corta sola, la pantalla reconecta hasta 3 veces con espera
  exponencial (1 s, 2 s, 4 s) reutilizando las credenciales en memoria; una
  desconexión manual cancela los reintentos.
- La pantalla de sesión usa el `RdpSession` registrado en el contenedor de
  dependencias y libera solo la sesión nativa que abrió, sin cerrar la
  instancia compartida.
- El plugin `com.medlinkconnect/rdp_session` libera motores, texturas y canal
  al destruirse, en vez de quedar reservado tras un hot restart.
- El paquete `.deb` declara `libgtk-3-0t64 | libgtk-3-0`, porque en Ubuntu
  24.04 el paquete GTK se renombró con el prefijo `t64`.
- En Linux, el registro automático del manejador `rdp://` reconoce también el
  binario `xfreerdp3` (nombre que usa Debian/Ubuntu para FreeRDP 3), no solo
  `xfreerdp`; antes el modo externo fallaba aunque FreeRDP estuviera instalado.
- `DefaultRdpSession` mantiene una suscripción y un recurso nativo por sesión:
  antes la segunda sesión cancelaba la suscripción de la primera y `dispose()`
  solo destruía la última, lo que rompía las conexiones múltiples.
- La auto-selección del mejor servidor ahora ocurre después de instalar el
  túnel dividido: se pre-enrutan las rutas `/32` de todos los presets
  candidatos y, tras elegir, se aseguran las rutas del host final antes de
  lanzar RDP (P0-1/P0-5).
- Si el resolver del sistema falla antes de que exista la ruta, las rutas `/32`
  se resuelven consultando directamente el gateway hospitalario con `nslookup`
  (timeout corto en Windows/Linux/macOS) (P0-2).
- Windows y Linux ya no abortan por falta de elevación o por una ruta
  preexistente: continúan con RDP directo si el servidor responde en TCP, y los
  gestores de rutas aceptan una ruta existente en la interfaz objetivo
  (P0-3/P0-4).
- Un escaneo Wi-Fi fallido ya no deja SSIDs obsoletos en la lista: el estado se
  vacía y la UI no ofrece redes que podrían no existir (CON-05).
- El fallback sin túnel dividido en Android ahora captura
  `PrivilegeRequiredException` (falta de root) y continúa con RDP sobre la red
  existente en lugar de abortar.
- `InputSanitizer.sanitizeCidr` canonicaliza la dirección de red y rechaza
  prefijos `/0`; se evita agregar rutas por defecto desde la aplicación.
- `ConnectionWorkflowService` refresca gateway/interfaz tras conectar a otra
  Wi-Fi, ignora rutas por defecto de interfaces que no son la Wi-Fi activa y no
  exige gateway/interfaz en iOS/macOS.
- `HomeController` conserva el gateway guardado al iniciar, omite la gestión
  Wi-Fi en plataformas sin canal nativo y no intenta limpiar rutas en iOS/macOS.
- Windows: perfiles WLAN se escriben con overwrite y reintento
  `WLAN_PROFILE_USER`; se eliminan conflictos de rutas tracked/misma interfaz,
  se evita exigir elevación cuando no hay nada que borrar y se ignoran
  interfaces desconectadas en la ruta por defecto.
- Linux: la contraseña Wi-Fi ya no viaja en `argv`; se usa `passwd-file` temporal
  (0600) con `nmcli connection up` y perfil `medlink-<ssid>` como fallback. Las
  rutas validan conflictos sin borrar rutas ajenas y rechazan `/0`.
- Android: se rastrean rutas por destino/gateway/interfaz, se evita borrar rutas
  no creadas por la app, se rechaza `/0`, se corrigen coincidencias `/32` y la
  ruta por defecto usa `activeNetwork` antes de recurrir a Wi-Fi; ping se limita
  a 2 s por intento.
- iOS/macOS: `removeRoute` y `disableSplitTunnel` son no-op exitoso,
  `verifyRoutes` devuelve lista vacía y `enableSplitTunnel` sigue fallando para
  activar el fallback.
- macOS: diagnósticos con `Network.framework` (TCP 3389, 5 s) y lectura de la
  ruta por defecto con `SCDynamicStore`; detección de cliente RDP con
  `NSWorkspace` sin depender de `osascript`.
- Los timeouts de diagnóstico TCP usan un límite global de ~9 s con máximo 4 s
  por dirección; ping se limita a 2 s por intento.
- Las subredes vacías ya no bloquean Android, iOS ni macOS; el host RDP puede
  quedar vacío si se autoselecciona un preset, y gateway/interfaz solo se exigen
  en Windows/Linux. La UI oculta el selector de perfil RDP y los controles Wi-Fi
  en plataformas sin soporte nativo.
- El workflow pre-verifica cada subred antes de habilitar el túnel y solo
  persiste para limpieza las rutas que realmente faltaban; un fallo de
  verificación no registra rutas ajenas. Las subredes se deduplican antes de
  llegar a la capa nativa.
- Windows: agregar rutas ya no elimina rutas externas para el mismo destino; si
  existe una ruta ajena se devuelve `conflicto_ruta`. La gestión WLAN detecta
  seguridad open/WEP/enterprise/PSK/SAE, no sobrescribe perfiles empresariales y
  solo crea perfiles abiertos cuando corresponde.
- Disponibilidad y lanzamiento RDP coherentes en Windows, Linux, iOS y macOS:
  se comprueban handlers/URI reales con fallback `ms-rd-web://`, se captura
  `MissingPluginException` y el perfil RDP solo se envía en Windows.
- Diagnóstico: `NetworkProbeResult` y `checkTcpPortDetailed` asocian cada causa
  de fallo a su sonda, evitando carreras entre presets; el troubleshooter deja
  de atribuir fallos TCP a ping.
- `InputSanitizer.sanitizeHostname` valida etiquetas DNS (sin puntos
  consecutivos, guiones en extremos ni nombres de más de 253 caracteres) y
  `SettingsStorage.init()` tolera fallos individuales de secure storage.

### Cambiado

- Mensajes y errores de `ConnectionWorkflowService` localizados es/en; el
  servicio recibe `AppLocalizations` desde el controlador.
- `HomeController` delega presets/logs en `home_models.dart` y la clasificación
  de errores en `error_guidance.dart`.
- Android `compileSdk`/`targetSdk` actualizados a 36.
- README declara explícitamente macOS/iOS sin split tunnel en este release.

### Verificación

- `flutter analyze lib test integration_test`: sin incidencias.
- `flutter test --coverage`: 301 pruebas correctas (unitarias y de widget) con
  Flutter 3.27.4 / Dart 3.6.2.
- Cobertura de líneas (alcance `lib`, convención de auditorías previas):
  93,79 % (2627/2801) con el cliente embebido y el nuevo flujo cancelable
  incluidos. La cobertura baja respecto a 95,83 % porque las ramas nuevas de
  cancelación, fallback externo y reconexión no se ejercitan todas.
- `flutter build linux --debug`: correcto; compila el plugin de sesión, rutas y
  la rama del motor sin FreeRDP (este equipo no tiene `freerdp3-dev`).
- Suites:  `HomeController` (87), `RdpSessionScreen` (15), `DefaultRdpSession`
  (24), workflow (43), widgets de UI (25), `DefaultRouteManager` (21),
  `DefaultRdpLauncher` (15) y `DefaultWifiManager` (11) con los canales
  nativos mockeados vía `TestDefaultBinaryMessengerBinding`; además, la
  navegación de `HomeScreen` a la sesión embebida y la liberación del túnel al
  cerrarla.
- `flutter test integration_test/app_integration_test.dart -d linux`: 3
  pruebas correctas (arranque, TCP local y lectura de rutas) y 1 opt-in
  omitida sin variables de red hospitalaria.
- Builds release Linux, APK Android y AAB Android correctos; APK con
  `minSdk 21`, `targetSdk 36` y `compileSdk 36`.
- Pendiente de validación externa: Wi-Fi/root/rutas/RDP en hardware real y CI
  Windows/macOS/iOS con los cambios publicados.

## [0.1.0] - 2026-10-30

Primera versión publicable con empaquetado de escritorio para Windows y Linux.

### Añadido

- Flujo guiado Wi-Fi → gateway/interfaz → rutas estáticas → TCP:3389 → RDP.
- Diagnóstico de red y rutas, perfiles RDP adaptativos y rollback automático.
- Internacionalización completa español/inglés de interfaz, guías y registros.
- Empaquetado de escritorio en un clic:
  - Windows: bundle, ZIP portable e instalador Inno Setup.
  - Linux: instalador autoejecutable `.run`, `.tar.gz` portable y `.deb`.
- Pipeline de GitHub Actions para generar artefactos de Linux y Windows y
  publicarlos en GitHub Releases al crear un tag `v*`.
- Accesos directos de escritorio y menú de aplicaciones en ambos instaladores.
- Logs estructurados con nivel de error explícito (sin emojis) y semántica de
  accesibilidad para estado, pasos y registros.
- Tema claro/oscuro aplicado también al fondo de la aplicación.

### Cambiado

- Documentación reorganizada: auditoría en `docs/audits/` y notas de release
  consolidadas en este changelog.
- README actualizado con instalación, compilación en un clic y enlaces de
  descarga.

### Corregido

- Hallazgos de la auditoría ToT 2026-10-29, incluido UI-01 (localización).
- Flujo de conexión endurecido con validaciones y limpieza segura de rutas.
- Clasificación de errores mediante tipos (`MedLinkErrorType`) en lugar de
  comparar texto o emojis.
- Diagnóstico dirigido al host RDP o gateway, con la causa real de fallo visible
  en el registro.
- Validación estricta de interfaces en Android y eliminación del force-unwrap
  del motor Flutter en iOS.
- Build de Windows en cada push/PR al ejecutar el pipeline de escritorio.
- Build Android reparado: el módulo `app` ahora aplica los plugins de Android,
  Kotlin y Flutter Gradle, y el NDK queda alineado con las dependencias
  (`27.0.12077973`).
- Rutas Android endurecidas: lectura de shell sin bloqueo, timeout de 20 s,
  seguimiento sincronizado de rutas, rollback exacto por `via`/`dev`,
  verificación con parseo estricto y errores de `flush/clear` ya no silenciosos.
- Linux: `pkexec` solo se usa como fallback ante fallos de privilegios, y
  `flushDns` devuelve error si todas las estrategias fallan.
- Controlador: notificaciones protegidas tras `dispose`, reset abortado si no
  se pueden retirar rutas previas, SSID vacío persistido explícitamente,
  deduplicación de redes y diagnóstico con gateway/interfaz recién sincronizados.
- El túnel ya no se marca inactivo cuando el rollback de rutas falla.
- `DefaultRouteManager.verifyRoutes` valida subredes, gateway e interfaz antes
  del canal nativo.
- Apple CI actualizado a `macos-15`; `pod install` ya no oculta fallos.

### Verificación

- `flutter analyze lib test`: sin incidencias.
- `flutter test --coverage`: 67 pruebas correctas; cobertura de líneas 63,3 %
  (1072/1694).
- Build Linux release validado localmente.
- Build Windows e instalador generados por CI.
- Build Android validado localmente: APK debug, APK release y AAB release, con
  artefactos en `dist/Android/` (firma de depuración).
