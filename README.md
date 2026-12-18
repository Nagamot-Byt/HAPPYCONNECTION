# MedLink Connect

Aplicación en Flutter para **Windows**, **Linux**, **macOS** y **iOS** que guía la conexión a una red hospitalaria, prepara el **túnel dividido por rutas estáticas** hacia los servidores internos y abre la sesión **RDP** (con `mstsc.exe` en Windows, el cliente **FreeRDP 3 embebido** en Linux/macOS/iOS o un cliente externo como respaldo).

## Arquitectura (clave)

MedLink Connect **NO** implementa un túnel VPN completo (WireGuard/OpenVPN). Utiliza **rutas estáticas (policy-based routing)**:

1. Conexión a la red Wi-Fi hospitalaria
2. Obtención de gateway e interfaz activa
3. Resolución del servidor RDP (preset o IP) y alta automática de rutas `/32` (`route add` / `New-NetRoute` / `ip route`) vía el gateway hospitalario, sin pedir subredes al usuario
4. Verificación de rutas instaladas
5. Comprobación de alcance TCP:3389 al servidor RDP
6. Apertura de sesión RDP embebida (FreeRDP 3) en Linux, macOS e iOS; en Windows, generación de `.rdp` optimizado y lanzamiento con `mstsc.exe` (cliente externo como respaldo)
7. **Rollback automático** si falla o se cancela tras habilitar rutas

**Flujo end-to-end:** `Wi-Fi → Gateway/Interfaz → Rutas /32 → TCP:3389 → Sesión RDP (embebida o mstsc/externo)`

## Características

- **Wi-Fi**: Escaneo, conexión a redes abiertas o con clave, espera a conexión real con gateway/interfaz
- **Split-tunnel por rutas**: Solo el tráfico al servidor RDP va por la interfaz hospitalaria (rutas `/32` automáticas)
- **Detección robusta**: Gateway/interfaz vía `GetAdaptersAddresses`, PowerShell `Get-NetRoute`, `route print` o `GetIpForwardTable2` (Windows) y `nmcli`/`ip` (Linux)
- **RDP optimizado y embebido**: Perfiles `Adaptativo`, `Máxima estabilidad`, `Máxima velocidad` en Windows (`mstsc.exe`); cliente FreeRDP 3 embebido en Linux, macOS e iOS con portapapeles (`cliprdr`), audio ALSA opcional en Linux (`rdpsnd`), verificación TOFU, modo pantalla completa, diagnóstico automático de red al fallar y ajuste automático de resolución al redimensionar; respaldo a cliente externo
- **Diagnósticos**: Ping, TCP:3389, verificación de rutas, solucionador automático y cancelación cooperativa (`ConnectionAttempt`)
- **Seguridad**: Rollback seguro por tracking LUID/prefijo, borrado solo de rutas con next-hop

## Plataformas

| Plataforma | Estado | Notas |
|---|---|---|
| **Windows** | Validado / Principal | Requiere **Ejecutar como Administrador** para modificar rutas estáticas; usa `mstsc.exe` |
| **Linux** | Validado en CI / Piloto | Cliente RDP embebido (FreeRDP 3) + respaldo externo; Wi-Fi vía `nmcli`; rutas con `sudo`/`pkexec` (pendiente validación en hardware hospitalario real) |
| **macOS** | RDP embebido (FreeRDP 3) / split tunnel no soportado | Requiere `brew install freerdp` para compilar con el motor embebido; sin FreeRDP usa el cliente externo. El split tunnel requiere un helper privilegiado (`SMAppService`) fuera de este release |
| **Android** | Compilable / Piloto | APK y AAB release verificados con `targetSdk 36` (`minSdk 23`). Wi-Fi nativo no implementado: usar una red ya conectada; las rutas requieren root. RDP se abre con un cliente externo |
| **iOS** | RDP embebido si se aporta FreeRDP para iOS / split tunnel no soportado | El motor embebido se activa con `MEDLINK_FREERDP_IOS_DIR` apuntando a librerías estáticas de FreeRDP 3 para iOS; sin ellas usa el cliente externo. El split tunnel requiere `NetworkExtension`, fuera de este release |

En Windows la app genera perfiles Wi-Fi WPA2-PSK. En Linux usa NetworkManager (`nmcli`) y requiere que el servicio esté activo y el usuario tenga permiso para gestionar conexiones. Para redes WPA2-Enterprise o WPA3 debe existir un perfil previo en el sistema operativo.

## Seguridad y limitaciones

- Las credenciales RDP (`usuario` y `dominio`) se guardan cifradas con el
  almacén seguro del sistema. La contraseña Wi-Fi y la contraseña RDP nunca se
  persisten en la configuración de la app.
- En Windows, la clave Wi-Fi se entrega a la API WLAN del sistema (con borrado
  de memoria nativa mediante `SecureZeroMemory`); Windows la conserva en el
  perfil de red administrado por el SO y MedLink Connect no la vuelve a leer.
- En Linux, la clave Wi-Fi se escribe en un archivo temporal `passwd-file`
  (`0600`) con borrado volátil tras pasarlo a `nmcli` y se elimina al terminar
  (nunca se pasa por línea de comandos ni se persiste en MedLink Connect).
- El diagnóstico usa como objetivo el host RDP configurado o, si no existe, el
  gateway de la red hospitalaria. No depende de `8.8.8.8` ni de Internet.
- El submódulo `native/freerdp/` se conserva como referencia y fuente para
  compilaciones iOS; macOS usa FreeRDP 3 de Homebrew y Linux los paquetes del
  sistema o temporales del script de compilación.
- macOS requiere un helper privilegiado para rutas; iOS requiere
  NetworkExtension. Sin ellos, el split tunnel no está soportado en esas
  plataformas.
- El escaneo y conexión Wi-Fi nativos están implementados en Windows y Linux
  (NetworkManager). En macOS, Android e iOS hay que partir de una red ya
  conectada.

## Requisitos (Windows)

- Windows con `mstsc.exe` disponible
- **Permisos de Administrador** (obligatorio para `route add`/`New-NetRoute`)
- Conexión a la red Wi-Fi del hospital

## Requisitos (Linux)

- NetworkManager activo con `nmcli` disponible para escanear y conectar Wi-Fi
- `sudo`/polkit para configurar las rutas del túnel dividido
- Cliente RDP compatible con `rdp://` (Remmina, FreeRDP o similar) para el
  modo externo
- Para compilar el **cliente RDP embebido** se necesitan las cabeceras de
  FreeRDP 3: `freerdp3-dev`, `libwinpr3-dev` y `libfreerdp-client3-3`
  (portapapeles). Para comprobar la integración sin root ni instalar nada:
  `./scripts/verify_freerdp_build.sh`. En tiempo de ejecución el
  paquete `.deb` declara `libfreerdp3-3` y `libwinpr3-3`. El empaquetado
  (`scripts/build_linux.sh`) exige esas cabeceras y falla con instrucciones si
  faltan; para generar a propósito un paquete que use el cliente externo,
  ejecuta `MEDLINK_ALLOW_EXTERNAL_RDP=1 ./scripts/build_linux.sh`.

## Descargas

Los instaladores oficiales se publican en
[GitHub Releases](https://github.com/Nagamot-Byt/HAPPYCONNECTION/releases/latest):

- **Windows**: `dist/Windows/MedLinkConnect-Setup.exe` (instalador 1 clic) o
  `MedLinkConnect_Windows_Portable.zip`.
- **Linux**: `dist/Linux/MedLinkConnect_Linux_x64.run` (doble clic), `.deb` o
  `.tar.gz`.
- **macOS**: `dist/macOS/MedLinkConnect_macOS.dmg` (abrir y arrastrar la app a
  Aplicaciones). El paquete incluye FreeRDP 3 y sus dependencias si se compiló
  con `brew install freerdp`.

## Instalación

### Linux

```bash
./scripts/build_linux.sh
./dist/Linux/MedLinkConnect_Linux_x64.run   # instalador 1 clic
# o: sudo apt install ./dist/Linux/medlink-connect_*_amd64.deb
```

### Windows

Doble clic en `scripts\build_windows.bat` o usa
`dist/Windows/MedLinkConnect-Setup.exe`. El instalador crea accesos directos
normales y de administrador en el escritorio y el menú de inicio.

### macOS

Abre `dist/macOS/MedLinkConnect_macOS.dmg`, arrastra `MedLink Connect.app` a
Aplicaciones y abre la aplicación. Si Gatekeeper la bloquea la primera vez,
haz clic derecho sobre la app y elige “Abrir”. Para compilar con el RDP
embebido instala antes FreeRDP: `brew install freerdp pkgconf`. Para iOS, el
motor embebido requiere definir `MEDLINK_FREERDP_IOS_DIR`; sin ella la app usa
el cliente RDP externo.

## Compilación en 1 clic

Cada plataforma tiene un script que detecta Flutter, compila y deja los
artefactos listos en `dist/`:

| Plataforma | Comando / doble clic | Artefactos |
|---|---|---|
| Windows | `scripts\build_windows.bat` | bundle, ZIP portable, instalador Inno Setup |
| Linux | `./scripts/build_linux.sh` | `.run` autoejecutable, `.tar.gz`, `.deb` |
| macOS | `./scripts/build_macos.sh` | DMG con la app universal |
| Android | `./scripts/build_android.sh` o `scripts\build_android.bat` | `.apk`, `.aab` |
| iOS (macOS) | `./scripts/build_ios.sh [--simulator\|--ipa]` | `.app.zip` o `.ipa` |
| Mobile | `./scripts/build_mobile.sh` | Android + iOS si el host es macOS |

El workflow `.github/workflows/build-desktop.yml` genera y publica los
artefactos de Linux, Windows, macOS y Android en cada tag `v*`; macOS instala
FreeRDP 3 con Homebrew para incluir el motor embebido.

Auditoría repetible: `./scripts/audit.sh` (o `scripts\audit.bat`).

Detalles y requisitos por plataforma en `dist/README_INSTALADORES.md`.

## Documentación

- `CHANGELOG.md` — historial de versiones.
- `docs/PILOTO_PRUEBAS_CAMPO.md` — protocolo de validación en campo (Windows y Linux hospitalarios).
- `docs/audits/` — auditorías técnicas.
- `dist/README_INSTALADORES.md` — empaquetado por plataforma.

## Desarrollo

```bash
flutter pub get
flutter run -d windows
flutter test
flutter analyze
dart format .

# Integración con plugins nativos (Linux/Windows/macOS)
flutter test integration_test/app_integration_test.dart -d linux

# Smoke test nativo del motor RDP embebido (requiere freerdp3-dev/libwinpr3-dev)
flutter build linux --release
ctest --test-dir build/linux/x64/release --output-on-failure

# Pruebas opt-in contra red hospitalaria real
flutter test integration_test/live_network_test.dart -d <device> \
  --dart-define=RDP_TEST_HOST=10.0.0.10 \
  --dart-define=RDP_TEST_PORT=3389

# Catálogo de servidores para otro hospital (los HUV son el valor por defecto)
flutter build linux \
  --dart-define=MEDLINK_SERVER_PRESETS='[{"id":"sede","label":"Sede norte","host":"rdp.sede.huv","port":3389}]'
```

## Licencia

Propietario. Todos los derechos reservados.
