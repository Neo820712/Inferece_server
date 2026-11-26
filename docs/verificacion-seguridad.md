# Verificación de seguridad

Revisado sobre: 72f7f9a
Fecha: 2026-11-26

Alcance: servidor de inferencia local. Etiquetas que aplican: **T** (toda app), **A** (expone una API, solo en
127.0.0.1) e **I** (sirve un LLM). No aplican L, D, F, P, C, W, G ni X: sin cuentas, sin base de datos, sin archivos
servidos, sin cobros ni correos, no es pública, el modelo no ejecuta herramientas (las define y ejecuta cada cliente)
y no se despliega en servidores ni contenedores. Dos componentes: OVMS (`ovms/`, scripts de PowerShell que instalan,
lanzan y detienen OpenVINO Model Server 2026.4.1) y el servidor Flask anterior (`server.py`, puerto 8200).

| Control | Estado | Dónde o por qué |
|---|---|---|
| S021 | cubierto | Historial completo (`git log -p --all`) buscado por patrones de claves, tokens, `hf_`, `sk-`, `AKIA` y claves privadas: sin hallazgos. gitleaks no está instalado en esta PC. |
| S022 | no aplica | Sin cliente compilado. |
| S029 | cubierto | Descargas con `curl --connect-timeout 20 --max-time 1800` (`install.ps1`) y consultas de estado con `-TimeoutSec` (`common.ps1`). |
| S030 | no aplica | El repo no usa claves. |
| S051 | no aplica | Sin HTML. |
| S052 | no aplica | Sin CORS: solo clientes locales. |
| S055 | no aplica | El servidor no visita URL del usuario. |
| S056 | pendiente | `server.py` valida `messages`, `max_tokens` y `temperature` pero no rechaza campos extra. Tarea: esquema estricto si el servidor Flask sigue en uso (2026-12-26). |
| S057 | pendiente | `server.py:188` devuelve `detail` con el texto de la excepción en el 500 de transcripción. Tarea: llevarlo al log (2026-12-26). |
| S058 | pendiente | `uvx pip-audit==2.9.0 -r requirements.txt` (2026-11-26): flask 3.0.3 PYSEC-2026-2151 / CVE-2026-27205 (caché de sesión; `server.py` no usa sesiones; arreglo en 3.1.3) y pytest 8.3.4 PYSEC-2026-1845 (solo desarrollo; arreglo en 9.0.3). Tarea: subir ambas y correr `tests/` (2026-12-26). |
| S059 | cubierto | Dependencias conocidas de PyPI (openvino, openvino-genai, flask, numpy, huggingface-hub, pytest). |
| S068 | cubierto | Licencias Apache-2.0 (OpenVINO, OVMS), BSD-3 (Flask, numpy), MIT (pytest), Apache-2.0 (huggingface-hub). |
| S069 | no aplica | Sin recursos gráficos. |
| S076 | no aplica | Sin interfaz. |
| S078 | no aplica | Sin interfaz. |
| S086 | cubierto | Los scripts registran puertos, nombres de modelos y estados; ningún contenido de pedidos. |
| S088 | no aplica | Sin formularios. |
| S089 | no aplica | Sin formularios. |
| S095 | no aplica | Sin fechas guardadas. |
| S096 | no aplica | Sin interfaz. |
| S097 | cubierto | Sin rutas huérfanas en `ovms/`; el servidor Flask se conserva para los clientes que aún usan 8200. |
| S098 | no aplica | Sin interfaz. |
| S099 | no aplica | Herramienta interna. |
| S117 | cubierto | Los scripts arman comandos con valores propios (puertos, rutas de la instalación). Lo que llega de quien llama se valida antes de usarse: nombre de instancia `^[a-z0-9_-]{1,32}$` (`Use-Instancia`), dispositivo `ValidatePattern` (`modelo.ps1`), modelo `^OpenVINO/[A-Za-z0-9._-]{1,100}$` y `-int4-ov`, parsers `^[a-z0-9_]{1,32}$`, `plugin_config` objeto sin comillas simples (`Test-ValoresInstancia`, `common.ps1`). El relanzamiento desacoplado pasa el comando en `-EncodedCommand` (base64), sin interpolar texto en una línea de comandos. |
| S118 | no aplica | Sin plantillas con texto del usuario (las de grafos se llenan con rutas propias). |
| S119 | cubierto | Rutas de instancia construidas con `Join-Path` sobre `%LOCALAPPDATA%\InferenceServer` y un nombre validado; la carpeta del modelo sale del id validado. |
| S152 | cubierto | Cambio de modelo con estados explícitos y vuelta atrás: marca `run\cambio`, `instancia.json.anterior`, restauración en `run.ps1` si la marca quedó de un cambio cortado; probado con `.xml` dañado, primera vez, proceso matado en cada paso, dos cambios a la vez y detener durante descarga y carga (plan A3, 2026-11-26). |
| S155 | cubierto | Disco: `modelo.ps1` exige libre ≥ descarga + margen y sale con 2 si no alcanza. |
| S157 | cubierto | Falla cerrada: un `instancia.json` corrupto se aparta y se usa el de fábrica; un modelo que no carga vuelve al anterior. |
| S160 | cubierto | Candado por instancia (`FileShare.None`) en run, stop y modelo: ninguna operación queda a medias por otra simultánea. |
| S121 | no aplica | Sin XML. |
| S122 | cubierto | Solo JSON. |
| S123 | no aplica | Sin expresiones regulares sobre entrada ajena en el servidor. |
| S129 | no aplica | Sin comparación de nombres del usuario. |
| S130 | pendiente | `server.py` no fija `MAX_CONTENT_LENGTH`. Tarea (2026-12-26). OVMS fija su propio tope. |
| S141-S150 | no aplica | API sin usuarios ni objetos propios, escucha solo en 127.0.0.1 (`--rest_bind_address 127.0.0.1`, `app.run(host="127.0.0.1")`). |
| S161-S170 | no aplica | El servidor no arma prompts ni guarda datos: los arma cada cliente, que tiene su propia hoja. |
| S165 | pendiente | `server.py` no pone tope a `max_tokens` que manda el cliente. Tarea (2026-12-26). OVMS: cada cliente fija su tope. |
| S168 | cubierto | OVMS bajado con hash SHA-256 comprobado (`versions.json`, `install.ps1`); modelos de la organización OpenVINO en Hugging Face. |
| S171 | no aplica | El modelo no ejecuta herramientas. Lo más cercano: `stop.ps1` termina un proceso solo si es un powershell cuya línea de comandos corre `\modelo.ps1 -Instancia <esta>` (también relanzado con `-EncodedCommand`, que se decodifica para comprobarlo); rechaza los de otra instancia y cualquier otro proceso (prueba de 6 casos, 2026-11-26). También termina el `ovms.exe --pull` hijo de ese `modelo.ps1` (o de sus run/stop `-SinCandado`), y solo ese: con el cambio y su descarga trabados, deja 0 pulls vivos contra 1 huérfano antes del arreglo (2026-11-26). |
| S181 | cubierto | Versiones fijadas en `requirements.txt` (salvo `numpy>=1.26`) y `versions.json`. |
| S182 | pendiente | `requirements.txt` sin hashes y `numpy` sin versión exacta. Tarea (2026-12-26). |
| S183 | cubierto | Sin paquetes nuevos en este cambio. |
| S186 | cubierto | Sin `curl \| sh`; el zip de OVMS se verifica por hash antes de descomprimir. |
| S188 | cubierto | Dependencias directas con versión y licencia en esta hoja. |
| S189 | cubierto | OVMS 2026.4.1; los avisos publicados (CVE-2025-22892, CVE-2024-32048) son de versiones anteriores a 2024.4. |
| S190 | cubierto | Esta revisión, 2026-11-26. |

## Vulnerabilidades nuevas

- Herramientas: `uvx pip-audit==2.9.0 -r requirements.txt`, 2026-11-26: los dos hallazgos de S058.
- Búsqueda 2026-11-26 de avisos para OpenVINO Model Server y OpenVINO: CVE-2025-22892 (DoS, antes de 2024.4) y
  CVE-2024-32048 (antes de 2024.0), sin efecto en 2026.4.1. Hay entradas de 2026 (CVE-2026-1260, CVE-2026-27489) que
  nombran la imagen de OVMS de Red Hat OpenShift AI, sin descripción pública: se revisan en la próxima revisión.
- Flask: CVE-2026-27205 (S058).

## Pendiente fuera de los controles

- 19 commits ya publicados tienen como autor un correo corporativo en vez del `noreply` de GitHub. Corregirlo exige
  reescribir el historial publicado: decisión del dueño del repo.
