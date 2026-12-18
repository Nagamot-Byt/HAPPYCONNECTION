#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT_DIR"

BIN_NAME="medlink_connect"
APP_NAME="MedLink Connect"
DIST_DIR="$ROOT_DIR/dist/macOS"
STAGE_DIR="$ROOT_DIR/build/packaging/macos"
APP_BUILD="$ROOT_DIR/build/macos/Build/Products/Release/${BIN_NAME}.app"
DMG_FILE="$DIST_DIR/MedLinkConnect_macOS.dmg"

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
fail() { printf '\n\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || fail "Este empaquetado debe ejecutarse en macOS."
command -v flutter >/dev/null 2>&1 || fail "Flutter no está instalado o no está en PATH."
command -v hdiutil >/dev/null 2>&1 || fail "hdiutil no está disponible."
command -v ditto >/dev/null 2>&1 || fail "ditto no está disponible."

log "Verificando Flutter"
flutter --version | sed -n '1p'

log "Habilitando macOS desktop"
flutter config --enable-macos-desktop >/dev/null

# The embedded RDP engine needs FreeRDP 3 (Homebrew). Set
# MEDLINK_ALLOW_EXTERNAL_RDP=1 to package an app that only uses the external
# RDP client when FreeRDP is missing.
MEDLINK_REQUIRE_FREERDP="${MEDLINK_REQUIRE_FREERDP:-1}"
if [ "${MEDLINK_ALLOW_EXTERNAL_RDP:-0}" = "1" ]; then
  MEDLINK_REQUIRE_FREERDP=0
fi

FREERDP_PREFIX=""
if [ -n "${MEDLINK_FREERDP_DIR:-}" ] && [ -f "$MEDLINK_FREERDP_DIR/include/freerdp3/freerdp/freerdp.h" ]; then
  FREERDP_PREFIX="$MEDLINK_FREERDP_DIR"
elif command -v brew >/dev/null 2>&1; then
  candidate="$(brew --prefix freerdp 2>/dev/null || true)"
  if [ -n "$candidate" ] && [ -f "$candidate/include/freerdp3/freerdp/freerdp.h" ]; then
    FREERDP_PREFIX="$candidate"
  fi
fi

if [ -n "$FREERDP_PREFIX" ]; then
  export MEDLINK_FREERDP_DIR="$FREERDP_PREFIX"
  log "FreeRDP 3 detectado en $FREERDP_PREFIX: se compilará el cliente RDP embebido"
elif [ "$MEDLINK_REQUIRE_FREERDP" = "1" ]; then
  fail "No se encontró FreeRDP 3. Instálalo con: brew install freerdp (o usa MEDLINK_ALLOW_EXTERNAL_RDP=1)."
else
  log "Aviso: sin FreeRDP 3; la app usará el cliente RDP externo"
fi

log "Descargando dependencias"
flutter pub get

log "Instalando pods de macOS"
if [ -f macos/Podfile ]; then
  (cd macos && pod install)
else
  log "Sin macos/Podfile; se omite pod install"
fi

log "Compilando macOS release"
flutter build macos --release

[ -d "$APP_BUILD" ] || fail "No se generó la aplicación esperada en $APP_BUILD"

if [ -n "$FREERDP_PREFIX" ]; then
  log "Empaquetando FreeRDP y sus dependencias dentro de la app"
  [ -x "$SCRIPT_DIR/bundle_macos_freerdp.sh" ] || fail "Falta scripts/bundle_macos_freerdp.sh"
  "$SCRIPT_DIR/bundle_macos_freerdp.sh" "$APP_BUILD" "$FREERDP_PREFIX"
fi

log "Preparando DMG"
rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR" "$DIST_DIR"
ditto "$APP_BUILD" "$STAGE_DIR/$APP_NAME.app"
ln -s /Applications "$STAGE_DIR/Applications"
cp "$ROOT_DIR/dist/macOS/README_MACOS.txt" "$STAGE_DIR/README_MACOS.txt"
rm -f "$DMG_FILE"
hdiutil create \
  -volname "$APP_NAME" \
  -srcfolder "$STAGE_DIR" \
  -ov -format UDZO \
  "$DMG_FILE"
hdiutil verify "$DMG_FILE"

log "Generando checksum"
(cd "$DIST_DIR" && shasum -a 256 "$(basename "$DMG_FILE")" > SHA256SUMS-macOS.txt)

log "Artefacto generado en dist/macOS"
ls -lh "$DIST_DIR"
printf '\nListo. Abre MedLinkConnect_macOS.dmg y arrastra MedLink Connect.app a Applications.\n'
