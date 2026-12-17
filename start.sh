#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKEND_DIR="$ROOT_DIR/backend"
FRONTEND_DIR="$ROOT_DIR/frontend"
LOG_DIR="$ROOT_DIR/logs"

STOP_DB_ON_EXIT=false
if [[ "${1:-}" == "--stop-db" ]]; then
  STOP_DB_ON_EXIT=true
elif [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
  echo "Usage: ./start.sh [--stop-db]"
  echo "  Starts PostgreSQL (Docker), runs Alembic migrations, and launches backend + frontend."
  echo "  --stop-db   Also stops the PostgreSQL Docker container when exiting."
  exit 0
fi

BACKEND_PID=""
FRONTEND_PID=""
TAIL_PID=""
COMPOSE_CMD=()

kill_tree() {
  local pid="${1:-}"
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    if command -v pkill >/dev/null 2>&1; then
      pkill -TERM -P "$pid" 2>/dev/null || true
    fi
    kill -TERM "$pid" 2>/dev/null || true
  fi
}

cleanup() {
  local exit_code=$?
  trap - EXIT INT TERM
  echo ""
  echo "🛑 Shutting down AgentMemory services..."
  kill_tree "$TAIL_PID"
  kill_tree "$FRONTEND_PID"
  kill_tree "$BACKEND_PID"
  wait "$TAIL_PID" "$FRONTEND_PID" "$BACKEND_PID" 2>/dev/null || true

  if [[ "$STOP_DB_ON_EXIT" == true && ${#COMPOSE_CMD[@]} -gt 0 ]]; then
    echo "🐘 Stopping PostgreSQL container..."
    (cd "$ROOT_DIR" && "${COMPOSE_CMD[@]}" stop) || true
  else
    echo "ℹ️  PostgreSQL container is still running. Stop it anytime with: docker compose down"
  fi
  exit "$exit_code"
}
trap cleanup EXIT INT TERM

echo "🔍 Checking prerequisites..."

for cmd in docker node npm; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "❌ Error: '$cmd' is required but not installed."
    exit 1
  fi
done

if docker compose version >/dev/null 2>&1; then
  COMPOSE_CMD=(docker compose)
elif command -v docker-compose >/dev/null 2>&1; then
  COMPOSE_CMD=(docker-compose)
else
  echo "❌ Error: Docker Compose is required but not installed."
  exit 1
fi

if ! docker info >/dev/null 2>&1; then
  echo "❌ Error: Docker daemon is not running. Please start Docker and try again."
  exit 1
fi

# 1. Ensure .env exists
if [[ ! -f "$ROOT_DIR/.env" ]]; then
  if [[ -f "$ROOT_DIR/.env.example" ]]; then
    echo "📄 Creating .env from .env.example..."
    cp "$ROOT_DIR/.env.example" "$ROOT_DIR/.env"
    echo "⚠️  Reminder: Update SECRET_KEY and LLM settings in .env if needed."
  else
    echo "❌ Error: Neither .env nor .env.example found in $ROOT_DIR."
    exit 1
  fi
fi

# 2. Ensure backend virtualenv & dependencies
VENV_DIR="$BACKEND_DIR/.venv"
VENV_PY="$VENV_DIR/bin/python"
if [[ ! -x "$VENV_PY" || ! -x "$VENV_DIR/bin/uvicorn" || ! -x "$VENV_DIR/bin/alembic" ]]; then
  echo "🐍 Setting up backend virtual environment..."
  if command -v uv >/dev/null 2>&1; then
    (
      cd "$BACKEND_DIR"
      [[ -x "$VENV_PY" ]] || uv venv --python 3.12
      uv pip install --python "$VENV_PY" -e ".[dev]"
    )
  elif command -v python3 >/dev/null 2>&1; then
    (
      cd "$BACKEND_DIR"
      [[ -x "$VENV_PY" ]] || python3 -m venv .venv
      "$VENV_PY" -m pip install -e ".[dev]"
    )
  else
    echo "❌ Error: Neither 'uv' nor 'python3' found."
    exit 1
  fi
fi

# 3. Ensure frontend node_modules
if [[ ! -d "$FRONTEND_DIR/node_modules" ]]; then
  echo "📦 Installing frontend dependencies..."
  (cd "$FRONTEND_DIR" && npm install)
fi

# 4. Port checks (before starting servers)
is_port_in_use() {
  local port="$1"
  "$VENV_PY" -c "
import socket, sys
s = socket.socket()
s.settimeout(0.5)
sys.exit(0 if s.connect_ex(('127.0.0.1', int(sys.argv[1]))) == 0 else 1)
" "$port"
}

if is_port_in_use 8000; then
  echo "❌ Error: Port 8000 is already in use. Stop the existing backend process first."
  exit 1
fi
if is_port_in_use 5173; then
  echo "❌ Error: Port 5173 is already in use. Stop the existing frontend process first."
  exit 1
fi

# 5. Start PostgreSQL + pgvector container and wait for healthcheck
echo "🐘 Starting PostgreSQL + pgvector..."
(cd "$ROOT_DIR" && "${COMPOSE_CMD[@]}" up -d)

echo "⏳ Waiting for PostgreSQL to become healthy..."
DB_READY=false
for _ in $(seq 1 30); do
  HEALTH="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}running{{end}}' agentmemory_db 2>/dev/null || echo "starting")"
  if [[ "$HEALTH" == "healthy" ]]; then
    DB_READY=true
    break
  fi
  sleep 2
done

if [[ "$DB_READY" != true ]]; then
  echo "❌ Error: PostgreSQL did not become healthy in time. Check: docker compose logs db"
  exit 1
fi

# 6. Run Alembic database migrations
echo "🗄️  Applying database migrations..."
(cd "$BACKEND_DIR" && "$VENV_DIR/bin/alembic" upgrade head)

# 7. Start Backend & Frontend
mkdir -p "$LOG_DIR"
: > "$LOG_DIR/backend.log"
: > "$LOG_DIR/frontend.log"

echo "⚙️  Starting FastAPI backend (:8000)..."
(cd "$BACKEND_DIR" && exec "$VENV_DIR/bin/uvicorn" app.main:app --reload --host 127.0.0.1 --port 8000) > "$LOG_DIR/backend.log" 2>&1 &
BACKEND_PID=$!

echo "⏳ Waiting for backend health check..."
BACKEND_READY=false
for _ in $(seq 1 45); do
  if ! kill -0 "$BACKEND_PID" 2>/dev/null; then
    echo "❌ Backend exited unexpectedly. Last log lines:"
    tail -n 30 "$LOG_DIR/backend.log" || true
    exit 1
  fi
  if "$VENV_PY" -c "
import sys, urllib.request
try:
    with urllib.request.urlopen('http://127.0.0.1:8000/health', timeout=1) as r:
        sys.exit(0 if r.status == 200 else 1)
except Exception:
    sys.exit(1)
" >/dev/null 2>&1; then
    BACKEND_READY=true
    break
  fi
  sleep 1
done

if [[ "$BACKEND_READY" != true ]]; then
  echo "❌ Backend did not become healthy in time. Check logs/backend.log:"
  tail -n 30 "$LOG_DIR/backend.log" || true
  exit 1
fi

echo "🎨 Starting Vite frontend (:5173)..."
(cd "$FRONTEND_DIR" && exec npm run dev) > "$LOG_DIR/frontend.log" 2>&1 &
FRONTEND_PID=$!

echo "⏳ Waiting for frontend dev server..."
FRONTEND_READY=false
for _ in $(seq 1 30); do
  if ! kill -0 "$FRONTEND_PID" 2>/dev/null; then
    echo "❌ Frontend exited unexpectedly. Last log lines:"
    tail -n 30 "$LOG_DIR/frontend.log" || true
    exit 1
  fi
  if "$VENV_PY" -c "
import sys, urllib.request
for url in ('http://localhost:5173', 'http://127.0.0.1:5173'):
    try:
        with urllib.request.urlopen(url, timeout=1) as r:
            if r.status < 500:
                sys.exit(0)
    except Exception:
        pass
sys.exit(1)
" >/dev/null 2>&1; then
    FRONTEND_READY=true
    break
  fi
  sleep 1
done

if [[ "$FRONTEND_READY" != true ]]; then
  echo "❌ Frontend did not respond in time. Check logs/frontend.log:"
  tail -n 30 "$LOG_DIR/frontend.log" || true
  exit 1
fi

echo ""
echo "============================================================"
echo "🚀 AgentMemory is live!"
echo "👉 Web App:   http://localhost:5173"
echo "👉 API Docs:  http://127.0.0.1:8000/docs"
echo "👉 Health:    http://127.0.0.1:8000/health"
echo "📄 Logs:      logs/backend.log & logs/frontend.log"
echo "Press Ctrl+C to stop backend and frontend."
echo "============================================================"
echo ""

tail -n 10 -f "$LOG_DIR/backend.log" "$LOG_DIR/frontend.log" &
TAIL_PID=$!

wait "$BACKEND_PID" "$FRONTEND_PID"
