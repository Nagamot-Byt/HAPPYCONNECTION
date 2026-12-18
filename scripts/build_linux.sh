#!/usr/bin/env bash
# Compilación y empaquetado en un clic para Linux.
# Genera un .run autoejecutable, un .tar.gz portable y, si es posible, un .deb.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT_DIR"

BIN_NAME="medlink_connect"
DIST_DIR="$ROOT_DIR/dist/Linux"
STAGE_DIR="$ROOT_DIR/build/packaging/linux"
ICON_DIR="$ROOT_DIR/macos/Runner/Assets.xcassets/AppIcon.appiconset"
ICON_SRC="$ICON_DIR/app_icon_256.png"
VERSION="$(sed -n 's/^version:[[:space:]]*//p' pubspec.yaml | cut -d+ -f1)"
if [ -z "$VERSION" ]; then
  printf 'ERROR: no se pudo leer el campo version: de pubspec.yaml\n' >&2
  exit 1
fi

case "$(uname -m)" in
  x86_64)  FLUTTER_ARCH="x64";   DEB_ARCH="amd64" ;;
  aarch64|arm64) FLUTTER_ARCH="arm64"; DEB_ARCH="arm64" ;;
  *)       FLUTTER_ARCH="$(uname -m)"; DEB_ARCH="$(uname -m)" ;;
esac

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
fail() { printf '\n\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

find_flutter() {
  command -v flutter >/dev/null 2>&1 && return 0
  local candidate
  for candidate in \
    "$HOME/flutter/bin" \
    "$HOME/development/flutter/bin" \
    "/opt/flutter/bin" \
    "/usr/local/flutter/bin" \
    "/snap/bin"; do
    if [ -x "$candidate/flutter" ]; then
      export PATH="$candidate:$PATH"
      return 0
    fi
  done
  return 1
}

find_flutter || fail "Flutter no está instalado o no está en PATH."

log "Verificando Flutter"
flutter --version | sed -n '1p'

log "Descargando dependencias"
flutter pub get

# A packaging build is expected to ship the embedded RDP client. Set
# MEDLINK_ALLOW_EXTERNAL_RDP=1 to build a package that delegates to an
# external RDP client when the FreeRDP headers are missing.
MEDLINK_REQUIRE_FREERDP="${MEDLINK_REQUIRE_FREERDP:-1}"
if [ "${MEDLINK_ALLOW_EXTERNAL_RDP:-0}" = "1" ]; then
  MEDLINK_REQUIRE_FREERDP=0
fi
# The Flutter Linux toolchain does not forward -D flags, so the value reaches
# CMake through the environment.
export MEDLINK_REQUIRE_FREERDP

FREERDP_STAGE=""
cleanup_stage() {
  if [ -n "$FREERDP_STAGE" ] && [ -d "$FREERDP_STAGE" ]; then
    rm -rf "$FREERDP_STAGE"
  fi
}
trap cleanup_stage EXIT

setup_temporary_freerdp() {
  command -v apt-get >/dev/null 2>&1 || return 1
  command -v dpkg-deb >/dev/null 2>&1 || return 1

  FREERDP_STAGE="$(mktemp -d)"
  log "Descargando cabeceras temporales de FreeRDP 3 (sin modificar el sistema)"
  (
    cd "$FREERDP_STAGE"
    apt-get download freerdp3-dev libwinpr3-dev libfreerdp3-3 libwinpr3-3 \
      libfreerdp-client3-3 >/dev/null
    for deb in ./*.deb; do
      dpkg-deb -x "$deb" "$FREERDP_STAGE/sysroot"
    done
  ) || return 1

  local pc_dir=""
  for candidate in \
    "$FREERDP_STAGE/sysroot/usr/lib/x86_64-linux-gnu/pkgconfig" \
    "$FREERDP_STAGE/sysroot/usr/lib/aarch64-linux-gnu/pkgconfig" \
    "$FREERDP_STAGE/sysroot/usr/lib/pkgconfig"; do
    if [ -d "$candidate" ]; then
      pc_dir="$candidate"
      break
    fi
  done
  [ -n "$pc_dir" ] || return 1

  for pc in "$pc_dir"/*.pc; do
    [ -f "$pc" ] || continue
    sed -i "s|^prefix=/usr$|prefix=$FREERDP_STAGE/sysroot/usr|" "$pc"
    sed -i "s|=/usr/|=$FREERDP_STAGE/sysroot/usr/|g" "$pc"
  done

  export PKG_CONFIG_PATH="$pc_dir${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
  pkg-config --exists freerdp3 winpr3 freerdp-client3 2>/dev/null
}

if pkg-config --exists freerdp3 winpr3 freerdp-client3 2>/dev/null; then
  FREERDP_AVAILABLE=1
  log "FreeRDP detectado: se compilará el cliente RDP embebido"
elif [ "$MEDLINK_REQUIRE_FREERDP" = "1" ] && setup_temporary_freerdp; then
  FREERDP_AVAILABLE=1
  log "FreeRDP 3 temporal listo: se compilará el cliente RDP embebido"
else
  FREERDP_AVAILABLE=0
  if [ "$MEDLINK_REQUIRE_FREERDP" = "1" ]; then
    printf 'Faltan freerdp3-dev, libwinpr3-dev o freerdp-client3 (pkg-config freerdp3 winpr3 freerdp-client3).\n' >&2
    printf '  Instálalos con: sudo apt install freerdp3-dev libwinpr3-dev\n' >&2
    fail 'O compila un paquete sin RDP embebido con: MEDLINK_ALLOW_EXTERNAL_RDP=1 ./scripts/build_linux.sh'
  fi
  log "FreeRDP no detectado: el cliente RDP embebido quedará deshabilitado"
fi

# Si una compilación previa usó un sysroot temporal de FreeRDP en /tmp/,
# su CMakeCache.txt apunta a un directorio ya eliminado y hace fallar CMake.
CMAKE_CACHE_FILE="$ROOT_DIR/build/linux/$FLUTTER_ARCH/release/CMakeCache.txt"
if [ -f "$CMAKE_CACHE_FILE" ] && grep -q '/tmp/tmp\.' "$CMAKE_CACHE_FILE" 2>/dev/null; then
  rm -f "$CMAKE_CACHE_FILE"
fi

log "Compilando Linux release"
flutter build linux --release

BUNDLE_SRC="$ROOT_DIR/build/linux/$FLUTTER_ARCH/release/bundle"
[ -x "$BUNDLE_SRC/$BIN_NAME" ] || fail "No se generó el bundle esperado en $BUNDLE_SRC"

EMBEDDED_RDP_DEPS=""
if ldd "$BUNDLE_SRC/$BIN_NAME" 2>/dev/null | grep -qE 'libfreerdp3|libfreerdp-client3'; then
  EMBEDDED_RDP_DEPS=", libfreerdp3-3, libfreerdp-client3-3, libwinpr3-3"
fi

log "Preparando paquete portable"
rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR/bundle" "$DIST_DIR"
cp -a "$BUNDLE_SRC/." "$STAGE_DIR/bundle/"
# A release bundle must ship the AOT libapp.so only. A stale kernel_blob.bin
# (for example left behind by a previous debug/integration run) inflates the
# package by ~2x and leaks the Dart kernel, so never ship it.
rm -f "$STAGE_DIR/bundle/data/flutter_assets/kernel_blob.bin"
[ -f "$STAGE_DIR/bundle/lib/libapp.so" ] || fail "El bundle release no contiene libapp.so (AOT)."
cp "$ROOT_DIR/dist/Linux/instalar_medlink_connect.sh" "$STAGE_DIR/"
cp "$ROOT_DIR/dist/Linux/README_LINUX.txt" "$STAGE_DIR/"
# Bundle FreeRDP inside the package so it does not depend on system
# libraries or on an externally installed RDP client (Remmina/xfreerdp).
# The binary already has RUNPATH $ORIGIN/lib (linux/CMakeLists.txt).
EMBEDDED_RDP_BUNDLED=0
if ldd "$BUNDLE_SRC/$BIN_NAME" 2>/dev/null | grep -qE 'libfreerdp3|libfreerdp-client3' || [ "${FREERDP_AVAILABLE:-0}" = "1" ]; then
  mkdir -p "$STAGE_DIR/bundle/lib"
  for _lib in libfreerdp3.so.3 libfreerdp-client3.so.3 libwinpr3.so.3; do
    _src=""
    for _cand in ${FREERDP_STAGE:+"$FREERDP_STAGE/sysroot/usr/lib/x86_64-linux-gnu/$_lib"} ${FREERDP_STAGE:+"$FREERDP_STAGE/sysroot/usr/lib/aarch64-linux-gnu/$_lib"} "/usr/lib/x86_64-linux-gnu/$_lib" "/usr/lib/aarch64-linux-gnu/$_lib" "/lib/x86_64-linux-gnu/$_lib"; do
      if [ -n "$_cand" ] && [ -e "$_cand" ]; then _src="$(readlink -f "$_cand" 2>/dev/null || echo "$_cand")"; break; fi
    done
    if [ -z "$_src" ]; then
      _src="$(ldd "$BUNDLE_SRC/$BIN_NAME" 2>/dev/null | awk -v l="$_lib" '$1==l {print $3; exit}')"
    fi
    if [ -n "$_src" ] && [ -f "$_src" ]; then
      cp -f "$_src" "$STAGE_DIR/bundle/lib/$_lib"
    else
      fail "No se encontro $_lib para embeber en el paquete RDP integrado"
    fi
  done
  # Bundle any nested freerdp/winpr channel plugin deps present on the build host.
  for _libdir in ${FREERDP_STAGE:+"$FREERDP_STAGE/sysroot/usr/lib/x86_64-linux-gnu/freerdp3"} /usr/lib/x86_64-linux-gnu/freerdp3 /usr/lib/aarch64-linux-gnu/freerdp3; do
    if [ -n "$_libdir" ] && [ -d "$_libdir" ]; then
      mkdir -p "$STAGE_DIR/bundle/lib/freerdp3"
      cp -aL "$_libdir"/. "$STAGE_DIR/bundle/lib/freerdp3/" 2>/dev/null || true
    fi
  done
  EMBEDDED_RDP_BUNDLED=1
  # FreeRDP is inside the bundle, so the package must not depend on the
  # system FreeRDP client. Its shared objects still need these runtime
  # libraries, and none of them is guaranteed by the GTK/libsecret line.
  # Alternatives cover the Ubuntu 24.04 time_t (t64) rename.
  EMBEDDED_RDP_DEPS=", libgnutls30t64 | libgnutls30, libfuse3-3, libavahi-client3, libasound2t64 | libasound2, libopus0, libkrb5-3, libxkbfile1, libpixman-1-0, libssl3t64 | libssl3, libjson-c5, libpulse0, libsndfile1, libmpg123-0t64 | libmpg123-0, libmp3lame0, libogg0, libflac12t64 | libflac12 | libflac8, libcups2t64 | libcups2, libusb-1.0-0t64 | libusb-1.0-0"
  log "FreeRDP embebido en el paquete: bundle/lib/libfreerdp3.so.3, libfreerdp-client3.so.3, libwinpr3.so.3"
fi
if [ -f "$ICON_SRC" ]; then
  cp "$ICON_SRC" "$STAGE_DIR/bundle/medlink_connect.png"
fi
chmod +x "$STAGE_DIR/instalar_medlink_connect.sh" "$STAGE_DIR/bundle/$BIN_NAME"

TARBALL="$DIST_DIR/MedLinkConnect_Linux_${FLUTTER_ARCH}.tar.gz"
tar -C "$STAGE_DIR" -czf "$TARBALL" \
  bundle instalar_medlink_connect.sh README_LINUX.txt

log "Creando instalador autoejecutable (.run)"
PAYLOAD="$ROOT_DIR/build/packaging/linux-payload.tar.gz"
RUN_FILE="$DIST_DIR/MedLinkConnect_Linux_${FLUTTER_ARCH}.run"
tar -C "$STAGE_DIR" -czf "$PAYLOAD" \
  bundle instalar_medlink_connect.sh README_LINUX.txt
{
  cat <<'HEADER'
#!/bin/sh
# Instalador autoejecutable de MedLink Connect para Linux.
set -eu
SELF="$0"
if command -v readlink >/dev/null 2>&1; then
  SELF="$(readlink -f -- "$0" 2>/dev/null || true)"
fi
if [ -z "${SELF:-}" ] || [ ! -f "$SELF" ]; then
  SELF="$0"
  case "$SELF" in
    /*) ;;
    *) SELF="$PWD/$SELF" ;;
  esac
fi
if [ ! -f "$SELF" ]; then
  echo "No se encontró el archivo del instalador: $0" >&2
  exit 1
fi
SELF_DIR="$(cd "$(dirname "$SELF")" && pwd)"
cd "$SELF_DIR"
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT INT TERM
LINE="$(awk '/^__MEDLINK_PAYLOAD__$/ {print NR + 1; exit}' "$SELF")"
if [ -z "${LINE:-}" ]; then
  echo "Paquete corrupto: no se encontró el payload." >&2
  exit 1
fi
tail -n +"$LINE" "$SELF" | tar -xz -C "$TMPDIR"
chmod +x "$TMPDIR/instalar_medlink_connect.sh"
"$TMPDIR/instalar_medlink_connect.sh"
exit 0
HEADER
  printf '__MEDLINK_PAYLOAD__\n'
  cat "$PAYLOAD"
} > "$RUN_FILE"
chmod +x "$RUN_FILE"
rm -f "$PAYLOAD"

if command -v dpkg-deb >/dev/null 2>&1; then
  log "Generando paquete .deb"
  DEB_ROOT="$ROOT_DIR/build/packaging/deb"
  rm -rf "$DEB_ROOT"
  mkdir -p \
    "$DEB_ROOT/DEBIAN" \
    "$DEB_ROOT/usr/bin" \
    "$DEB_ROOT/usr/lib/medlink-connect" \
    "$DEB_ROOT/usr/share/applications"
  cp -a "$STAGE_DIR/bundle/." "$DEB_ROOT/usr/lib/medlink-connect/"
  find "$DEB_ROOT/usr/lib/medlink-connect" -type d -exec chmod 0755 {} +
  find "$DEB_ROOT/usr/lib/medlink-connect" -type f -exec chmod 0644 {} +
  chmod 0755 "$DEB_ROOT/usr/lib/medlink-connect/$BIN_NAME"
  for icon_size in 16 32 64 128 256 512; do
    icon_file="$ICON_DIR/app_icon_${icon_size}.png"
    if [ -f "$icon_file" ]; then
      icon_dest="$DEB_ROOT/usr/share/icons/hicolor/${icon_size}x${icon_size}/apps"
      mkdir -p "$icon_dest"
      cp "$icon_file" "$icon_dest/medlink-connect.png"
      chmod 0644 "$icon_dest/medlink-connect.png"
    fi
  done
  cat > "$DEB_ROOT/usr/bin/medlink-connect" <<'EOF'
#!/bin/sh
exec /usr/lib/medlink-connect/medlink_connect "$@"
EOF
  chmod 0755 "$DEB_ROOT/usr/bin/medlink-connect"
  cat > "$DEB_ROOT/usr/share/applications/medlink-connect.desktop" <<'EOF'
[Desktop Entry]
Version=1.0
Name=MedLink Connect
Comment=Conexión RDP y Wi-Fi para redes hospitalarias
Exec=/usr/bin/medlink-connect
TryExec=/usr/bin/medlink-connect
Icon=medlink-connect
Terminal=false
Type=Application
Categories=Network;RemoteAccess;
StartupWMClass=com.medlinkconnect.medlink_connect
EOF
  chmod 0644 "$DEB_ROOT/usr/share/applications/medlink-connect.desktop"
  INSTALLED_SIZE="$(du -sk "$DEB_ROOT" | awk '{print $1}')"
  cat > "$DEB_ROOT/DEBIAN/control" <<EOF
Package: medlink-connect
Version: $VERSION
Section: net
Priority: optional
Architecture: $DEB_ARCH
Installed-Size: $INSTALLED_SIZE
Maintainer: MedLink Health Technology <soporte@medlink.local>
Depends: libgtk-3-0t64 | libgtk-3-0, libsecret-1-0, xdg-utils, iproute2, iputils-ping$EMBEDDED_RDP_DEPS
Recommends: network-manager, pkexec | policykit-1, sudo
Description: Acceso guiado a escritorios remotos hospitalarios.
 Facilita la conexión Wi-Fi, el túnel dividido por rutas y el
 lanzamiento del cliente RDP.
EOF
  cat > "$DEB_ROOT/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q /usr/share/applications || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true
fi
exit 0
EOF
  cat > "$DEB_ROOT/DEBIAN/postrm" <<'EOF'
#!/bin/sh
set -e
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database -q /usr/share/applications || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -q -t -f /usr/share/icons/hicolor || true
fi
exit 0
EOF
  chmod 0755 "$DEB_ROOT/DEBIAN/postinst" "$DEB_ROOT/DEBIAN/postrm"
  dpkg-deb --build --root-owner-group "$DEB_ROOT" \
    "$DIST_DIR/medlink-connect_${VERSION}_${DEB_ARCH}.deb" >/dev/null
  find "$DIST_DIR" -maxdepth 1 -type f -name "medlink-connect_*_${DEB_ARCH}.deb" \
    ! -name "medlink-connect_${VERSION}_${DEB_ARCH}.deb" -print -delete
fi

log "Artefactos generados en dist/Linux"
ls -lh "$DIST_DIR"
printf '\nListo. Para instalar sin terminal: doble clic en MedLinkConnect_Linux_%s.run\n' "$FLUTTER_ARCH"
