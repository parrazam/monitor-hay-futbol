#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MONITOR_SCRIPT="${SCRIPT_DIR}/hayahora_monitor.sh"
WORK_DIR=$(mktemp -d)
PASSED=0
FAILED=0
MOCK_PID=""

stop_mock() {
    [[ -z "$MOCK_PID" ]] && return 0
    kill "$MOCK_PID" 2>/dev/null || true
    wait "$MOCK_PID" 2>/dev/null || true
    MOCK_PID=""
}

cleanup() {
    stop_mock
    rm -rf "$WORK_DIR"
}
trap cleanup EXIT

for cmd in curl jq python3; do
    if ! command -v "$cmd" >/dev/null; then
        echo "ERROR: los tests necesitan '${cmd}' y no está instalado" >&2
        exit 1
    fi
done

# El servidor simulado es local: no debe pasar por ningún proxy
export NO_PROXY="127.0.0.1" no_proxy="127.0.0.1"

echo "========================================"
echo " Test suite: hayahora_monitor.sh"
echo "========================================"
echo ""

# ── Datos simulados ──────────────────────────────────────────────────────────

cat > "${WORK_DIR}/api_blocked.json" <<'JSON'
{"lastUpdate":"2026-04-10 20:01:00","data":[{"ip":"104.16.93.114","isp":"Movistar","description":"Cloudflare","stateChanges":[{"timestamp":"2026-04-10T15:00:00Z","state":false},{"timestamp":"2026-04-10T20:00:00Z","state":true}]},{"ip":"104.16.93.114","isp":"Vodafone","description":"Cloudflare","stateChanges":[{"timestamp":"2026-04-10T15:00:00Z","state":false},{"timestamp":"2026-04-10T19:58:00Z","state":true}]},{"ip":"104.16.94.114","isp":"DIGI","description":"Cloudflare","stateChanges":[{"timestamp":"2026-04-10T15:00:00Z","state":false},{"timestamp":"2026-04-10T19:55:00Z","state":true}]}]}
JSON

cat > "${WORK_DIR}/api_free.json" <<'JSON'
{"lastUpdate":"2026-04-10 23:30:00","data":[{"ip":"104.16.93.114","isp":"Movistar","description":"Cloudflare","stateChanges":[{"timestamp":"2026-04-10T20:00:00Z","state":true},{"timestamp":"2026-04-10T22:30:00Z","state":false}]},{"ip":"104.16.93.114","isp":"Vodafone","description":"Cloudflare","stateChanges":[{"timestamp":"2026-04-10T19:58:00Z","state":true},{"timestamp":"2026-04-10T22:28:00Z","state":false}]},{"ip":"104.16.94.114","isp":"DIGI","description":"Cloudflare","stateChanges":[{"timestamp":"2026-04-10T19:55:00Z","state":true},{"timestamp":"2026-04-10T22:25:00Z","state":false}]}]}
JSON

# ── Helper: montar entorno de integración ────────────────────────────────────

# Un único servidor simula los tres servicios en un puerto libre:
#   GET /data → API     GET /api/push/... → Uptime Kuma     POST → Ntfy
# TCPServer en vez de HTTPServer: este último resuelve el nombre del host al
# arrancar, lo que puede tardar varios segundos según el DNS de la máquina.
cat > "${WORK_DIR}/mock.py" <<'PY'
import http.server, os, socketserver, sys
api_file, ntfy_out, kuma_out, port_file = sys.argv[1:]

def append(path, data):
    with open(path, 'ab') as f:
        f.write(data)

class H(http.server.BaseHTTPRequestHandler):
    def reply(self, body):
        self.send_response(200); self.end_headers(); self.wfile.write(body)
    def do_GET(self):
        if self.path.startswith('/api/push/'):
            append(kuma_out, b'ping ' + self.path.encode() + b'\n')
            self.reply(b'OK')
        else:
            with open(api_file, 'rb') as f:
                self.reply(f.read())
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get('Content-Length', 0)))
        title = self.headers.get('Title', '').encode('latin-1')
        auth = self.headers.get('Authorization', '').encode()
        append(ntfy_out, b'TITLE=' + title + b'\nAUTH=' + auth + b'\nBODY=' + body + b'\n---\n')
        self.reply(b'ok')
    def log_message(self, *a): pass

server = socketserver.TCPServer(('127.0.0.1', 0), H)
with open(port_file + '.tmp', 'w') as f:
    f.write(str(server.server_address[1]))
os.rename(port_file + '.tmp', port_file)
server.serve_forever()
PY

# start_mock API_JSON_FILE — espera a que arranque y deja el puerto en MOCK_PORT
start_mock() {
    local port_file="${T}/port" i
    stop_mock
    python3 "${WORK_DIR}/mock.py" "$1" "$NTFY_BODY_FILE" "$KUMA_BODY_FILE" "$port_file" &
    MOCK_PID=$!
    for ((i = 0; i < 300; i++)); do
        if [[ -f "$port_file" ]]; then
            MOCK_PORT=$(cat "$port_file")
            return 0
        fi
        kill -0 "$MOCK_PID" 2>/dev/null || break
        sleep 0.1
    done
    echo "ERROR: el servidor simulado no ha arrancado; no se pueden ejecutar los tests" >&2
    exit 1
}

# setup_test TEST_DIR API_JSON_FILE STATE_FILE_CONTENT(optional)
# Con API_JSON_FILE vacío no se levanta la API (connection refused).
# Sets globals: T, NTFY_BODY_FILE, KUMA_BODY_FILE, T_STATE_FILE
setup_test() {
    local test_dir="$1" api_json="$2" prev_state="${3:-}"
    T="${WORK_DIR}/${test_dir}"
    NTFY_BODY_FILE="${T}/ntfy_body.txt"
    KUMA_BODY_FILE="${T}/kuma_body.txt"
    T_STATE_FILE="${T}/.hayahora_last_state"
    mkdir -p "$T"
    cp "$MONITOR_SCRIPT" "$T/hayahora_monitor.sh"
    chmod +x "$T/hayahora_monitor.sh"

    start_mock "$api_json"
    local base="http://127.0.0.1:${MOCK_PORT}"
    local api_url="${base}/data"
    [[ -z "$api_json" ]] && api_url="http://127.0.0.1:1"

    cat > "$T/.env" <<ENV
NTFY_URL=${base}/mi-topic
NTFY_TOKEN=secreto123
UPTIME_KUMA_PUSH_URL=${base}/api/push/abc?status=up
API_URL=${api_url}
CURL_TIMEOUT=5
STATE_FILE=${T_STATE_FILE}
ENV

    if [[ -n "$prev_state" ]]; then
        echo "$prev_state" > "$T_STATE_FILE"
    fi
}

# run_expect_failure PATRON ETIQUETA
run_expect_failure() {
    local pattern="$1" label="$2" output
    if output=$("$T/hayahora_monitor.sh" 2>&1); then
        echo "  ✗ ${label} (debería haber fallado)"; FAILED=$((FAILED+1))
    elif grep -q "$pattern" <<<"$output"; then
        echo "  ✓ ${label}"; PASSED=$((PASSED+1))
    else
        echo "  ✗ ${label} (patrón '${pattern}' no está en la salida: ${output})"; FAILED=$((FAILED+1))
    fi
}

assert_no_file() {
    local file="$1" label="$2"
    if [[ ! -f "$file" ]]; then
        echo "  ✓ ${label}"; PASSED=$((PASSED+1))
    else
        echo "  ✗ ${label} (fichero existe pero no debería)"; FAILED=$((FAILED+1))
    fi
}

assert_state_file() {
    local file="$1" expected="$2" label="$3"
    if [[ -f "$file" ]] && [[ "$(cat "$file")" == "$expected" ]]; then
        echo "  ✓ ${label}"; PASSED=$((PASSED+1))
    else
        echo "  ✗ ${label} (esperado '${expected}', obtenido '$(cat "$file" 2>/dev/null || echo "<no existe>")')"; FAILED=$((FAILED+1))
    fi
}

assert_file_contains() {
    local file="$1" pattern="$2" label="$3"
    if [[ -f "$file" ]] && grep -q "$pattern" "$file"; then
        echo "  ✓ ${label}"; PASSED=$((PASSED+1))
    else
        echo "  ✗ ${label} (patrón '${pattern}' no encontrado en ${file})"; FAILED=$((FAILED+1))
    fi
}

# ── Test 1: Primera ejecución — bloqueo activo → NOTIFICA ───────────────────
echo "── Test 1: Primera ejecución con bloqueo → notifica ──"
setup_test "t1" "${WORK_DIR}/api_blocked.json"
"$T/hayahora_monitor.sh" 2>&1 | grep -E "(Cambio|BLOQUEO|Finalizado)" || true

assert_file_contains "$NTFY_BODY_FILE" "LaLiga" "Alerta de bloqueo enviada"
assert_file_contains "$NTFY_BODY_FILE" "AUTH=Bearer secreto123" "Ntfy recibe token Bearer"
assert_state_file "$T_STATE_FILE" "true" "Estado guardado correctamente"
echo ""

# ── Test 2: Segunda ejecución sin cambios → NO notifica ─────────────────────
echo "── Test 2: Misma ejecución sin cambios → no notifica ──"
setup_test "t2" "${WORK_DIR}/api_blocked.json" "true"
OUTPUT=$("$T/hayahora_monitor.sh" 2>&1) || true
echo "$OUTPUT" | grep -E "(Sin cambios)" || true

assert_no_file "$NTFY_BODY_FILE" "No se envió mensaje (correcto)"
echo ""

# ── Test 3: Transición bloqueado→libre → NOTIFICA ───────────────────────────
echo "── Test 3: Transición bloqueado → libre → notifica ──"
setup_test "t3" "${WORK_DIR}/api_free.json" "true"
"$T/hayahora_monitor.sh" 2>&1 | grep -E "(Cambio|FINALIZADO|Finalizado)" || true

assert_file_contains "$NTFY_BODY_FILE" "Internet libre" "Mensaje de desbloqueo enviado"
assert_state_file "$T_STATE_FILE" "false" "Estado actualizado a false"
echo ""

# ── Test 4: Transición libre→bloqueado → NOTIFICA ───────────────────────────
echo "── Test 4: Transición libre → bloqueado → notifica ──"
setup_test "t4" "${WORK_DIR}/api_blocked.json" "false"
"$T/hayahora_monitor.sh" 2>&1 | grep -E "(Cambio|BLOQUEO|Finalizado)" || true

assert_file_contains "$NTFY_BODY_FILE" "LaLiga" "Alerta de bloqueo enviada"
assert_state_file "$T_STATE_FILE" "true" "Estado actualizado a true"
echo ""

# ── Test 5: Sin cambios en estado libre → NO notifica ───────────────────────
echo "── Test 5: Sin cambios en estado libre → no notifica ──"
setup_test "t5" "${WORK_DIR}/api_free.json" "false"
OUTPUT=$("$T/hayahora_monitor.sh" 2>&1) || true
echo "$OUTPUT" | grep -E "(Sin cambios)" || true

assert_no_file "$NTFY_BODY_FILE" "No se envió mensaje (correcto)"
echo ""

# ── Test 6: Sin .env falla correctamente ─────────────────────────────────────
echo "── Test 6: Sin .env debe fallar ──"
T="${WORK_DIR}/t6"; mkdir -p "$T"
cp "$MONITOR_SCRIPT" "$T/hayahora_monitor.sh"; chmod +x "$T/hayahora_monitor.sh"
if OUTPUT=$("$T/hayahora_monitor.sh" 2>&1); then
    echo "  ✗ No debería funcionar sin .env"; FAILED=$((FAILED+1))
else
    echo "$OUTPUT" | grep -q "No se encontró" && { echo "  ✓ Falla correctamente"; PASSED=$((PASSED+1)); } || { echo "  ✗ Error inesperado"; FAILED=$((FAILED+1)); }
fi

echo ""

# ── Test 7: Uptime Kuma — push al haber cambio de estado ────────────────────
echo "── Test 7: Uptime Kuma push tras cambio de estado ──"
setup_test "t7" "${WORK_DIR}/api_blocked.json"
"$T/hayahora_monitor.sh" 2>&1 | grep -E "(Uptime Kuma|Finalizado)" || true

assert_file_contains "$KUMA_BODY_FILE" "ping " "Uptime Kuma recibió el push"
echo ""

# ── Test 8: Uptime Kuma — push también sin cambios de estado ────────────────
echo "── Test 8: Uptime Kuma push aunque no haya cambios ──"
setup_test "t8" "${WORK_DIR}/api_blocked.json" "true"
"$T/hayahora_monitor.sh" 2>&1 | grep -E "(Sin cambios|Uptime Kuma)" || true

assert_no_file "$NTFY_BODY_FILE" "No se notificó a Ntfy (sin cambios)"
assert_file_contains "$KUMA_BODY_FILE" "ping " "Uptime Kuma recibió el push aunque no hubiera cambios"
echo ""

# ── Tests 9-11: API no disponible → solo log ────────────────────────────────
echo '<html>503 Service Unavailable</html>' > "${WORK_DIR}/api_html.json"
echo '{"lastUpdate":"2026-04-10 20:01:00","data":[]}' > "${WORK_DIR}/api_empty.json"

# test_api_unavailable DIR API_FILE PATRON_LOG
test_api_unavailable() {
    setup_test "$1" "$2" "true"
    run_expect_failure "$3" "Falla y registra el motivo"
    assert_no_file "$NTFY_BODY_FILE" "No se notifica a Ntfy"
    assert_no_file "$KUMA_BODY_FILE" "No se envía heartbeat"
    assert_state_file "$T_STATE_FILE" "true" "El estado guardado no cambia"
    echo ""
}

echo "── Test 9: API inaccesible → solo log ──"
test_api_unavailable "t9" "" "API no disponible: no se pudo contactar"
echo "── Test 10: Respuesta que no es JSON → solo log ──"
test_api_unavailable "t10" "${WORK_DIR}/api_html.json" "API no disponible: la respuesta no es JSON"
echo "── Test 11: .data vacío → solo log, no es 'Internet libre' ──"
test_api_unavailable "t11" "${WORK_DIR}/api_empty.json" "API no disponible: .*vacío"

# ── Test 12: JSON con formato inesperado → Ntfy con error rico ──────────────
echo "── Test 12: JSON sin .data → Ntfy recibe error de jq + muestra ──"
# Relleno grande: la muestra debe recortarse sin romper el script
python3 -c "import json; print(json.dumps({'error':'service unavailable','pad':'x'*300000}))" > "${WORK_DIR}/api_malformed.json"
setup_test "t12" "${WORK_DIR}/api_malformed.json"
run_expect_failure "payload inesperado" "El script falló como se esperaba"
assert_file_contains "$NTFY_BODY_FILE" "TITLE=hayahora_monitor" "Ntfy recibió notificación con título"
assert_file_contains "$NTFY_BODY_FILE" "análisis del JSON" "Ntfy incluye el paso 'análisis del JSON'"
assert_file_contains "$NTFY_BODY_FILE" "payload inesperado" "Ntfy incluye el mensaje de error de jq capturado"
assert_file_contains "$NTFY_BODY_FILE" "service unavailable" "Ntfy incluye muestra de la respuesta cruda"
assert_no_file "$KUMA_BODY_FILE" "No se envía heartbeat"
echo ""

# ── Test 13: Ntfy caído → no guarda estado (reintentará) ────────────────────
echo "── Test 13: Ntfy caído → no se guarda el estado ──"
setup_test "t13" "${WORK_DIR}/api_blocked.json" "false"
echo "NTFY_URL=http://127.0.0.1:1/mi-topic" >> "$T/.env"
run_expect_failure "se reintentará" "El script falló como se esperaba"
assert_state_file "$T_STATE_FILE" "false" "El estado guardado no cambia"
assert_no_file "$KUMA_BODY_FILE" "No se envía heartbeat"
echo ""

# ── Test 14: NTFY_URL es obligatoria ────────────────────────────────────────
echo "── Test 14: Sin NTFY_URL debe fallar ──"
setup_test "t14" "${WORK_DIR}/api_blocked.json"
grep -v '^NTFY_URL=' "$T/.env" > "$T/.env.new" && mv "$T/.env.new" "$T/.env"
run_expect_failure "NTFY_URL no definida" "Falla indicando la variable que falta"
echo ""

echo "========================================"
printf " Resultados: %d pasados, %d fallidos\n" "$PASSED" "$FAILED"
echo "========================================"
[[ $FAILED -eq 0 ]] && exit 0 || exit 1
