#!/usr/bin/env bash
# Runs the checks that used to run in GitHub Actions (.github/workflows/ci.yml), locally,
# in the same order: api, js, release, then e2e. Every step runs even after a failure, so
# the summary shows every result.
# Run it before merging anything to master, and paste the summary into the PR.
#
#   bash scripts/check.sh                 # everything
#   bash scripts/check.sh --quick         # skip the slow steps: phone bundle (expo export),
#                                         # both dependency audits, and Playwright e2e
#   bash scripts/check.sh --skip-install  # reuse the current node_modules instead of `npm ci`
#
# Needs Node 22, uv and Docker. Each database job gets its own throwaway postgres:16
# container on a random free port, removed when the script exits. Playwright's API server
# still uses port 8765 (apps/web/playwright.config.ts), so run one e2e suite at a time.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"

QUICK=0
SKIP_INSTALL=0
for arg in "$@"; do
  case "$arg" in
    --quick) QUICK=1 ;;
    --skip-install) SKIP_INSTALL=1 ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done

RESULTS=()
FAILED=0
CONTAINERS=()
TMP="$(mktemp -d "${TMPDIR:-/tmp}/swolltech-check.XXXXXX")"

cleanup() {
  if [ "${#CONTAINERS[@]}" -gt 0 ]; then
    docker stop "${CONTAINERS[@]}" >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# step "<name>" <command...>: runs the command, records PASS/FAIL, never aborts the script.
# Step functions chain their commands with && (set -e does not apply inside them here).
step() {
  local name="$1"; shift
  local start=$SECONDS rc=0
  printf '\n==> %s\n' "$name"
  "$@" || rc=$?
  if [ "$rc" -eq 0 ]; then
    RESULTS+=("PASS  $name ($((SECONDS - start))s)")
  else
    RESULTS+=("FAIL  $name (exit $rc, $((SECONDS - start))s)")
    FAILED=1
  fi
  return "$rc"
}
skip() { RESULTS+=("SKIP  $1 ($2)"); }

summary() {
  printf '\n==================== check summary ====================\n'
  printf '%s\n' "${RESULTS[@]}"
  if [ "$FAILED" -eq 0 ]; then echo "RESULT: PASS"; else echo "RESULT: FAIL"; fi
  printf '(node %s, %s)\n' "$(node -v)" "$(git rev-parse --short HEAD 2>/dev/null || echo '?')"
}

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

# start_pg <db>: starts a throwaway postgres:16 and sets PG_PORT. Returns non-zero if it never gets ready.
start_pg() {
  local db="$1" cid i
  PG_PORT="$(free_port)"
  cid="$(docker run --rm -d -p "127.0.0.1:${PG_PORT}:5432" \
    -e POSTGRES_PASSWORD=postgres -e POSTGRES_DB="$db" postgres:16)" || return 1
  CONTAINERS+=("$cid")
  # Check over TCP: during first-boot init Postgres only listens on the socket.
  for i in $(seq 1 60); do
    if docker exec "$cid" pg_isready -h 127.0.0.1 -U postgres -d "$db" >/dev/null 2>&1; then
      echo "postgres:16 ($db) ready on port $PG_PORT"
      return 0
    fi
    sleep 1
  done
  echo "postgres:16 ($db) did not become ready" >&2
  docker logs "$cid" 2>&1 | tail -20 >&2
  return 1
}

node_major="$(node -v | sed -E 's/^v([0-9]+).*/\1/')"
if [ "$node_major" != "22" ]; then
  echo "Note: CI used Node 22; this machine has $(node -v)."
fi
if [ -f apps/api/.env ]; then
  echo "Note: apps/api/.env exists and the API reads it; CI ran without one."
fi

API_OK=1
JS_OK=1
RELEASE_OK=1

# ---------------------------------------------------------------- job "api"
api_migrate() {
  cd "$ROOT/apps/api" &&
    uv sync &&
    MIGRATION_DATABASE_URL="postgresql://postgres:postgres@localhost:${PG_PORT}/swolltech_test" uv run python -m scripts.migrate
}
api_pytest() {
  cd "$ROOT/apps/api" &&
    TEST_DATABASE_URL="postgresql+asyncpg://postgres:postgres@localhost:${PG_PORT}/swolltech_test" \
      uv run pytest --cov --cov-report=term --cov-fail-under=80
}
job_api() {
  step "api: start postgres:16" start_pg swolltech_test || {
    API_OK=0; skip "api: uv sync + migrate" "no database"; skip "api: pytest (coverage >= 80%)" "no database"; return 0
  }
  step "api: uv sync + migrate" api_migrate || {
    API_OK=0; skip "api: pytest (coverage >= 80%)" "migrate failed"; return 0
  }
  step "api: pytest (coverage >= 80%)" api_pytest || API_OK=0
}

# ---------------------------------------------------------------- job "js"
INSTALL_OK=1
job_js() {
  cd "$ROOT"
  if [ "$SKIP_INSTALL" -eq 1 ]; then
    skip "js: npm ci" "--skip-install"
  else
    step "js: npm ci" npm ci || {
      INSTALL_OK=0; JS_OK=0
      for s in typecheck test:js "web build"; do skip "js: $s" "install failed"; done
      return 0
    }
  fi
  step "js: typecheck" npm run typecheck || JS_OK=0
  step "js: test:js" npm run test:js || JS_OK=0
  step "js: web build" npm run build -w @swolltech/web || JS_OK=0
}

# ---------------------------------------------------------------- job "release"
release_contract() {
  cd "$ROOT/apps/api" &&
    uv sync &&
    uv run python -c "import json, sys; from swolltech.main import app; json.dump(app.openapi(), open(sys.argv[1], 'w'))" "$TMP/openapi.json" &&
    python3 -c "import json,sys; a=json.load(open(sys.argv[1])); b=json.load(open('../../packages/api-client/openapi.json')); sys.exit(0 if a==b else 'openapi.json is stale: regenerate it (see README)')" "$TMP/openapi.json"
}
release_unsafe_config() {
  cd "$ROOT/apps/api" &&
    VERCEL=1 \
    VERCEL_ENV=production \
    DATABASE_URL='postgresql://x:y@ep-ci-pooler.us-west-2.aws.neon.tech/neondb?sslmode=require' \
    NEON_AUTH_BASE_URL='https://ep-ci.neonauth.us-west-2.aws.neon.tech/neondb/auth' \
    CORS_ORIGINS='https://swolltech.com' \
    DEV_TOKEN_ENABLED=true \
    DEV_JWT_SECRET='ci-secret-ci-secret-ci-secret-ci-secret' \
    uv run python - <<'PY'
import asyncio
from swolltech.main import app, lifespan
async def main():
    try:
        async with lifespan(app):
            raise SystemExit("API started with DEV_TOKEN_ENABLED on Vercel")
    except RuntimeError as exc:
        assert "Refusing to start" in str(exc), exc
        print("ok:", exc)
asyncio.run(main())
PY
}
release_phone_bundle() {
  cd "$ROOT/apps/mobile" &&
    EXPO_PUBLIC_API_URL=https://api.example.test \
    EXPO_PUBLIC_NEON_AUTH_URL=https://ep-ci.neonauth.us-west-2.aws.neon.tech/neondb/auth \
      npx expo export --platform ios --output-dir "$TMP/expo-export"
}
release_js_audit() {
  cd "$ROOT" && node scripts/audit.mjs
}
release_py_audit() {
  cd "$ROOT/apps/api" &&
    uv export --no-dev --no-emit-project --format requirements-txt --no-hashes > "$TMP/requirements.txt" &&
    uvx pip-audit -r "$TMP/requirements.txt"
}
job_release() {
  step "release: API contract matches the routes" release_contract || RELEASE_OK=0
  step "release: API refuses an unsafe config on Vercel" release_unsafe_config || RELEASE_OK=0
  if [ "$QUICK" -eq 1 ]; then
    skip "release: phone release bundle builds" "--quick"
    skip "release: no high-severity JS advisories" "--quick"
    skip "release: no known API dependency vulnerabilities" "--quick"
    return 0
  fi
  if [ "$INSTALL_OK" -eq 1 ]; then
    step "release: phone release bundle builds" release_phone_bundle || RELEASE_OK=0
    step "release: no high-severity JS advisories" release_js_audit || RELEASE_OK=0
  else
    RELEASE_OK=0
    skip "release: phone release bundle builds" "install failed"
    skip "release: no high-severity JS advisories" "install failed"
  fi
  step "release: no known API dependency vulnerabilities" release_py_audit || RELEASE_OK=0
}

# ---------------------------------------------------------------- job "e2e" (CI: needs api, js, release)
e2e_setup() {
  cd "$ROOT/apps/api" && uv sync &&
    cd "$ROOT/apps/web" && npx playwright install chromium
}
# Playwright's API server is pinned to 8765 (apps/web/playwright.config.ts). If anything else
# listens there (on IPv4 or IPv6), Playwright polls the wrong server and times out after 2 minutes.
e2e_port_free() {
  local holders
  holders="$(lsof -nP -iTCP:8765 -sTCP:LISTEN 2>/dev/null || true)"
  if [ -n "$holders" ]; then
    echo "Port 8765 is already in use; stop this process and run again:" >&2
    echo "$holders" >&2
    return 1
  fi
}
e2e_run() {
  cd "$ROOT/apps/web" &&
    E2E_DATABASE_URL="postgresql+asyncpg://postgres:postgres@localhost:${PG_PORT}/swolltech_e2e" \
    E2E_WEB_PORT="$(free_port)" \
      npx playwright test
}
job_e2e() {
  if [ "$QUICK" -eq 1 ]; then
    skip "e2e: Playwright (web)" "--quick"; return 0
  fi
  if [ "$API_OK$JS_OK$RELEASE_OK" != "111" ]; then
    echo "Note: CI ran e2e only after api, js and release passed; running it anyway so every result shows."
  fi
  step "e2e: API port 8765 is free" e2e_port_free || { skip "e2e: Playwright (web)" "port 8765 in use"; return 0; }
  step "e2e: start postgres:16" start_pg swolltech_e2e || { skip "e2e: Playwright (web)" "no database"; return 0; }
  step "e2e: uv sync + install Chromium" e2e_setup || { skip "e2e: Playwright (web)" "setup failed"; return 0; }
  step "e2e: Playwright (web)" e2e_run || true
}

job_api
job_js
job_release
job_e2e

cd "$ROOT"
summary
exit "$FAILED"
