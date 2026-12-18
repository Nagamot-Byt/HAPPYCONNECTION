#!/usr/bin/env bash
# Compila y ejecuta el motor RDP embebido con FreeRDP real sin instalar paquetes
# ni usar root: descarga las cabeceras y bibliotecas .deb en un directorio
# temporal, las extrae y enlaza el smoke test contra ellas.
#
# Uso:
#   ./scripts/verify_freerdp_build.sh            # compila + ejecuta el smoke test
#   ./scripts/verify_freerdp_build.sh --stress   # también ejecuta pruebas de presión y TLS E2E
#   ./scripts/verify_freerdp_build.sh --build-only
#
# Requiere: apt-get, dpkg-deb, g++ y conexión (o los .deb ya en la caché de apt).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUILD_ONLY=0
RUN_STRESS=0
for arg in "$@"; do
  case "$arg" in
    --build-only) BUILD_ONLY=1 ;;
    --stress) RUN_STRESS=1 ;;
    *) echo "Argumento desconocido: $arg" >&2; exit 2 ;;
  esac
done

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

echo "==> Descargando FreeRDP 3 (cabeceras y bibliotecas) en $WORK_DIR"
cd "$WORK_DIR"
apt-get download freerdp3-dev libwinpr3-dev libfreerdp3-3 libwinpr3-3 \
  libfreerdp-client3-3 >/dev/null

mkdir -p root libs
for deb in freerdp3-dev_*.deb libwinpr3-dev_*.deb; do
  dpkg-deb -x "$deb" root
done
for deb in libfreerdp3-3_*.deb libwinpr3-3_*.deb libfreerdp-client3-3_*.deb; do
  dpkg-deb -x "$deb" libs
done

CXX="${CXX:-g++}"
ENGINE_DIR="$ROOT_DIR/packages/medlink_rdp_darwin/darwin/engine"
INCLUDE_FREERDP="$WORK_DIR/root/usr/include/freerdp3"
INCLUDE_WINPR="$WORK_DIR/root/usr/include/winpr3"
LIB_DIR="$WORK_DIR/libs/usr/lib/x86_64-linux-gnu"

echo "==> Compilando rdp_engine.cc + smoke test"
# -l: usa el nombre versionado: el paquete -dev trae el symlink .so, pero el
# archivo real está en el paquete de runtime.
"$CXX" -std=c++17 -O1 -Wall -Wextra -DMEDLINK_HAVE_FREERDP=1 \
  -I"$INCLUDE_FREERDP" -I"$INCLUDE_WINPR" -I"$ENGINE_DIR" \
  "$ENGINE_DIR/rdp_engine.cc" \
  "$ROOT_DIR/linux/runner/rdp_audio.cc" \
  "$ROOT_DIR/linux/runner/rdp_engine_smoke_test.cc" \
  -o "$WORK_DIR/rdp_engine_smoke" \
  -L"$LIB_DIR" -l:libfreerdp3.so.3 -l:libfreerdp-client3.so.3 \
  -l:libwinpr3.so.3 -lpthread -ldl

echo "==> Compilación correcta"
if [[ "$BUILD_ONLY" -eq 1 ]]; then
  exit 0
fi

echo "==> Ejecutando smoke test (host local, puerto cerrado)"
LD_LIBRARY_PATH="$LIB_DIR" timeout 45 "$WORK_DIR/rdp_engine_smoke"

if [[ "$RUN_STRESS" -eq 1 ]]; then
  echo "==> Compilando rdp_engine_stress_test.cc"
  "$CXX" -std=c++17 -O1 -Wall -Wextra -DMEDLINK_HAVE_FREERDP=1 \
    -I"$INCLUDE_FREERDP" -I"$INCLUDE_WINPR" -I"$ENGINE_DIR" \
    "$ENGINE_DIR/rdp_engine.cc" \
    "$ROOT_DIR/linux/runner/rdp_audio.cc" \
    "$ROOT_DIR/linux/runner/rdp_engine_stress_test.cc" \
    -o "$WORK_DIR/rdp_engine_stress" \
    -L"$LIB_DIR" -l:libfreerdp3.so.3 -l:libfreerdp-client3.so.3 \
    -l:libwinpr3.so.3 -lpthread -ldl

  echo "==> Ejecutando pruebas de presión y funcionalidad (FreeRDP nativo)"
  LD_LIBRARY_PATH="$LIB_DIR" timeout 90 "$WORK_DIR/rdp_engine_stress"

  echo "==> Compilando rdp_engine_e2e_test.cc"
  "$CXX" -std=c++17 -O1 -Wall -Wextra -DMEDLINK_HAVE_FREERDP=1 \
    -I"$INCLUDE_FREERDP" -I"$INCLUDE_WINPR" -I"$ENGINE_DIR" \
    "$ENGINE_DIR/rdp_engine.cc" \
    "$ROOT_DIR/linux/runner/rdp_audio.cc" \
    "$ROOT_DIR/linux/runner/rdp_engine_e2e_test.cc" \
    -o "$WORK_DIR/rdp_engine_e2e" \
    -L"$LIB_DIR" -l:libfreerdp3.so.3 -l:libfreerdp-client3.so.3 \
    -l:libwinpr3.so.3 -lpthread -ldl

  echo "==> Ejecutando pruebas E2E TLS/TOFU/audio (FreeRDP nativo)"
  LD_LIBRARY_PATH="$LIB_DIR" timeout 90 "$WORK_DIR/rdp_engine_e2e"
fi
