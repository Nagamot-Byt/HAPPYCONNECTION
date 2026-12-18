# medlink_rdp_darwin

Backend nativo del motor RDP embebido (FreeRDP 3) para MedLink Connect en
macOS e iOS. Registra el canal `com.medlinkconnect/rdp_session` y una textura
Flutter (`FlutterTexture` + `CVPixelBuffer` BGRA) que muestra el escritorio
remoto. La lógica Dart (pantalla de sesión, diagnóstico automático tras un fallo
y ajuste de tamaño al redimensionar) es la misma que en Linux.

## Estructura

- `darwin/Classes/MedlinkRdpPlugin.h`, `medlink_rdp_plugin.mm`: plugin
  Objective-C++ y textura.
- `darwin/engine/`: motor FreeRDP compartido con Linux (`rdp_engine.*`) y
  declaración del backend de audio (`rdp_audio.h`). En Apple el audio está
  deshabilitado (`MEDLINK_DISABLE_AUDIO=1`).
- `darwin/medlink_rdp_darwin.podspec`: podspec compartido (`sharedDarwinSource`).

## macOS

Requisitos: macOS 10.14+, Xcode, Flutter y FreeRDP 3 de Homebrew.

```bash
brew install freerdp pkgconf
./scripts/build_macos.sh
```

El podspec detecta FreeRDP con `brew --prefix freerdp` (o `MEDLINK_FREERDP_DIR`)
y define `MEDLINK_HAVE_FREERDP=1`. El script empaqueta las bibliotecas dinámicas
de FreeRDP y sus dependencias dentro de `MedLink Connect.app/Contents/Frameworks`
con `scripts/bundle_macos_freerdp.sh`, de modo que el DMG no depende de Homebrew
en el equipo destino.

Sin FreeRDP el proyecto compila igual, `isEmbeddedRdpAvailable` devuelve
`false` y la app usa el cliente RDP externo. Para permitir ese respaldo en un
empaquetado oficial usa `MEDLINK_ALLOW_EXTERNAL_RDP=1`.

## iOS

El plugin compila y se registra en iOS, pero el motor embebido solo se enlaza
cuando existe una compilación de FreeRDP 3 para iOS. Define
`MEDLINK_FREERDP_IOS_DIR` antes de compilar:

```bash
export MEDLINK_FREERDP_IOS_DIR=/ruta/a/freerdp-ios
# include/freerdp3/freerdp/freerdp.h
# include/winpr3/winpr/winpr.h
# lib/libfreerdp3.a, libfreerdp-client3.a, libwinpr3.a (misma arquitectura/SDK)
./scripts/build_ios.sh --simulator
```

El subproyecto `native/freerdp/` incluye el toolchain de iOS
(`cmake/ios.toolchain.cmake`, `docs/README.ios`) para generar esas bibliotecas
en un Mac con Xcode. Sin `MEDLINK_FREERDP_IOS_DIR` el plugin informa el motor
como no disponible y la app usa el cliente RDP externo (`rdp://` /
`ms-rd-web://`), sin romper la compilación.

## Integración en la app

La dependencia está declarada en el `pubspec.yaml` raíz:

```yaml
medlink_rdp_darwin:
  path: packages/medlink_rdp_darwin
```

Flutter registra `MedlinkRdpPlugin` automáticamente en
`GeneratedPluginRegistrant` de macOS e iOS. Linux no se ve afectado: sigue
usando `linux/runner/rdp_session_plugin.cc` y el mismo motor de
`darwin/engine/`.
