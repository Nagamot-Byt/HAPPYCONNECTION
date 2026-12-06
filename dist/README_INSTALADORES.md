# MedLink Connect — instaladores de escritorio

Versión `0.1.0`.

Cada plataforma tiene su propia carpeta con un instalador de un solo clic y un
README específico.

## Linux — `dist/Linux/`

| Archivo | Uso |
| --- | --- |
| `MedLinkConnect_Linux_x64.run` | Instalador de un solo clic. Doble clic, sin `sudo`. |
| `medlink-connect_0.1.0_amd64.deb` | Instalación para Debian/Ubuntu: `sudo apt install ./medlink-connect_*_amd64.deb`. |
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

El workflow `.github/workflows/build-desktop.yml` compila Linux, Windows y macOS
DMG en CI (y publica los releases con `SHA256SUMS.txt` en tags `v*`).
El workflow `.github/workflows/flutter_ci.yml` valida pruebas, análisis y compila
Linux + APK Android.
El workflow `.github/workflows/build-apple.yml` permite compilar macOS y validar
el Simulador iOS de forma manual (`workflow_dispatch`).
