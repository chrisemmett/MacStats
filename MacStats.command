#!/bin/zsh
# Double-click in Finder to start MacStats and open the dashboard.
# Close this Terminal window (or press Ctrl+C) to stop the server.

cd "${0:A:h}" || exit 1
PORT="${MACSTATS_PORT:-8765}"
URL="http://127.0.0.1:$PORT"

# Already running? Just open the dashboard.
if curl -fs "$URL/api/stats" >/dev/null 2>&1; then
  echo "MacStats is already running at $URL (started elsewhere, so closing this window won't stop it)."
  echo "To stop it: kill \$(lsof -ti tcp:$PORT)"
  open "$URL"
  exit 0
fi

python3 server.py --port "$PORT" &
SERVER_PID=$!
trap 'kill $SERVER_PID 2>/dev/null; exit 0' INT TERM HUP EXIT

# Wait up to ~30 s (the first run compiles the probe) for the server to answer.
for _ in {1..60}; do
  if curl -fs "$URL/api/stats" >/dev/null 2>&1; then
    open "$URL"
    break
  fi
  if ! kill -0 $SERVER_PID 2>/dev/null; then
    echo "MacStats server failed to start."
    exit 1
  fi
  sleep 0.5
done

wait $SERVER_PID
