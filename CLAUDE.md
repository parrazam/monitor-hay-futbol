# CLAUDE.md

Script bash que monitoriza bloqueos de LaLiga via la API de hayahora.futbol y notifica via Ntfy. Opcionalmente envía heartbeats a Uptime Kuma (siempre que termine con éxito).

## Estructura

- `hayahora_monitor.sh` — Script principal. Consulta la API, evalúa el estado por proporción de IPs bloqueadas por ISP y notifica via Ntfy solo cuando hay cambio de estado.
- `test_hayahora_monitor.sh` — Tests de integración. Levanta un servidor HTTP mock (API + Ntfy + Kuma) y verifica transiciones de estado.
- `env.example` — Plantilla de configuración.
- `.env` — Configuración real (no en git).
- `.hayahora_last_state` — Fichero de estado con `true` o `false` (no en git).

## Lógica de detección

El bloqueo se determina por **proporción**: para cada ISP se calcula el % de IPs con `stateChanges[-1].state == true`. Si algún ISP supera `BLOCK_THRESHOLD_PCT` (default 50%), hay bloqueo. Las IPs sueltas residuales no disparan alertas.

## Observabilidad

- `UPTIME_KUMA_PUSH_URL` (opcional): se hace GET al finalizar con éxito incluso cuando no hay cambios de estado, para que Kuma reciba heartbeat en cada ejecución.
- API no disponible (error de curl/HTTP, respuesta no JSON o `.data` vacío): `api_unavailable()` solo registra el error y sale con 1, sin Ntfy ni heartbeat y sin tocar el estado. Kuma avisa si la caída se prolonga.
- `NTFY_URL` (obligatoria) + `NTFY_TOKEN` (opcional): reciben los cambios de estado y los fallos. En los demás fallos, `die()` y el trap `ERR` envían título + paso (`CURRENT_STEP`) + motivo/línea/comando. `CURRENT_STEP` se actualiza al inicio de cada sección para dar contexto.

## Tests

```bash
bash test_hayahora_monitor.sh
```

Los tests usan un servidor Python mock (requieren `python3`) y no necesitan credenciales reales.
