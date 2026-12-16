# Guía rápida: validar RDP embebido contra el servidor del hospital

Objetivo: comprobar desde la red del hospital (o VPN institucional) que
MedLink Connect completa el handshake real, valida el certificado, envía las
credenciales y llega al estado conectado contra
`serv_ginecologico.huv.gov.co:3389`.

## 1. Preparar el equipo

1. Conectarse a la red del hospital o a la VPN autorizada.
2. Confirmar que el nombre interno resuelve y el puerto está abierto:

   ```bash
   getent hosts serv_ginecologico.huv.gov.co
   timeout 5 bash -c '</dev/tcp/serv_ginecologico.huv.gov.co/3389' && echo OPEN
   ```

   Si `getent` no devuelve una IP, el equipo no está en la red/VPN correcta;
   no continúe con las pruebas de sesión.

3. Instalar uno de los artefactos de `dist/Linux`:

   ```bash
   ./MedLinkConnect_Linux_x64.run
   # o
   sudo apt install ./medlink-connect_0.2.1_amd64.deb
   ```

4. Verificar que el binario usa el FreeRDP embebido:

   ```bash
   ldd /usr/lib/medlink-connect/medlink_connect | grep -E 'freerdp|winpr'
   ```

   Deben aparecer `libfreerdp3.so.3`, `libfreerdp-client3.so.3` y
   `libwinpr3.so.3` resueltos desde `lib/` del paquete.

## 2. Probar la sesión

0. Abrir MedLink Connect desde una terminal para capturar el diagnóstico del
   motor (`[medlink-rdp]`):

   ```bash
   # Instalación con .run
   ~/.local/share/medlink_connect/medlink_connect 2>&1 | tee ~/medlink-rdp.log
   # Instalación con .deb
   /usr/bin/medlink-connect 2>&1 | tee ~/medlink-rdp.log
   ```

   En el log, `connect failed: code=... cert_rejected=... legacy_tls=...`
   indica la causa: `cert_rejected=true` es rechazo de certificado, un
   `code=131085` (`ERRCONNECT_TLS_CONNECT_FAILED`) con `legacy_tls=false` es
   fallo de negociación TLS y va seguido de `retrying with legacy TLS`; otros
   códigos corresponden a red/transporte/credenciales. La línea `connected
   (legacy_tls=...)` confirma el resultado final.

1. Abrir MedLink Connect e iniciar sesión RDP embebida con:
   - Host: `serv_ginecologico.huv.gov.co`
   - Puerto: `3389`
   - Usuario, dominio y contraseña institucionales.
2. En el primer acceso, confirmar que la huella SHA-256 del certificado
   mostrada coincida con la informada por el área de TI del hospital antes de
   aceptarla (TOFU).
3. Verificar que la sesión alcance el escritorio remoto y que funcionen
   teclado, ratón, portapapeles y audio.
4. Cerrar la sesión y reconectar una vez para confirmar que la huella
   confiable se conserva y no vuelve a pedir confirmación.

## 3. Caso de servidor con TLS antiguo

El motor intenta TLS 1.2 primero y, si el servidor solo acepta TLS 1.0/1.1,
reintenta automáticamente con TLS heredado cuando el certificado no fue
rechazado. En el primer intento es normal ver en consola un error
`ERRCONNECT_TLS_CONNECT_FAILED`; el reintento debe conectar sin intervención.

Si el primer intento falla por TLS y el segundo también falla:

- Rechazar/aceptar el certificado en la ventana corresponde al flujo normal.
- Capturar la salida de consola de la aplicación y el resultado de:

  ```bash
  openssl s_client -connect serv_ginecologico.huv.gov.co:3389 \
    -tls1_0 -cipher 'ALL:@SECLEVEL=0' </dev/null
  ```

  Esto ayuda a distinguir si el servidor exige un protocolo/cifrado
  específico o si bloquea la conexión por red/firewall.

## 4. Registro de la prueba

Anotar en la hoja de campo (L-04 y casos relacionados de
`docs/PILOTO_PRUEBAS_CAMPO.md`):

- Fecha, equipo y red/VPN usada.
- IP resuelta y resultado de la prueba de puerto.
- Certificado mostrado y huella SHA-256 aceptada.
- Resultado de credenciales (acceso concedido / rechazado).
- Estado de teclado, ratón, portapapeles y audio.
- Si se usó el reintento TLS heredado y si conectó.
- Errores observados (mensaje exacto y log de consola).
