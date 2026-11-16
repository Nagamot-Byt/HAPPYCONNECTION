# Auditoría de conexión y estabilidad — bloque RDP embebido

- **Fecha:** 2026-11-15
- **Base analizada:** rama `build/packages-dark-theme`, con el bloque de sesión
  RDP embebida (Dart + plugin nativo Linux sobre FreeRDP3) sin commitear, y las
  24 correcciones de la auditoría del 2026-11-10 ya aplicadas.
- **Alcance:** facilidad de conexión de punta a punta (Wi-Fi → rutas → selección
  de servidor → RDP) y estabilidad del cliente embebido: ciclo de vida del
  canal, reconexión, pipeline de frames, ejecución privilegiada y
  comportamiento de la UI durante la conexión.
- **Método:** revisión estática del flujo completo
  (`ConnectionWorkflowService`, `HomeController`, `ServerPresetSelector`,
  `WifiConnectionCoordinator`, `DefaultNetworkDiagnostics`,
  `RdpSessionScreen`, `DefaultRdpSession`), capa nativa
  (`rdp_engine.*`, `rdp_session_plugin.cc`, `process_utils.*`,
  `route_manager_plugin.cc`), workflows de CI y pruebas; ejecución de
  `flutter analyze lib test` y `flutter test --coverage`.
- **Relación con auditorías previas:** la regresión P0-1 del 2026-11-10
  (auto-selección antes del túnel) está corregida: la selección se ejecuta en
  `connection_workflow_service.dart:577` y después se resuelven e instalan las
  rutas `/32` del host elegido (`:600`). Esta auditoría no repite hallazgos ya
  cerrados; el foco es el camino crítico que sigue sin presupuesto de tiempo y
  el motor embebido recién añadido.

> **Actualización:** las correcciones de esta auditoría se implementaron el
> mismo día. El detalle de qué se cambió por hallazgo está en el apartado
> **9 bis**; los apartados 1–8 describen el estado encontrado.

## 1. Resumen ejecutivo

El flujo ya está ordenado correctamente (rutas antes de sondear) y el cliente
embebido funciona en el camino feliz: abre la pantalla, crea la sesión, pinta
frames y libera el túnel al volver. Los problemas que quedan no están en la
lógica de conexión sino en **qué ocurre cuando algo tarda o falla**:

1. **No existe ningún límite de tiempo ni cancelación** en las operaciones
   privilegiadas (rutas) ni en el flujo global. Un `pkexec` que no responde deja
   la app en "Configurando rutas…" indefinidamente, sin botón para abortar.
2. La **auto-selección** sustituye el host del usuario por un preset aunque
   ninguno responda (`server_preset_selector.dart:125`), garantizando un fallo
   posterior en lugar de respetar lo que el usuario escribió.
3. Un **fallo transitorio al crear la sesión embebida** deja el botón de
   conexión deshabilitado hasta cerrar y reabrir la pantalla, y no hay
   *fallback* al cliente externo (Remmina/xfreerdp) que sí está instalado.
4. El motor nativo tiene un **riesgo real de use-after-free** al destruir el
   canal con frames en vuelo (hot restart/cierre), y un pipeline de frames con
   tres copias y un bucle por píxel que no escala a 1080p.

En facilidad de conexión el producto está cerca de "un clic", pero el usuario
no recibe ETA, no puede cancelar y, si el embedded falla, no tiene salida. En
estabilidad, el camino feliz es sólido; los fallos son los que hoy no tienen
red de seguridad.

## 2. Flujo actual y peor caso

| Etapa | Dónde | Espera típica | Peor caso hoy |
| --- | --- | --- | --- |
| Guardar ajustes | `home_controller.dart:986` | < 100 ms | — |
| Conexión Wi-Fi | `connection_workflow_service.dart:318-330` | 2–5 s | ~10 s (10 × 1 s) |
| Resolución DNS de candidatos | `_resolveHostSubnets` `:421` | < 1 s | DNS del gateway sin presupuesto |
| Rutas divididas (`pkexec`) | `route_manager_plugin.cc:205/281/417` | 1–3 s (diálogo) | **ilimitado** |
| Verificación de rutas | `:493` + 600 ms | ~1 s | 600 ms + `verifyRoutes` |
| Auto-selección | `server_preset_selector.dart:64-150` | 1–3 s | 5 presets × 3 sondas |
| Creación de sesión RDP | `rdp_session_screen.dart:225` | 1–3 s | 3 reintentos (1/2/4 s) + timeout del motor |

Sin un presupuesto global, una sesión con Wi-Fi lento, DNS del gateway
colgado y `pkexec` esperando contraseña puede superar los **60–90 s** sin que
la UI ofrezca cancelar: `_busy` permanece en `true` y el botón principal queda
inhabilitado (`home_controller.dart:981`).

## 3. Hallazgos P0 (bloqueantes)

### P0-1. Ejecución privilegiada sin timeout: cuelgue indefinido

- **Ubicación:** `linux/runner/process_utils.cc:87` (`run_privileged` usa
  `g_spawn_sync` sin temporizador), invocado desde
  `linux/runner/route_manager_plugin.cc:205`, `:281`, `:417`; en Dart,
  `ConnectionWorkflowService` espera `enableSplitTunnel`/`disableSplitTunnel`
  sin `.timeout`.
- **Problema:** si el agente polkit no responde, el usuario cierra el diálogo
  sin decidir o `ip` se queda bloqueado, el *future* nunca completa. La UI
  queda en "Configurando rutas…" para siempre y no hay forma de reintentar sin
  matar la app. Solo la instalación del cliente RDP usa
  `run_privileged_timeout` (300 s); las rutas, que son el camino crítico, no.
- **Corrección:** envolver toda llamada privilegiada en
  `run_privileged_timeout` (30 s para rutas, 120 s para instalación),
  devolver `WL_EXEC_TIMEOUT` y traducirlo a un error localizado con acción
  "Reintentar". Además, `.timeout(const Duration(seconds: 45))` en el lado
  Dart como segunda barrera para que la UI nunca dependa del plugin.

### P0-2. Sin presupuesto global ni cancelación del intento

- **Ubicación:** `home_controller.dart:981` (`_busy || _sessionActive`),
  `connection_workflow_service.dart` (todo el `async*`, sin `CancelToken`).
- **Problema:** el flujo no tiene deadline ni punto de cancelación. Mientras
  corre, el botón "Conectar" está deshabilitado y solo queda esperar. En el
  peor caso del apartado 2 el usuario no puede cambiar de Wi-Fi, corregir el
  host ni abortar el intento. Tampoco hay ETA ni progreso por etapa más allá
  del texto del log.
- **Corrección:** un `ConnectionAttempt` con `deadline` (p. ej. 75 s), un
  `Completer` de cancelación consultado entre etapas y un botón "Cancelar"
  visible mientras `_busy`. Al cancelar: rollback de túnel ya instalado,
  `_step = idle`, mensaje `logConnectionCancelled`. Las etapas deben recibir
  el token para abortar esperas (`Future.any` con el futuro de cancelación).

### P0-3. La auto-selección impone un preset que no responde

- **Ubicación:** `lib/features/ui/server_preset_selector.dart:125-141`.
- **Problema:** si ninguna sonda tiene éxito, `diagnoseBest` toma el **primer
  preset configurado** como `fallback`, lo aplica al formulario (`applyPreset`)
  y lo devuelve como selección válida. Como el workflow solo llama a
  `onSelectServer` cuando `preferMostStableServer` está activo y el host es un
  preset (o está vacío), el resultado es que se descarta el host que el usuario
  había escrito y se conecta a un servidor que ya sabemos inalcanzable: el
  fallo pasa de "ningún servidor responde" a un timeout de RDP más lento y con
  menos información.
- **Corrección:** devolver `null` cuando ninguna sonda responda y mantener el
  host actual, registrando `logNoServerResponded` como advertencia. Si se
  quiere conservar el fallback, debe ser explícito ("usar de todos modos") y
  nunca sobrescribir un host escrito por el usuario.

### P0-4. Un fallo transitorio deja la sesión embebida inutilizable

- **Ubicación:** `lib/features/rdp_session/rdp_session_screen.dart:225-250`
  (`_createSession` marca `_sessionUnavailable = true` en cualquier excepción),
  `:213` (`_targetDesktopSize` fijado al conectar).
- **Problema:** un timeout puntual del motor, un certificado aún no aceptado o
  una reconexión de red dejan `_sessionUnavailable` en `true`; el botón de
  conectar queda deshabilitado de forma permanente para esa pantalla, aunque
  el siguiente intento pudiera funcionar. No hay *fallback* al cliente externo
  (Remmina/xfreerdp), que el arranque ya se encarga de instalar.
- **Corrección:** distinguir errores recuperables (timeout, red, TLS
  transitorio) de permanentes (motor ausente, versión incompatible). En los
  recuperables, mantener el botón activo con reintento manual y backoff; en los
  permanentes, ofrecer "Abrir con cliente externo" reutilizando
  `RdpLauncher` en lugar de solo deshabilitar.

## 4. Hallazgos P1 (estabilidad y robustez)

### E-01. Posible use-after-free al destruir el canal con frames en vuelo

- **Ubicación:** `linux/runner/rdp_session_plugin.cc:151-159`
  (`PostFrame` → `g_idle_add_full(..., plugin, ...)`), `:118-128` (`PostState`),
  `:456` (`PluginDestroyed`).
- **Problema:** los callbacks idle capturan el puntero `plugin` sin
  referencia. `PluginDestroyed` libera el plugin y su `FlMethodChannel` sin
  cancelar los *sources* pendientes; si llega un frame entre el cierre de la
  ventana y el `g_idle` (o durante un hot restart), `DeliverFrame` usa un canal
  liberado. Es un crash intermitente difícil de reproducir.
- **Corrección:** `g_source_remove` de todos los `guint` pendientes en
  `PluginDestroyed` antes de liberar, o mejor, un `std::shared_ptr<SessionPlugin>`
  con `std::weak_ptr` en el payload y comprobación al inicio del callback.

### E-02. La reconexión embebida no revalida red ni rutas

- **Ubicación:** `rdp_session_screen.dart:196-210` (`_scheduleReconnect`, 3
  intentos 1/2/4 s).
- **Problema:** al reconectar solo se repite `createSession` con los mismos
  parámetros. Si el fallo fue de red (cambio de Wi-Fi, ruta retirada por el
  sistema), los reintentos se agotan en ~7 s y la sesión queda muerta sin
  decir al usuario que compruebe la red o vuelva a conectar. El workflow de
  conexión tiene toda la lógica de verificación, pero no se reutiliza.
- **Corrección:** antes de cada reintento, comprobar conectividad TCP al
  host:puerto con timeout corto; si falla, ofrecer "Reconectar todo" (volver al
  home y relanzar el workflow) en lugar de reintentar a ciegas. Backoff con
  jitter y un máximo de ~30 s con mensaje de estado.

### E-03. Pipeline de frames caro y sin límite

- **Ubicación:** `linux/runner/rdp_engine.cc:94-130` (`EngineEndPaint` copia el
  framebuffer completo) y `:380` (`CopyFrame` vuelve a copiar y recorre píxel a
  píxel para BGRA→RGBA bajo mutex).
- **Problema:** por cada frame hay dos copias completas y una conversión
  escalar (~2 M píxeles a 1080p). Con escritorio remoto activo (vídeo,
  scroll) esto satura un núcleo y provoca tirones; además no hay límite de FPS
  ni *coalescing*: si el servidor envía 30 fps y la UI consume a 60, se encola
  trabajo innecesario.
- **Corrección:** un solo buffer intermedio con swap bajo mutex, conversión
  vectorizada (`SDL_ConvertPixels` o bucle por `uint32_t`), y publicar como
  máximo un frame cada 16–33 ms descartando el anterior (`dirty` flag). Medir
  antes/después con el *smoke test* o un benchmark simple de `CopyFrame`.

### E-04. Redimensionar la ventana no cambia la resolución remota

- **Ubicación:** `rdp_session_screen.dart:213` (`_targetDesktopSize` se calcula
  solo al conectar), `:614` (`filterQuality: FilterQuality.none`).
- **Problema:** al agrandar la ventana la imagen se estira con vecino más
  cercano: texto borroso y área de trabajo remota pequeña. El motor ya expone
  el cambio de tamaño (hay soporte de `DesktopResize` en el motor), pero la UI
  nunca lo solicita.
- **Corrección:** observar el tamaño del `LayoutBuilder` y, con *debounce* de
  ~300 ms, llamar a `resizeDesktop(width, height)`; mientras llega el nuevo
  frame, mantener el escalado actual. Añadir una opción "ajustar al tamaño de
  la ventana" frente a resolución fija.

### E-05. Instalación silenciosa de Remmina al arrancar

- **Ubicación:** `home_controller.dart:273` →
  `ensureRdpClientAvailable(silent: true)` (`:296`); instalación con
  `apt-get`/root vía `run_privileged_timeout` (300 s).
- **Problema:** al abrir la app, en segundo plano y sin consentimiento, se
  puede lanzar una instalación de paquetes con permisos de root y descarga de
  red. En un equipo hospitalario gestionado esto es intrusivo y puede tardar
  minutos o fallar dejando un diálogo polkit inesperado.
- **Corrección:** no instalar en el arranque. Detectar el cliente y, solo
  cuando el usuario abra una sesión o pulse "Usar cliente externo", ofrecer la
  instalación con un diálogo que explique qué se instalará y por qué.

### E-06. Dos lógicas distintas para confirmar la Wi-Fi

- **Ubicación:** `connection_workflow_service.dart:318` (10 intentos × 1 s,
  una sola lectura) frente a
  `wifi_connection_coordinator.dart` (`waitForTargetConnection`: 12 intentos de
  900/1400 ms y dos confirmaciones estables), usado por
  `home_controller.dart:514` en `connectSelectedWifi`.
- **Problema:** "Conectar Wi-Fi" y "Conectar y abrir RDP" se comportan distinto
  ante la misma red: el segundo puede aceptar una asociación que el primero
  rechazaría por inestable (o al revés), y los tiempos difieren (~10 s vs
  ~17 s). Es una fuente de fallos intermitentes difícil de diagnosticar.
- **Corrección:** extraer la confirmación a un único helper (el del
  coordinador, con dos lecturas estables) y usarlo también en el workflow.

### E-07. Diagnóstico de servidores duplicado

- **Ubicación:** `home_controller.dart:465` (`connectWifiOnly` diagnostica tras
  conectar) y `:981` (`connect`, que vuelve a diagnosticar en la misma sesión
  de usuario).
- **Problema:** encadenar "Conectar Wi-Fi" y luego "Conectar" repite las sondas
  TCP (hasta 5 presets × 3 intentos) y duplica el log, alargando la segunda
  acción sin aportar información nueva.
- **Corrección:** cachear el último diagnóstico con su marca de tiempo y
  reutilizarlo si tiene < 30 s y la Wi-Fi/gateway no cambiaron; invalidar en
  cambio de red.

### E-08. Rollbacks best-effort silenciosos

- **Ubicación:** `connection_workflow_service.dart:668` y `:547-552`
  (`catch (_) { /* La limpieza es best-effort. */ }`), `home_controller.dart`
  en `_cleanupStaleSplitTunnel`.
- **Problema:** si `disableSplitTunnel` o el registro de limpieza fallan, las
  rutas `/32` pueden quedar activas y apuntando a un gateway que ya no existe;
  el usuario no lo sabe y la siguiente conexión puede comportarse de forma
  extraña. No hay verificación posterior al rollback.
- **Corrección:** registrar el error en el log visible (no silenciar), y tras
  el rollback llamar a `verifyRoutes` para confirmar que no quedan rutas del
  host anterior; si quedan, mostrar una advertencia con acción "Limpiar rutas".

### E-09. `Stop()` del motor puede bloquear el hilo de plataforma

- **Ubicación:** `linux/runner/rdp_engine.cc:361` (`Stop()` hace `join` del
  hilo de sesión) y su llamada al destruir el plugin.
- **Problema:** si el hilo está dentro de una conexión FreeRDP que tarda en
  abortar, el `join` bloquea el hilo principal de GTK al cerrar la ventana o
  cambiar de pantalla. El usuario percibe un cierre congelado.
- **Corrección:** señalizar parada y hacer `detach` con limpieza diferida, o
  acotar el `join` con un `future.wait_for` y forzar `disconnect` del contexto
  antes de esperar.

### E-10. Presets y dominio HUV hardcodeados

- **Ubicación:** `server_preset_selector.dart:30-59`.
- **Problema:** el catálogo de servidores y el dominio por defecto están
  compilados; un hospital distinto obliga a editar código. Además
  `preferMostStableServer` viene activo, así que el comportamiento por defecto
  depende de un catálogo que puede no aplicar.
- **Corrección:** mover el catálogo a un JSON de configuración (assets o
  `shared_preferences`) con los HUV como valores iniciales, y permitir
  desactivar la auto-selección desde ajustes.

## 5. Facilidad de conexión: mejoras concretas

Ordenadas por impacto percibido, no por coste:

1. **Cancelar siempre visible.** Un botón "Cancelar" junto al estado, activo
   durante todo el intento (P0-2). Es la mejora más barata y la que más
   confianza da cuando algo va lento.
2. **Progreso con nombre de etapa y ETA.** Sustituir el log lineal por pasos
   ("Wi-Fi ✓ · Rutas… · Servidor…") con tiempo transcurrido; el usuario sabe si
   avanza o está colgado.
3. **No sobrescribir el host del usuario.** Respetar lo escrito y ofrecer la
   auto-selección como sugerencia explícita (P0-3).
4. **Un solo botón primario contextual.** Si ya hay Wi-Fi correcta, "Conectar";
   si no, "Conectar Wi-Fi"; ocultar campos avanzados (gateway, interfaz,
   subredes) tras "Avanzado" y derivarlos automáticamente.
5. **Salida cuando el embedded falla.** "Abrir con cliente externo" en la
   pantalla de error, reutilizando `RdpLauncher` (P0-4).
6. **Reintento inteligente.** Tras un fallo, un botón "Reintentar" que reutiliza
   el último diagnóstico si sigue fresco (E-07) en lugar de empezar de cero.
7. **Informe copiable.** "Copiar diagnóstico" con versión, plataforma, SSID,
   gateway, rutas, resultado de sondas y último error del motor. Ahorra idas y
   vueltas con soporte.

## 6. Estabilidad: prioridades técnicas

- **Timeouts en toda frontera nativa** (P0-1, E-09): ningún `await` a un plugin
  sin límite. Es la causa raíz del cuelgue percibido.
- **Ciclo de vida del canal** (E-01): cancelar idle sources antes de liberar;
  es el único hallazgo con riesgo de crash duro.
- **Reconexión con revalidación** (E-02) y **fallback externo** (P0-4): cubren
  los dos fallos más frecuentes en campo (red que cambia y motor que no arranca).
- **Pipeline de frames** (E-03): necesario para que la sesión embebida sea
  usable en pantallas grandes; hoy funciona pero no es fluida.
- **Pruebas de fallo:** faltan casos para timeout de rutas, cancelación,
  `diagnoseBest` sin respuesta y `createSession` transitorio. Son baratos con
  los mocks ya existentes y protegen justo las correcciones propuestas.

## 7. Hallazgos P2 (menores)

- **Portapapeles y audio** no están soportados en la sesión embebida; el
  usuario que copia una contraseña desde el host local no puede pegarla.
- **Teclado:** los *scancodes* están fijados al layout US
  (`rdp_session_screen.dart`, mapa de teclas); en teclado es-ES los atajos con
  teclas no-US (ñ, acentos, `<>`) no llegan correctamente.
- **Certificado:** la huella aceptada se recuerda por host:puerto sin caducidad
  ni revocación; un cambio legítimo de certificado vuelve a pedir confirmación
  (correcto), pero no hay forma de olvidar una huella antigua desde ajustes.
- **`_cidrCovers`**: el caso `/0` se trata como "cubre todo", lo que en la
  práctica desactiva la comprobación de rutas faltantes; conviene rechazarlo en
  `InputSanitizer`.
- **Sin telemetría ni versión del motor en el informe**: `rdp_engine` no expone
  la versión de FreeRDP usada, útil para diagnosticar incompatibilidades NLA.
- **`_lastProbeError` compartido** en `DefaultNetworkDiagnostics`: las sondas
  en paralelo escriben el mismo campo; hoy solo se usa para el mensaje final,
  pero es un estado mutable compartido fácil de romper.

## 8. Plan de corrección propuesto

**Bloque 1 — desbloquear la conexión (1–2 días)**

1. `run_privileged_timeout` en todas las llamadas de rutas + `.timeout` en Dart
   (P0-1).
2. Deadline global + botón Cancelar + rollback al cancelar (P0-2).
3. `diagnoseBest` devuelve `null` sin respuesta y no aplica preset (P0-3).
4. Reintento manual y fallback externo ante fallo de `createSession` (P0-4).

**Bloque 2 — estabilidad del motor (2–3 días)**

5. Cancelar idle sources / `weak_ptr` en `PluginDestroyed` (E-01).
6. Revalidación de red en reconexión y backoff acotado (E-02).
7. `Stop()` sin bloquear el hilo de plataforma (E-09).
8. Pipeline de frames: una copia, conversión vectorizada, límite de FPS (E-03).

**Bloque 3 — pulido (1 semana)**

9. Confirmación Wi-Fi unificada (E-06) y caché de diagnóstico (E-07).
10. Instalación de cliente bajo consentimiento (E-05).
11. Resize remoto con debounce (E-04) y presets configurables (E-10).
12. Rollback verificable y visible (E-08); pruebas de los caminos de fallo.

## 9. Estado de verificación

Ejecutado en esta sesión sobre el árbol actual:

| Comprobación | Resultado |
| --- | --- |
| `flutter analyze lib test` | Sin incidencias |
| `flutter test --coverage` | 301 pruebas correctas |
| Cobertura `lib` | 2627/2801 = **93,79 %** |
| `flutter build linux --debug` | Correcto (rama del motor sin FreeRDP) |
| `default_rdp_session.dart` | 89/89 líneas |
| `rdp_session_screen.dart` | 358/399 líneas |
| `connection_workflow_service.dart` | 286/326 líneas |
| `home_controller.dart` | 621/660 líneas |
| `connection_attempt.dart` | 22/25 líneas |
| `server_preset_selector.dart` | 84/86 líneas |

## 9 bis. Estado de las correcciones (misma fecha)

Todos los puntos del plan se implementaron y verificaron con la suite:

| Hallazgo | Corrección aplicada |
| --- | --- |
| P0-1 | `run_privileged_timeout` (30 s) en las tres llamadas de rutas, código 124 traducido a «tiempo máximo excedido», y `.timeout` en Dart vía `ConnectionAttempt`. |
| P0-2 | Presupuesto global de 75 s (`ConnectionAttempt`), botón **Cancelar** en `ConnectionActionButtons`, rollback del túnel al cancelar y estado `isCancelled` en el workflow. |
| P0-3 | `diagnoseBest` devuelve `null` y conserva el host; nuevo mensaje `logNoServerRespondedAny`. |
| P0-4 | Los fallos de `createSession` son reintentables (`_sessionCreationFailed`), el botón sigue activo y aparece «Abrir con cliente externo» vía `RdpLauncher`. |
| E-01 | Los payloads idle de frames guardan referencias al registrar y a la textura, sin tocar el plugin; `PluginDestroyed` desregistra texturas. |
| E-02 | La reconexión consulta TCP al host antes de reintentar y avisa si la red cambió. |
| E-03 | Alpha vectorizado a palabra de 32 bits, escalado por píxel completo y límite de ~30 fps en las notificaciones de textura. |
| E-04 | Un cambio grande de viewport reconecta con la nueva resolución (debounce 700 ms). |
| E-05 | Se eliminó la instalación silenciosa al arrancar; solo ocurre al conectar o usar el fallback externo. |
| E-06 | `waitForWifiAssociation` es la única política de confirmación (12 intentos, dos lecturas estables) para ambos caminos. |
| E-07 | Caché de diagnóstico de 30 s ligada a SSID/gateway/interfaz. |
| E-08 | Tras el rollback se verifica que no queden rutas y se avisa con `logWorkflowRollbackLeftRoutes`. |
| E-09 | `Stop()` espera 2 s y luego hace `detach` con estado compartido (`shared_ptr`), sin congelar GTK. |
| E-10 | Catálogo por `--dart-define=MEDLINK_SERVER_PRESETS` con los HUV como valor por defecto. |
| P2 `/0` | `_cidrCovers` ya no trata `/0` como cobertura total. |

Portapapeles y teclado físico se cerraron después, en la sección 11. El audio
sigue fuera por requerir un backend de dispositivo (ver 11.3). El certificado
sigue recordándose por `host:puerto` sin caducidad, como se documentó.

## 10. Lo que no se pudo verificar

- **Compilación del motor nativo completo:** `pkg-config --exists freerdp3` y
  `winpr3` fallan en este equipo. `flutter build linux --debug` compila el
  plugin de sesión, rutas y proceso (y la rama del motor sin FreeRDP), pero las
  ramas dentro de `#ifdef MEDLINK_HAVE_FREERDP` de `rdp_engine.cc` (frames,
  `Stop`, inicio de sesión) solo se validan en el job `build-linux` de CI o en
  un equipo con `freerdp3-dev` y `libwinpr3-dev`.
- **Comportamiento real de `pkexec`** ante cierre del diálogo: no reproducible
  sin sesión gráfica polkit; se documenta como riesgo por el código
  (`g_spawn_sync` sin timeout), no por observación.
- **Rendimiento de frames en hardware hospitalario:** las cifras de E-03 son
  estimaciones por número de píxeles y copias; requieren medición con
  `perf`/`valgrind` en el equipo objetivo.
- **CI:** no se ha ejecutado ningún workflow en esta sesión (solo revisión de
  `.github/workflows/build-desktop.yml`).

## 11. Cierre de los límites 1, 3 y 4

### 11.1 Límite 1: verificación real de FreeRDP

Se descargaron los `.deb` de FreeRDP 3.32.2 (noble: `freerdp3-dev`,
`libwinpr3-dev`, `libfreerdp3-3`, `libfreerdp-client3-3`, `libwinpr3-3`), se
extrajeron en un directorio temporal y se compiló `linux/runner/rdp_engine.cc`
con `-DMEDLINK_HAVE_FREERDP=1` contra esas cabeceras. El smoke test enlazado con
`-l:libfreerdp3.so.3 -l:libfreerdp-client3.so.3 -l:libwinpr3.so.3` se ejecutó
correctamente (`states: connecting failed(...)` + `OK`, exit 0).

El procedimiento quedó reproducible sin root en
`scripts/verify_freerdp_build.sh` (`--build-only` para solo compilar). CMake
ahora exige también `freerdp-client3` para activar el motor embebido, porque el
portapapeles usa `freerdp_client_load_channels`.

### 11.2 Límite 3: teclado físico y portapapeles

- **Teclado:** los atajos se resuelven por posición física
  (`PhysicalKeyboardKey.usbHidUsage` → PS/2 set 1) en lugar de por clave
  lógica, que dependía de la distribución local. El texto normal sigue
  enviándose como Unicode, así que acentos y `ñ` no se duplican ni pierden.
  Cubierto por `test/features/rdp_session/keyboard_mapping_test.dart`.
- **Portapapeles (solo texto):** canal estático `cliprdr` con
  `CF_UNICODETEXT`, callbacks `MonitorReady`, `ServerFormatList`,
  `ServerFormatDataRequest` y `ServerFormatDataResponse`. Las escrituras desde
  el hilo de UI se encolan y se anuncian desde el hilo RDP (evento WinPR), sin
  tocar el contexto de sesión desde GTK. Conversión UTF-8/UTF-16 propia, sin
  dependencias nuevas.
- **Integridad del ciclo de vida:** los callbacks nativos retienen una
  referencia al `FlMethodChannel` (estado y portapapeles), de modo que un motor
  detachado tras `Stop()` no puede usar un plugin liberado. El temporizador de
  sondeo se cancela al desconectar y en `dispose`.
- **Límite real:** el portapapeles solo transporta texto; archivos e imágenes
  requieren `CLIPRDR_FILE_CONTENTS`/formatos nativos y no se implementaron.

### 11.3 Audio: no implementado, por qué

`libfreerdp-client3` expone `freerdp_rdpsnd_get_context`, pero el canal
`rdpsnd` necesita un **dispositivo de salida** registrado por la aplicación
(ALSA, PulseAudio o PipeWire). El paquete de FreeRDP no incluye ninguno
utilizable desde el motor. Implementarlo exige elegir backend, enlazarlo y
probarlo contra un servidor RDP real con reproducción; nada de eso es posible
en este equipo. Se deja como funcionalidad pendiente y no se simula.

### 11.4 Límite 4: trabajo sin commitear

Los cambios se agruparon en commits locales por área (conexión y workflow,
sesión RDP embebida, motor nativo/portapapeles, Wi-Fi, presets, pruebas y
documentación). No se hizo push.

### 11.5 Verificación de esta iteración

- `flutter analyze lib test`: sin incidencias.
- `flutter test --coverage`: 306 pruebas, 2721/2909 líneas = 93.54 %.
- `flutter build linux --debug`: correcto (rama sin FreeRDP; el equipo no
  tiene los paquetes del sistema).
- `scripts/verify_freerdp_build.sh`: compila y ejecuta con FreeRDP real.
- Sin servidor RDP ni hardware hospitalario: el intercambio de portapapeles y
  los atajos no se probaron de extremo a extremo, solo su compilación y las
  pruebas unitarias.
