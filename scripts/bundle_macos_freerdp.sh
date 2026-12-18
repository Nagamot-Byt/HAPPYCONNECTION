#!/usr/bin/env bash
# Copies the non-system dylibs required by the macOS app into Contents/Frameworks
# and rewrites their references to @rpath, so the packaged app does not depend on
# Homebrew being installed on the target Mac.
set -euo pipefail

APP="${1:-}"
FREERDP_PREFIX="${2:-}"
if [ -z "$APP" ] || [ ! -d "$APP" ]; then
  echo "Uso: $0 <medlink_connect.app> [prefijo-freerdp]" >&2
  exit 2
fi
if ! command -v otool >/dev/null 2>&1 || ! command -v install_name_tool >/dev/null 2>&1; then
  echo "ERROR: otool/install_name_tool no están disponibles (requiere macOS)." >&2
  exit 1
fi

FRAMEWORKS="$APP/Contents/Frameworks"
mkdir -p "$FRAMEWORKS"

# A dependency is bundled when it lives outside the system directories.
is_bundled_path() {
  case "$1" in
    /usr/lib/*|/System/*|@rpath/*|@executable_path/*|@loader_path/*) return 1 ;;
    /opt/homebrew/*|/usr/local/*) return 0 ;;
    *) return 1 ;;
  esac
}

queue=()
while IFS= read -r -d '' file; do
  if file "$file" 2>/dev/null | grep -q 'Mach-O'; then
    queue+=("$file")
  fi
done < <(find "$APP" -type f -print0)

index=0
while [ "$index" -lt "${#queue[@]}" ]; do
  bin="${queue[$index]}"
  index=$((index + 1))
  while IFS= read -r dep; do
    [ -n "$dep" ] || continue
    if ! is_bundled_path "$dep"; then
      continue
    fi
    base="$(basename "$dep")"
    dest="$FRAMEWORKS/$base"
    if [ ! -f "$dest" ]; then
      cp -f "$dep" "$dest"
      chmod u+w "$dest"
      install_name_tool -id "@rpath/$base" "$dest" 2>/dev/null || true
      queue+=("$dest")
    fi
    install_name_tool -change "$dep" "@rpath/$base" "$bin" 2>/dev/null || true
  done < <(otool -L "$bin" 2>/dev/null | awk 'NR > 1 { print $1 }')
done

# Ensure every Mach-O resolves @rpath entries to Contents/Frameworks.
index=0
while [ "$index" -lt "${#queue[@]}" ]; do
  bin="${queue[$index]}"
  index=$((index + 1))
  if ! otool -l "$bin" 2>/dev/null | grep -q '@executable_path/../Frameworks'; then
    install_name_tool -add_rpath '@executable_path/../Frameworks' "$bin" 2>/dev/null || true
  fi
done

count="$(find "$FRAMEWORKS" -maxdepth 1 -name '*.dylib' | wc -l | tr -d ' ')"
echo "Bibliotecas empaquetadas en Contents/Frameworks: $count dylibs"
