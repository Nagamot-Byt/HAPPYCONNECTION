# Protocolo de pruebas en campo — Piloto hospitalario

Este documento define las verificaciones mínimas en entorno hospitalario real
(**Windows** y **Linux**) para validar el piloto de MedLink Connect antes de
aprobar despliegue masivo.

## 1. Preparación e integridad de artefactos

1. Descarga los instaladores y `SHA256SUMS.txt` desde GitHub Releases.
2. Verifica las huellas antes de instalar:
   - Linux / macOS:
     ```bash
     sha256sum -c SHA256SUMS.txt --ignore-missing
     ```
   - Windows (PowerShell):
     ```powershell
     Get-FileHash .\MedLinkConnect-Setup.exe -Algorithm SHA256
     ```
3. Confirma los requisitos previos del puesto:
   - **Windows**: `mstsc.exe` disponible, usuario con privilegios de
     **Administrador** para instalar rutas estáticas, y adaptador Wi-Fi activo.
   - **Linux**: `NetworkManager` (`nmcli`) activo y `pkexec` o `sudo` disponible.
     El motor RDP embebido (FreeRDP 3) viaja dentro del paquete
     (`bundle/lib/libfreerdp3.so.3`, `libfreerdp-client3.so.3`, `libwinpr3.so.3`);
     el `.deb` instala además las dependencias de tiempo de ejecución.

## 2. Pruebas automatizadas en vivo (opt-in)

En un equipo conectado (o por conectarse) a la red del hospital con Flutter
disponible, ejecuta `integration_test/live_network_test.dart`
ajustando los parámetros de tu sede:

```bash
flutter test integration_test/live_network_test.dart -d <windows|linux> \
  --dart-define=RDP_TEST_HOST=<ip-o-host-rdp> \
  --dart-define=RDP_TEST_PORT=3389 \
  --dart-define=EXPECT_WIFI=true \
  --dart-define=ROUTE_TEST_CIDR=<ip-rdp>/32 \
  --dart-define=ROUTE_TEST_GATEWAY=<gateway-hospital> \
  --dart-define=ROUTE_TEST_INTERFACE=<interfaz-wifi>
```

> Nota: añade `--dart-define=EXPECT_WIFI_CONNECT=true` únicamente si deseas
> validar una reconexión activa al SSID actual.

## 3. Lista de verificación — Windows

| # | Caso de prueba | Resultado esperado | Estado |
|---|---|---|---|
| W-01 | Instalación con `MedLinkConnect-Setup.exe` | Instala accesos directos normal y *(Administrador)* sin errores | [ ] |
| W-02 | Inicio como **Administrador** y escaneo Wi-Fi | Lista SSIDs disponibles y detecta la red actual con gateway/interfaz | [ ] |
| W-03 | Conexión Wi-Fi hospitalaria | Confirma asociación al SSID objetivo y limpia la contraseña del campo | [ ] |
| W-04 | Auto-selección y túnel dividido `/32` | Instala ruta `/32` vía gateway hospitalario; `route print` muestra el next-hop correcto | [ ] |
| W-05 | Alcance TCP:3389 y apertura de `mstsc.exe` | Abre escritorio remoto con perfil seleccionado; archivo `.rdp` temporal se borra tras cerrar | [ ] |
| W-06 | Desconexión y rollback tras fallo/cancelación | Pulsa **Cancelar** o **Desconectar** y verifica que la ruta `/32` desaparece | [ ] |
| W-07 | Inicio sin elevación (usuario estándar) | Reporta falta de privilegios sin colgarse y degrada a RDP directo si TCP:3389 responde | [ ] |

## 4. Lista de verificación — Linux (cliente FreeRDP 3 embebido)

| # | Caso de prueba | Resultado esperado | Estado |
|---|---|---|---|
| L-01 | Instalación vía `.deb` o `.run` (sin `sudo` en `.run`) | Abre desde el menú de aplicaciones y detecta motor embebido disponible | [ ] |
| L-02 | Escaneo y conexión Wi-Fi (`nmcli`) | Conecta usando `passwd-file` temporal; no quedan credenciales en `ps` ni en disco | [ ] |
| L-03 | Escalado de privilegios (`pkexec` / `sudo`) y rutas `/32` | Solicita autorización y crea la ruta `/32`; al cancelar el diálogo aborta antes de 30 s sin colgar la UI | [ ] |
| L-04 | Handshake TLS + TOFU y autenticación NLA/CredSSP | Muestra huella SHA-256 la primera vez; al confiar, conecta al escritorio Windows Server / 10/11. Con servidores antiguos (TLS 1.0/1.1), reintenta automáticamente con TLS heredado y conecta sin configuración manual | [ ] |
| L-05 | Rotación / olvido de certificado | Al cambiar certificado o pulsar **Olvidar certificado**, vuelve a pedir confirmación | [ ] |
| L-06 | Teclado (`es-ES`), ratón, HiDPI y pantalla completa | Atajos (`Ctrl+C`, `Ctrl+V`, `Alt+Tab`), tildes/`ñ`, `Ctrl+Alt+Del` y barra flotante funcionan; redimensionar ajusta resolución | [ ] |
| L-07 | Portapapeles y audio ALSA | Copiar/pegar texto bidireccional (`cliprdr`) y reproducción de audio (`rdpsnd` si hay dispositivo ALSA) | [ ] |
| L-08 | Respaldo a cliente externo | Al desactivar motor embebido o fallar creación de sesión, abre con Remmina/`xfreerdp3` | [ ] |
| L-09 | Cierre de pantalla de sesión | Desconecta sesión, limpia rutas `/32` y cierra sin congelar GTK | [ ] |

## 5. Registro de incidencias para soporte

Si falla algún caso, recopila antes de cerrar la app:

1. Versión instalada (ej. `0.2.1`) y sistema operativo / arquitectura.
2. Logs visibles en el panel de registro de MedLink Connect.
3. Resultado del botón **Solucionador / Diagnóstico** (SSID, gateway, interfaz, estado de rutas, ping y TCP:3389).
4. En Linux, salida de:
   ```bash
   ip route show
   nmcli -t -f ACTIVE,SSID,DEVICE dev wifi
   ```
5. En Windows, salida de:
   ```cmd
   route print
   netsh wlan show interfaces
   ```
