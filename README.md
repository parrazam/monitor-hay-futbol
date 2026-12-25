# monitor-hay-futbol

Monitor de bloqueos de LaLiga que consulta la API de [hayahora.futbol](https://hayahora.futbol) y notifica via [Ntfy](https://ntfy.sh) cuando el estado cambia (bloqueo activo / Internet libre).

## Cómo funciona

1. Consulta `https://hayahora.futbol/estado/data.json`
2. Para cada ISP, calcula el porcentaje de IPs bloqueadas
3. Si algún ISP supera el umbral (por defecto 50%), se considera bloqueo activo
4. Solo notifica cuando el estado **cambia** (de bloqueado a libre o viceversa)

Cuando LaLiga bloquea, >90% de las IPs se bloquean simultáneamente. Las IPs sueltas que quedan en `true` tras un partido son ruido residual que el umbral filtra.

## Requisitos

- `bash`, `curl`, `jq`
- Un topic de Ntfy, en [ntfy.sh](https://ntfy.sh) o en tu propio servidor

## Configuración

```bash
cp env.example .env
# Editar .env con la URL de tu topic de Ntfy (y NTFY_TOKEN si está protegido)
```

> **Si vienes de la versión con Mattermost:** define `NTFY_URL`, ahora obligatoria, y borra las variables `MATTERMOST_*` de tu `.env`; ya no se usan.

Variables requeridas:

| Variable | Descripción |
|---|---|
| `NTFY_URL` | URL del topic de Ntfy. Recibe los cambios de estado y los fallos del script. En ntfy.sh los topics son públicos: usa un nombre difícil de adivinar. |

Variables opcionales:

| Variable | Default | Descripción |
|---|---|---|
| `API_URL` | `https://hayahora.futbol/estado/data.json` | URL de la API |
| `CURL_TIMEOUT` | `15` | Timeout de curl en segundos |
| `BLOCK_THRESHOLD_PCT` | `50` | % mínimo de IPs bloqueadas en un ISP para considerar bloqueo real |
| `UPTIME_KUMA_PUSH_URL` | — | Si se define, se envía un GET como heartbeat al finalizar con éxito (tanto si hay cambios como si no). Entrecomilla el valor si la URL lleva `&`. |
| `NTFY_TOKEN` | — | Token de acceso de Ntfy, necesario si el topic está protegido. Debe tener permiso de escritura en él. |

## Qué pasa cuando algo falla

| Situación | Log | Ntfy | Heartbeat a Kuma |
|---|---|---|---|
| API no disponible (timeout, error HTTP, respuesta que no es JSON o sin entradas) | Sí | No | No |
| Formato inesperado del JSON o error del script | Sí | Sí | No |
| No se pudo enviar el cambio de estado a Ntfy | Sí | Se reintenta en la siguiente ejecución | No |

En todos los casos el script termina con código distinto de 0 y conserva el último estado guardado.

Si la API cae, es Uptime Kuma quien avisa al dejar de recibir heartbeats. Configura un intervalo holgado (p. ej. 15 minutos con un cron de 3) para que ignore los cortes breves. Sin Kuma, una caída de la API solo se ve en el log.

## Uso

```bash
# Ejecución manual
./hayahora_monitor.sh

# Con cron (cada 3 minutos)
*/3 * * * * /ruta/a/hayahora_monitor.sh >> /var/log/hayahora.log 2>&1
```

## Tests

Necesitan `python3`, además de los requisitos del script. No usan servicios ni credenciales reales.

```bash
bash test_hayahora_monitor.sh
```
