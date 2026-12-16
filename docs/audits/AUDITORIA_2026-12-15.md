# Auditoría de release Linux y protocolo de pruebas en campo

- **Fecha:** 2026-12-15
- **Base analizada:** rama con el respaldo automático de TLS heredado en el motor
  RDP embebido Linux (`linux/runner/rdp_engine.cc`,
  `linux/runner/rdp_engine_e2e_test.cc`) y los ajustes de empaquetado previos.
- **Alcance:** verificación nativa de FreeRDP 3, auditoría estática/pruebas del
  proyecto, evaluación de `docs/PILOTO_PRUEBAS_CAMPO.md` y compilación de los
  paquetes Linux (`0.2.1`).
- **Método:** `./scripts/verify_freerdp_build.sh --stress`,
  `./scripts/audit.sh` y `./scripts/build_linux.sh`.

## 1. Verificación nativa del motor embebido

`./scripts/verify_freerdp_build.sh --stress` terminó con código 0:

- Smoke y stress del motor contra FreeRDP 3.
- Pruebas E2E de certificado, huella confiable, rotación, `cert:ignore`,
  cadena de addins (audio/portapapeles) y **`TestLegacyTlsFallback`**.
- En la prueba heredada, el primer intento contra el servidor TLS 1.0 falla con
  `ERRCONNECT_TLS_CONNECT_FAILED` y el reintento con TLS heredado conecta
  correctamente (`ALL E2E CHECKS PASSED`).

## 2. Auditoría del proyecto

`./scripts/audit.sh` terminó sin errores:

- `dart format --set-exit-if-changed`: 59 archivos, 0 cambios.
- `flutter analyze lib test integration_test`: sin incidencias.
- `flutter test`: 328 pruebas aprobadas.

## 3. Evaluación del protocolo de campo (`docs/PILOTO_PRUEBAS_CAMPO.md`)

Hallazgos y ajustes:

1. **Requisitos Linux desactualizados:** el protocolo exigía las bibliotecas
   `libfreerdp3-3` / `libfreerdp-client3-3` / `libwinpr3-3` del sistema, pero el
   paquete ya embebe FreeRDP 3 en `bundle/lib/`. Se actualizó el apartado 1.
2. **Caso TLS heredado no cubierto:** L-04 no validaba el reintento automático
   con TLS 1.0/1.1 usado para servidores hospitalarios antiguos. Se añadió el
   resultado esperado en L-04.
3. **Cobertura restante:** las pruebas contra el servidor hospitalario real
   (handshake, NLA/CredSSP, TOFU, audio ALSA, portapapeles y teclado) siguen
   siendo manuales y quedan pendientes en la lista de verificación; no pueden
   automatizarse desde este entorno.

## 4. Compilación y empaquetado Linux

`./scripts/build_linux.sh` compiló `flutter build linux --release` con FreeRDP 3
temporal y generó en `dist/Linux`:

- `MedLinkConnect_Linux_x64.run` (11 MB)
- `MedLinkConnect_Linux_x64.tar.gz` (11 MB)
- `medlink-connect_0.2.1_amd64.deb` (9,0 MB)

Recompilación final del 15/12/2026 21:19 con los scripts de build actualizados
(`caf337b`, `751d245`) y el diagnóstico TLS `[medlink-rdp]` del motor:

| Artefacto | SHA-256 |
| --- | --- |
| `MedLinkConnect_Linux_x64.run` | `ad2b7b804463f19ca13d1fb134f5624aed23336c41a89a0a270d1703a8d3bfa3` |
| `MedLinkConnect_Linux_x64.tar.gz` | `c23e37d26740a10f637a062020d0821fe040a76ff96599c8f6816ce6bce96a9d` |
| `medlink-connect_0.2.1_amd64.deb` | `7523a2497603ba2052e6cfa45ff85c85ad17407bbd90ad2457de269d3da97163` |
| `dist/Android/MedLinkConnect_0.2.1.apk` | `f213837dcda24095861c1f8124754c9e3edd50093ce9ad5ebb91e77668ed85d7` |
| `dist/Android/MedLinkConnect_0.2.1.aab` | `947cecf67121033d2fe9b803868029bb3a650dcd9fa8d4307efc1128ba22408a` |

Verificaciones de artefactos:

- `readelf`: el binario declara `RUNPATH [$ORIGIN/lib]`.
- El `.deb` incluye `libfreerdp3.so.3`, `libfreerdp-client3.so.3` y
  `libwinpr3.so.3` en `/usr/lib/medlink-connect/lib/` y depende de las
  bibliotecas de tiempo de ejecución necesarias (GnuTLS, FUSE3, Avahi, ALSA,
  Opus, Kerberos, xkbfile, pixman, OpenSSL).
- El payload del `.run` contiene las tres bibliotecas embebidas.
- Prueba de extracción aislada del `.run`: se ejecutó con `HOME` temporal y
  terminó con código 0; las tres bibliotecas quedaron en
  `~/.local/share/medlink_connect/lib/` y `ldd` las resolvió desde ese
  directorio (`$ORIGIN/lib`), sin ninguna dependencia "not found". No se probó
  en una máquina virtual/sistema limpio real ni se abrió la interfaz gráfica
  sin servidor X.

## 5. Pruebas de sesión y validez de conexión (15/12/2026)

Se ejecutaron las pruebas de sesión y se recompilaron los paquetes:

- `flutter test test/features/rdp_session test/features/rdp_launcher`:
  74 pruebas aprobadas (canal nativo, estados, certificado, reconexión,
  entrada de teclado/ratón, portapapeles y estrés de sesión).
- `./scripts/verify_freerdp_build.sh --stress`: código 0; smoke, stress
  (registro concurrente de audio, reconexiones rápidas, tarpit y motores
  concurrentes) y E2E (`ALL E2E CHECKS PASSED`) con las pruebas de TLS,
  TOFU, rotación de certificado, `ignore_certificate`, reintento TLS heredado y
  sesión RDP completa con servidor FreeRDP en proceso. Esta última verifica
  el handshake MCS/seguridad/activación, el estado `connected` del motor y que
  el servidor recibe usuario, dominio y contraseña. También cubre credenciales
  rechazadas: el servidor rechaza tras recibir Client Info y el motor reporta
  `failed` (nunca `connected`) con el mensaje de error de FreeRDP.
- Guía operativa para repetir la validación contra el servidor real desde la
  red del hospital: `docs/GUIA_VALIDACION_RDP_HOSPITAL.md`.
- `./scripts/build_linux.sh`: código 0; se regeneraron los artefactos en
  `dist/Linux`. Verificado de nuevo `RUNPATH [$ORIGIN/lib]`, resolución de las
  tres bibliotecas FreeRDP desde `bundle/lib/` y su presencia en `.deb`,
  `.tar.gz` y `.run`.
- **Límite de conectividad:** desde este entorno hay salida general a red,
  pero `serv_ginecologico.huv.gov.co` no resuelve por DNS, por lo que la
  validez de la conexión solo se verificó contra el servidor RDP/TLS simulado
  local, no contra el servidor real del hospital.

## 6. Integración del túnel dividido Android (15/12/2026)

- Se registró `SplitTunnelVpnService` en `AndroidManifest.xml` con el permiso
  `android.permission.BIND_VPN_SERVICE` y el intent-filter `android.net.VpnService`.
- El canal `com.medlinkconnect/route_manager` de `MainActivity` usa ahora el
  servicio VPN para `enableSplitTunnel`, `disableSplitTunnel` y `verifyRoutes`:
  solicita consentimiento con `VpnService.prepare` (resultado vía
  `onActivityResult`), inicia/detiene el servicio y verifica las subredes
  activas desde `SplitTunnelState`. Ya no requiere root ni gateway/interfaz
  para el túnel dividido en Android.
- `getPrimaryDefaultRouteInfo` ignora la red VPN activa y devuelve el
  gateway/interfaz de la red física subyacente.
- Se corrigieron dos errores de compilación del servicio Kotlin: dos
  `companion object` en la misma clase y `lock.wait()` sobre `Any`.
- El servicio se promovió a primer plano (`FOREGROUND_SERVICE`,
  `FOREGROUND_SERVICE_SPECIAL_USE`, `POST_NOTIFICATIONS` y
  `foregroundServiceType="specialUse"`) con notificación persistente para que
  el túnel sobreviva mientras el cliente RDP externo está en primer plano.
- Verificación: `./scripts/build_android.sh` terminó con código 0 y generó
  `dist/Android/MedLinkConnect_0.2.1.apk` (49,2 MB) y
  `dist/Android/MedLinkConnect_0.2.1.aab` (23,5 MB); la firma usa la clave de
  debug porque no existe `android/key.properties`. No se probó en un
  dispositivo Android real ni se concedió el permiso VPN en emulador.

## 7. Diagnóstico TLS, paquetes y cierre de calidad (15/12/2026)

- El motor escribe en `stderr` líneas `[medlink-rdp]` con el código de error de
  FreeRDP, el mensaje, si el certificado fue rechazado, si se activó el
  reintento TLS heredado y el resultado final. La guía de campo
  (`docs/GUIA_VALIDACION_RDP_HOSPITAL.md`) indica cómo capturarlas con `tee`.
- `./scripts/verify_freerdp_build.sh --stress` terminó con código 0
  (`ALL E2E CHECKS PASSED`), con las nuevas líneas de diagnóstico visibles.
- `./scripts/audit.sh` terminó sin errores: `dart format` 59 archivos sin
  cambios, `flutter analyze` sin incidencias y 328 pruebas aprobadas.
- `.deb` extraído con `dpkg-deb -x` en un directorio temporal: `ldd` resolvió
  las tres bibliotecas FreeRDP desde `usr/lib/medlink-connect/lib/` y no hubo
  dependencias `not found`; los `Depends` incluyen las alternativas t64.

## 8. Límites

- No se ejecutó el instalador `.deb`/`.run` en una máquina limpia real (solo
  extracción/instalación del `.run` con `HOME` temporal y del `.deb` con
  `dpkg-deb -x`, verificadas con `ldd`), no se abrió la GUI sin servidor X y no
  se probó la conexión contra el servidor RDP hospitalario real (DNS interno no
  resuelve fuera de la red del hospital).
- La integración Android se validó por compilación Kotlin y build de APK
  release; no se probó el consentimiento VPN, la notificación en primer plano
  ni el túnel en un dispositivo/emulador.
- No se ejecutaron workflows de CI ni se hizo push; los cambios de esta ronda
  quedaron en commits locales.
