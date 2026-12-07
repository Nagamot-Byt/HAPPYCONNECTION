# MedLink Connect — instaladores de escritorio y móvil

Versión actual: `0.2.1` (definida en `pubspec.yaml`).

Cada plataforma tiene su propia carpeta con un instalador de un solo clic y un
README específico.

## Linux — `dist/Linux/`

| Archivo | Uso |
| --- | --- |
| `MedLinkConnect_Linux_x64.run` | Instalador de un solo clic. Doble clic, sin `sudo`. |
| `medlink-connect_<version>_amd64.deb` | Instalación para Debian/Ubuntu: `sudo apt install ./medlink-connect_*_amd64.deb`. |
| `MedLinkConnect_Linux_x64.tar.gz` | Versión portable: extraer y ejecutar `instalar_medlink_connect.sh`. |
| `README_LINUX.txt` | Instrucciones y solución de problemas. |

Si el `.run` se descargó por navegador y no se abre:

```bash
chmod +x MedLinkConnect_Linux_x64.run
./MedLinkConnect_Linux_x64.run
```

No lo ejecutes con `sudo` ni como root. El instalador copia la aplicación a
`~/.local/share/medlink_connect` y crea los accesos del menú y del escritorio.

El escaneo y la conexión Wi-Fi usan NetworkManager (`nmcli`). Para configurar
las rutas del túnel dividido la app solicita `sudo`/polkit.

## Windows — `dist/Windows/`

| Archivo | Uso |
| --- | --- |
| `MedLinkConnect-Setup.exe` | Instalador de un solo clic (Inno Setup). |
| `MedLinkConnect_Windows_Portable.zip` | Versión portable con instalador `.bat` sin privilegios. |
| `README_WINDOWS.txt` | Instrucciones, modo administrador y requisitos. |

Doble clic en `MedLinkConnect-Setup.exe`. Si SmartScreen muestra una advertencia,
elige “Más información” > “Ejecutar de todas formas”. El instalador es unsigned.

## macOS — `dist/macOS/`

| Archivo | Uso |
| --- | --- |
| `MedLinkConnect_macOS.dmg` | Abrir, arrastrar `MedLink Connect.app` a Aplicaciones y abrir. |
| `README_MACOS.txt` | Instrucciones y advertencias de Gatekeeper. |

La aplicación soporta Intel (x86_64) y Apple Silicon (arm64), requiere macOS
10.14 o posterior y no está notarizada por Apple. En la primera apertura,
en macOS 15 (Sequoia) o posterior ve a Ajustes del Sistema > Privacidad y
seguridad y pulsa “Abrir de todos modos” (en versiones anteriores también
funciona clic derecho > “Abrir”). Requiere tener instalado Windows App /
Microsoft Remote Desktop para el cliente RDP externo.

## Android — `dist/Android/`

| Archivo | Uso |
| --- | --- |
| `MedLinkConnect_<version>.apk` | Instalación directa (`adb install -r ...`). |
| `MedLinkConnect_<version>.aab` | Paquete para Google Play Store. |

Requiere Android 6.0 (API 23) o superior y un cliente RDP externo compatible
con `rdp://` (por ejemplo, Windows App / Microsoft Remote Desktop). Sin
`android/key.properties`, el APK/AAB se firma con la clave de debug (solo para
pruebas; configura tu keystore para distribución real).

## iOS — `dist/iOS/`

| Archivo | Uso |
| --- | --- |
| `MedLinkConnect_<version>.ipa` | Paquete firmado para dispositivo real (`./scripts/build_ios.sh --ipa`). |
| `MedLinkConnect_<version>_unsigned.app.zip` | Compilación sin firma para dispositivo o pruebas con re-firma. |
| `MedLinkConnect_<version>_simulator.app.zip` | Compilación para Simulador iOS (`./scripts/build_ios.sh --simulator`). |

Requiere iOS 12.0 o posterior, compilación en macOS con Xcode y un cliente RDP
externo compatible con `rdp://` / `msrdc://` en el dispositivo.

## Integridad

En los releases publicados en GitHub, `SHA256SUMS.txt` contiene los hashes de
todos los artefactos generados en CI. Verifica con:

```bash
sha256sum -c SHA256SUMS.txt
```

En macOS: `shasum -a 256 -c SHA256SUMS.txt`.

## Recompilar

- Linux: `./scripts/build_linux.sh`
- Windows: `scripts\build_windows.bat` en Windows con Flutter, Visual Studio C++
  e Inno Setup 6.
- macOS: `./scripts/build_macos.sh` en macOS con Flutter y CocoaPods.
- Android: `./scripts/build_android.sh` (o `scripts\build_android.bat` en Windows).
- iOS: `./scripts/build_ios.sh` en macOS con Flutter y Xcode.

El workflow `.github/workflows/build-desktop.yml` ejecuta un `quality-gate`
(`dart format`, `flutter analyze`, `flutter test`), compila Linux, Windows,
macOS DMG y Android (APK + AAB) en ramas `build/**`, ejecución manual o tags
`v*`, y en tags `v*` publica el Release con notas extraídas de `CHANGELOG.md`
y `SHA256SUMS.txt`.

Para firmar el APK/AAB de Android en CI con la clave definitiva de producción
(en lugar del fallback de debug para piloto), define en GitHub Settings >
Secrets and variables > Actions:

- `ANDROID_KEYSTORE_BASE64`: contenido de `medlink-release.jks` codificado en
  base64 (`base64 -w 0 android/medlink-release.jks`).
- `ANDROID_KEYSTORE_PASSWORD`: contraseña del keystore.
- `ANDROID_KEY_ALIAS`: alias de la llave (por ejemplo `medlink-release`).
- `ANDROID_KEY_PASSWORD`: contraseña de la llave.

El workflow `.github/workflows/flutter_ci.yml` valida formato, análisis,
pruebas unitarias/integración y compila Linux + APK Android en pushes y PRs.
El workflow `.github/workflows/build-apple.yml` permite compilar macOS y validar
el Simulador iOS de forma manual (`workflow_dispatch`).
