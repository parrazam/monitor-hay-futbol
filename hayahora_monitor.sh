#!/usr/bin/env bash
# =============================================================================
# hayahora_monitor.sh - Monitor de bloqueos de LaLiga via hayahora.futbol
#
# Consulta la API de hayahora.futbol, determina si hay bloqueo activo
# (= hay fútbol y LaLiga está censurando) y notifica via Ntfy SOLO cuando
# el estado cambia (de bloqueado a libre o viceversa).
#
# Guarda un fichero mínimo (.hayahora_last_state) con el último estado
# notificado (true/false). Si el estado actual coincide, no se notifica. Así es
# seguro ejecutarlo con alta frecuencia sin spam.
#
# Si la API no está disponible, solo se registra el error y se omite el
# heartbeat: es Uptime Kuma quien avisa si la caída se prolonga.
#
# Uso con cron (cada 2-5 minutos):
#   */3 * * * * /ruta/a/hayahora_monitor.sh >> /var/log/hayahora.log 2>&1
#
# Requiere: curl, jq
# Configuración: fichero .env junto al script (ver .env.example)
# =============================================================================

set -euo pipefail

# ── Cargar .env ──────────────────────────────────────────────────────────────
# Ruta absoluta al directorio del script (necesario para cron)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/.env"

if [[ ! -f "$ENV_FILE" ]]; then
    echo "ERROR: No se encontró ${ENV_FILE}" >&2
    exit 1
fi

# Cargar variables (compatible con cron, sin exportar basura)
# shellcheck source=/dev/null
set -a
source "$ENV_FILE"
set +a

# ── Validar variables requeridas ─────────────────────────────────────────────
: "${NTFY_URL:?ERROR: NTFY_URL no definida en .env}"

# Opcionales con defaults
API_URL="${API_URL:-https://hayahora.futbol/estado/data.json}"
CURL_TIMEOUT="${CURL_TIMEOUT:-15}"
STATE_FILE="${STATE_FILE:-${SCRIPT_DIR}/.hayahora_last_state}"
# Porcentaje mínimo de IPs bloqueadas en un ISP para considerar bloqueo real.
# Cuando LaLiga bloquea, >90% de las IPs de cada ISP pasan a true simultáneamente.
# Un umbral de 50% filtra el ruido residual (IPs sueltas que quedan en true).
BLOCK_THRESHOLD_PCT="${BLOCK_THRESHOLD_PCT:-50}"
# (Opcional) URL de push de Uptime Kuma. Si está definida, se enviará un
# GET al finalizar la ejecución con éxito como heartbeat.
UPTIME_KUMA_PUSH_URL="${UPTIME_KUMA_PUSH_URL:-}"
# (Opcional) Token Bearer de Ntfy, si el topic está protegido.
NTFY_TOKEN="${NTFY_TOKEN:-}"

# ── Funciones ────────────────────────────────────────────────────────────────

log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"
}

CURRENT_STEP="inicialización"

# send_ntfy TITULO CUERPO PRIORIDAD TAGS
send_ntfy() {
    local title="$1" body="$2" priority="$3" tags="$4"
    local auth_args=()
    [[ -n "$NTFY_TOKEN" ]] && auth_args=(-H "Authorization: Bearer ${NTFY_TOKEN}")
    if curl -fsS -o /dev/null --max-time "$CURL_TIMEOUT" \
        -H "Title: ${title}" \
        -H "Priority: ${priority}" \
        -H "Tags: ${tags}" \
        -H "Click: https://hayahora.futbol" \
        ${auth_args[@]+"${auth_args[@]}"} \
        --data-raw "$body" \
        "$NTFY_URL"; then
        log "Ntfy: notificación enviada"
    else
        log "ERROR: no se pudo enviar la notificación a Ntfy" >&2
        return 1
    fi
}

# Fallo que requiere atención: registra, notifica y termina.
die() {
    local msg="$1"
    log "ERROR: $msg" >&2
    send_ntfy "hayahora_monitor: fallo en '${CURRENT_STEP}'" \
        "Paso: ${CURRENT_STEP}
Motivo: ${msg}" high warning || true
    exit 1
}

# API caída o sin datos útiles: solo registra y termina sin heartbeat ni
# notificación. El estado guardado no se toca.
api_unavailable() {
    log "ERROR: API no disponible: $1. Se omite el heartbeat." >&2
    exit 1
}

on_unexpected_error() {
    local code=$?
    local line="$1"
    local cmd="$2"
    send_ntfy "hayahora_monitor: fallo inesperado en '${CURRENT_STEP}'" \
        "Paso: ${CURRENT_STEP}
Línea: ${line}
Comando: ${cmd}
Exit code: ${code}" high warning || true
    exit "$code"
}
trap 'on_unexpected_error "$LINENO" "$BASH_COMMAND"' ERR

send_heartbeat() {
    [[ -z "$UPTIME_KUMA_PUSH_URL" ]] && return 0
    if curl -fsS -o /dev/null --max-time "$CURL_TIMEOUT" "$UPTIME_KUMA_PUSH_URL"; then
        log "Uptime Kuma: push enviado"
    else
        log "WARN: Uptime Kuma push falló"
    fi
}

# ── Obtener datos de la API ──────────────────────────────────────────────────

CURRENT_STEP="consulta a la API de hayahora.futbol"
log "Consultando API: ${API_URL}"

API_RESPONSE=$(curl -fsS --max-time "$CURL_TIMEOUT" "$API_URL") \
    || api_unavailable "no se pudo contactar con ${API_URL}"

# Respuesta vacía o que no es JSON (p. ej. una página de error con HTTP 200)
if ! printf '%s' "$API_RESPONSE" | jq -e 'type' >/dev/null 2>&1; then
    api_unavailable "la respuesta no es JSON. Muestra (300B): ${API_RESPONSE:0:300}"
fi

# Sin entradas no se puede saber si hay bloqueo; no confundir con "libre"
if printf '%s' "$API_RESPONSE" | jq -e '.data? == []' >/dev/null; then
    api_unavailable "la respuesta no contiene ninguna entrada (.data vacío)"
fi

# ── Analizar JSON ────────────────────────────────────────────────────────────
# Estrategia por proporción:
#   1. Para cada ISP, calcular qué porcentaje de sus IPs tienen state=true
#      en su último stateChange.
#   2. Si ALGÚN ISP supera BLOCK_THRESHOLD_PCT → bloqueo activo (hay fútbol).
#   3. Si ninguno lo supera → son IPs residuales/ruido → no hay bloqueo.
#
# Esto funciona porque cuando LaLiga activa el bloqueo, >90% de las IPs de
# cada ISP pasan a true simultáneamente. Las IPs sueltas que quedan en true
# después son artefactos que no representan un bloqueo real.

CURRENT_STEP="análisis del JSON de la API"
JQ_STDERR=$(mktemp)
trap 'rm -f "$JQ_STDERR"' EXIT

if ! ISP_STATS=$(echo "$API_RESPONSE" | jq --argjson threshold "$BLOCK_THRESHOLD_PCT" '
    if (.data | type) != "array" then
        error("payload inesperado: .data no es un array (type=\(.data | type))")
    else . end
    | [.data[] | {isp, blocked: (.stateChanges[-1].state // false)}]
    | group_by(.isp)
    | map({
        isp: .[0].isp,
        total: length,
        blocked: ([.[] | select(.blocked == true)] | length),
        pct: (([.[] | select(.blocked == true)] | length) * 100.0 / length)
      })
    | {
        isps: .,
        any_over_threshold: (any(.[]; .pct >= $threshold)),
        blocked_isps_over: [.[] | select(.pct >= $threshold) | .isp]
      }
' 2>"$JQ_STDERR"); then
    JQ_ERR=$(<"$JQ_STDERR")
    die "jq falló analizando el JSON de la API. Error: ${JQ_ERR}. Muestra (300B): ${API_RESPONSE:0:300}"
fi

if [[ -z "$ISP_STATS" || "$ISP_STATS" == "null" ]]; then
    die "No se pudieron extraer datos del JSON de la API"
fi

BLOCK_ACTIVE=$(echo "$ISP_STATS" | jq -r '.any_over_threshold')
LAST_UPDATE=$(echo "$API_RESPONSE" | jq -r '.lastUpdate')
TOTAL_ENTRIES=$(echo "$API_RESPONSE" | jq '.data | length')
BLOCKED_COUNT=$(echo "$API_RESPONSE" | jq '[.data[] | select(.stateChanges[-1].state == true)] | length')
BLOCKED_ISPS=$(echo "$ISP_STATS" | jq -r '[.isps[] | select(.blocked > 0) | "• \(.isp): \(.blocked)/\(.total) (\(.pct | round)%)"] | join("\n")')
BLOCKED_ISPS_OVER=$(echo "$ISP_STATS" | jq -r '.blocked_isps_over | join(", ")')

# El estado efectivo: true solo si algún ISP supera el umbral
if [[ "$BLOCK_ACTIVE" == "true" ]]; then
    LATEST_STATE="true"
else
    LATEST_STATE="false"
fi

log "Umbral: ${BLOCK_THRESHOLD_PCT}% | Bloqueo activo: ${BLOCK_ACTIVE}"
log "Bloqueados: ${BLOCKED_COUNT}/${TOTAL_ENTRIES} entradas | Detalle ISPs: ${BLOCKED_ISPS}"

# ── Detectar cambio de estado ────────────────────────────────────────────────
# Fichero de estado: una línea con el último estado notificado (true/false).
# Si el estado actual coincide con el guardado → sin cambios → no notificar.

CURRENT_STEP="detección de cambio de estado"
PREV_RECORD=""
if [[ -f "$STATE_FILE" ]]; then
    PREV_RECORD=$(cat "$STATE_FILE" 2>/dev/null || echo "")
fi

CURRENT_RECORD="${LATEST_STATE}"

if [[ "$CURRENT_RECORD" == "$PREV_RECORD" ]]; then
    log "Sin cambios desde la última ejecución (${CURRENT_RECORD}). No se notifica."
    CURRENT_STEP="push de heartbeat a Uptime Kuma"
    send_heartbeat
    exit 0
fi

log "¡Cambio detectado! Anterior: '${PREV_RECORD:-<primera ejecución>}' → Actual: '${CURRENT_RECORD}'"

# ── Construir y enviar mensaje ───────────────────────────────────────────────

if [[ "$LATEST_STATE" == "true" ]]; then
    TITLE="¡HAY FÚTBOL! LaLiga está censurando Internet"
    PRIORITY="high"
    TAGS="rotating_light"
    MSG="${BLOCKED_COUNT} de ${TOTAL_ENTRIES} entradas bloqueadas.
ISPs afectados (≥${BLOCK_THRESHOLD_PCT}%): ${BLOCKED_ISPS_OVER}

${BLOCKED_ISPS}

Si no puedes acceder a alguna web, prueba con una VPN.
Datos de la API: ${LAST_UPDATE}"
    log "BLOQUEO ACTIVO → enviando alerta a Ntfy"
else
    TITLE="Se acabó el fútbol: Internet libre de nuevo"
    PRIORITY="default"
    TAGS="white_check_mark"
    MSG="Los bloqueos de LaLiga han cesado.
${BLOCKED_ISPS:+
IPs residuales bloqueadas:
${BLOCKED_ISPS}
}
Datos de la API: ${LAST_UPDATE}"
    log "BLOQUEO FINALIZADO → enviando aviso a Ntfy"
fi

CURRENT_STEP="envío de notificación a Ntfy"
if send_ntfy "$TITLE" "$MSG" "$PRIORITY" "$TAGS"; then
    # Solo guardar estado si el envío fue exitoso (así reintenta en la próxima)
    echo "$CURRENT_RECORD" > "$STATE_FILE"
    log "Estado guardado en ${STATE_FILE}"
else
    log "ERROR: no se guarda estado; se reintentará en la próxima ejecución. Se omite el heartbeat." >&2
    exit 1
fi

CURRENT_STEP="push de heartbeat a Uptime Kuma"
send_heartbeat

log "Finalizado correctamente."
