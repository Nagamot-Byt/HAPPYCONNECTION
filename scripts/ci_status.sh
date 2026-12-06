#!/usr/bin/env bash
# Consulta el estado de GitHub Actions desde la terminal y reporta jobs/pasos
# fallidos sin requerir `gh` CLI (usa la API REST de GitHub con curl + python3).
#
# Uso:
#   ./scripts/ci_status.sh              # estado de los runs del commit HEAD (o últimos de la rama)
#   ./scripts/ci_status.sh --latest     # últimos runs de la rama actual
#   ./scripts/ci_status.sh --watch      # espera a que terminen los runs de HEAD y reporta fallas
#   ./scripts/ci_status.sh --sha <sha>  # consulta un commit específico
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$ROOT_DIR"

MODE="head"
TARGET_SHA="$(git rev-parse HEAD)"
BRANCH="$(git rev-parse --abbrev-ref HEAD)"
POLL_SECONDS=15

while [ $# -gt 0 ]; do
  case "$1" in
    --latest) MODE="latest" ;;
    --watch) MODE="watch" ;;
    --sha)
      shift
      [ $# -gt 0 ] || { echo "ERROR: falta valor para --sha" >&2; exit 2; }
      TARGET_SHA="$(git rev-parse "$1" 2>/dev/null || printf '%s' "$1")"
      ;;
    -h|--help)
      sed -n '2,10p' "$0"
      exit 0
      ;;
    *)
      echo "Argumento desconocido: $1" >&2
      exit 2
      ;;
  esac
  shift
done

command -v curl >/dev/null 2>&1 || { echo "ERROR: curl no está instalado." >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "ERROR: python3 no está instalado." >&2; exit 1; }

REMOTE_URL="$(git remote get-url origin)"
REPO_SLUG="$(python3 - "$REMOTE_URL" <<'PY'
import re, sys
url = sys.argv[1].strip()
m = re.search(r'github\.com[:/]([^/]+/[^/]+?)(?:\.git)?$', url)
if not m:
    sys.exit(1)
print(m.group(1))
PY
)" || { echo "ERROR: no se pudo extraer owner/repo de origin ($REMOTE_URL)." >&2; exit 1; }

api_get() {
  local url="$1"
  local token="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
  if [ -n "$token" ]; then
    curl -fsSL -H "Accept: application/vnd.github+json" \
      -H "Authorization: Bearer $token" "$url"
  else
    curl -fsSL -H "Accept: application/vnd.github+json" "$url"
  fi
}

inspect_once() {
  local runs_json
  if [ "$MODE" = "latest" ]; then
    runs_json="$(api_get "https://api.github.com/repos/$REPO_SLUG/actions/runs?branch=$BRANCH&per_page=30")" || return 4
  else
    runs_json="$(api_get "https://api.github.com/repos/$REPO_SLUG/actions/runs?head_sha=$TARGET_SHA&per_page=20")" || return 4
  fi
  if [ -z "$runs_json" ]; then
    echo "ERROR: respuesta vacía de la API de GitHub." >&2
    return 4
  fi

  local summary
  summary="$(printf '%s' "$runs_json" | python3 -c '
import json, sys

data = json.load(sys.stdin)
mode = sys.argv[1]
sha = sys.argv[2][:7]
branch = sys.argv[3]
runs = data.get("workflow_runs", [])

if not runs:
    if mode == "latest":
        print(f"NO_RUNS: No hay ejecuciones recientes en la rama {branch}.")
    else:
        print(f"NO_RUNS: No hay ejecuciones para el commit {sha} (aun no se ha hecho git push o GitHub aun no las crea).")
    sys.exit(0)

pending = 0
failed_ids = []
seen_workflows = set()
for r in runs:
    if mode == "latest":
        wf = r.get("name") or str(r.get("workflow_id"))
        if wf in seen_workflows:
            continue
        seen_workflows.add(wf)
    status = r.get("status")
    conclusion = r.get("conclusion") or "-"
    rid = r["id"]
    rname = r["name"]
    rsha = r["head_sha"][:7]
    rurl = r["html_url"]
    print(f"RUN | {rid} | {rname} | {rsha} | {status} | {conclusion} | {rurl}")
    if status != "completed":
        pending += 1
    elif conclusion not in ("success", "neutral", "skipped"):
        failed_ids.append(str(rid))

joined = ",".join(failed_ids)
print(f"SUMMARY pending={pending} failed={joined}")
' "$MODE" "$TARGET_SHA" "$BRANCH")" || return 4

  if printf '%s\n' "$summary" | grep -q '^NO_RUNS:'; then
    printf '%s\n' "$summary" | sed 's/^NO_RUNS: //'
    return 3
  fi

  printf '%s\n' "$summary" | grep '^RUN |' | sed 's/^RUN | //'
  local summary_line pending failed_ids
  summary_line="$(printf '%s\n' "$summary" | grep '^SUMMARY ' || true)"
  pending="${summary_line#*pending=}"
  pending="${pending%% *}"
  pending="${pending:-0}"
  failed_ids="${summary_line#*failed=}"

  if [ -n "$failed_ids" ]; then
    echo ""
    echo "==> Detalle de fallas:"
    local run_id jobs_json
    for run_id in ${failed_ids//,/ }; do
      jobs_json="$(api_get "https://api.github.com/repos/$REPO_SLUG/actions/runs/$run_id/jobs?per_page=50")" || return 4
      printf '%s' "$jobs_json" | python3 -c '
import json, sys
data = json.load(sys.stdin)
run_id = sys.argv[1]
for j in data.get("jobs", []):
    c = j.get("conclusion")
    if c not in (None, "success", "skipped", "neutral"):
        jname = j["name"]
        jurl = j["html_url"]
        print(f"  [Run {run_id}] Job FALLIDO: {jname} ({c}) -> {jurl}")
        for s in j.get("steps", []):
            sc = s.get("conclusion")
            if sc not in (None, "success", "skipped", "neutral"):
                snum = s["number"]
                sname = s["name"]
                print(f"    - Paso {snum}: {sname} -> {sc}")
' "$run_id"
    done
    if command -v gh >/dev/null 2>&1; then
      echo "  Para ver logs completos: gh run view <run_id> --log-failed"
    fi
    return 1
  fi

  if [ "$pending" -gt 0 ]; then
    return 2
  fi
  return 0
}

if [ "$MODE" = "watch" ]; then
  echo "Monitoreando workflows en $REPO_SLUG para commit ${TARGET_SHA:0:7}..."
  attempts=0
  while true; do
    set +e
    inspect_once
    rc=$?
    set -e
    if [ "$rc" -eq 0 ]; then
      echo "Todos los workflows finalizaron sin errores."
      exit 0
    elif [ "$rc" -eq 1 ]; then
      exit 1
    elif [ "$rc" -eq 4 ]; then
      echo "ERROR: no se pudo consultar la API de GitHub." >&2
      exit 1
    elif [ "$rc" -eq 3 ]; then
      attempts=$((attempts + 1))
      if [ "$attempts" -ge 8 ]; then
        echo "No aparecieron ejecuciones en GitHub Actions para ${TARGET_SHA:0:7}." >&2
        exit 1
      fi
    fi
    sleep "$POLL_SECONDS"
  done
else
  set +e
  inspect_once
  rc=$?
  set -e
  if [ "$rc" -eq 2 ]; then
    echo "Hay ejecuciones en progreso. Usa --watch para esperar al resultado."
    exit 0
  elif [ "$rc" -eq 3 ]; then
    exit 0
  elif [ "$rc" -eq 4 ]; then
    echo "ERROR: no se pudo consultar la API de GitHub." >&2
    exit 1
  fi
  exit "$rc"
fi
