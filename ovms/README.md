# Servidor de inferencia con OpenVINO Model Server

Variante multi-modelo del servidor de inferencia, sobre OpenVINO Model Server (OVMS)
2026.4. Convive con el servidor Flask de la raiz del repo: no lo reemplaza ni lo modifica.

## Indice

- [Que sirve](#que-sirve)
- [Requisitos](#requisitos)
- [Instalacion](#instalacion)
- [Arranque y parada](#arranque-y-parada)
- [Como lo usan los clientes](#como-lo-usan-los-clientes)
- [Perfil alternativo](#perfil-alternativo)
- [Reglas de operacion](#reglas-de-operacion)
- [Mediciones](#mediciones)

## Que sirve

Dos procesos, ambos solo en `127.0.0.1`:

| Proceso | Puerto | Servable | Modelo | Dispositivo |
|---|---|---|---|---|
| `main` | 8300 | `llm` | `OpenVINO/gemma-4-E4B-it-int4-ov` | GPU |
| `main` | 8300 | `embed` | `OpenVINO/Qwen3-Embedding-0.6B-int8-ov` | CPU |
| `main` | 8300 | `embed-ingest` | `OpenVINO/Qwen3-Embedding-0.6B-int8-ov` | GPU |
| `stt` | 8310 | `whisper` | `OpenVINO/whisper-large-v3-turbo-fp16-ov` | NPU |

Whisper corre en un proceso propio: un fallo del driver de la NPU cierra el proceso que lo
aloja, y asi solo se interrumpe la transcripcion.

Un tercer proceso opcional, `tts` (puerto 8320, `kokoro` en CPU), genera voz sintetica. Se
levanta con `tts.ps1 -Start` y se detiene con `tts.ps1 -Stop`.

## Requisitos

- Windows 11 en una AI PC Intel con NPU y GPU integrada, drivers al dia.
- 32 GB de RAM. Los dos procesos ocupan cerca de 11 GB.
- Microsoft Visual C++ Redistributable.
- Unos 15 GB libres en disco.

Todo lo pesado se instala en `%LOCALAPPDATA%\InferenceServer\` (binarios, modelos, cache y
logs), fuera de la carpeta del repo.

## Instalacion

Doble clic en `install.bat`. Descarga OVMS (verifica su hash), baja los modelos, genera los
servables desde `graphs/` y hace un primer arranque que compila las caches. La de la NPU
tarda unos 4 minutos y se hace una sola vez.

La instalacion convive con las instancias en marcha: no las detiene ni les escribe nada (los servables de la por
defecto se actualizan al reiniciarla) y compila en sus propios puertos, 8390 y 8391. No compila el modelo de lenguaje
si hay cualquier `ovms.exe` vivo, ni la NPU si el equipo no la tiene o si otro `ovms.exe` vivo la usa: lo avisa y esa
cache se compila en el primer arranque. Compila para el dispositivo de la instancia por defecto (`GPU`, la integrada
en una workstation); una instancia en otra GPU compila la suya en su primer arranque.

Si la instalacion se corta (red, cierre), volver a ejecutarla la completa: un modelo cuenta como
bajado solo si cada `.xml` tiene su `.bin` y no quedo un `ovms --pull` a medias; OVMS retoma lo que
corto y lo que quedo a medias por otro medio se baja de nuevo.

Con los archivos ya descargados (sin red):

```cmd
install.bat -ModelsFrom D:\modelos -OvmsZip D:\ovms_windows_2026.4.1_python_on.zip
```

`-ModelsFrom` espera una carpeta con una subcarpeta por modelo (con o sin el prefijo
`OpenVINO\`).

## Arranque y parada

```cmd
run.bat            lanza los procesos que falten y espera a que carguen
run.bat -Detach    los lanza y vuelve enseguida
stop.bat           detiene todo
stop.bat -Name stt detiene un proceso
```

Cada proceso corre en su ventana con un supervisor que lo relanza si muere o si deja de
responder (ocho consultas seguidas a `/v1/config` sin respuesta, unos 3 minutos). Tras tres
caidas en un minuto deja de relanzar y lo avisa.

Comprobacion:

```cmd
uv run --no-project --with httpx==0.28.1 --python 3.12 smoke.py
```

### Instancia propia de una demo

Una demo que no quiere compartir modelo ni ciclo de vida con las otras usa su propia instancia:

```cmd
run.bat -Detach -Instancia nova -Puerto 8340    main en 8340, stt en 8341
stop.bat -Instancia nova -Puerto 8340           detiene solo esa instancia
```

La primera vez la arma desde `graphs/` en `%LOCALAPPDATA%\InferenceServer\instancias\<nombre>\` (configuracion,
grafos, `run/` y `logs/`). Comparte el binario, los modelos en disco y la cache de compilacion; en memoria, cada
instancia carga los suyos. `stop.bat` sin `-Instancia` detiene solo la instancia por defecto (8300 y 8310), y la de
una demo no toca la por defecto. Si ya corre otra instancia, `run.bat` lo avisa: comparten la GPU y la NPU.

Registro de puertos (cada instancia usa un par: main en el primero, stt en el siguiente):

| Puertos | Uso |
|---|---|
| 8300 / 8310 | instancia por defecto (8320 para `tts`) |
| 8340 / 8341 | instancia `nova` |
| 8390 / 8391 | compilacion inicial del instalador |
| 8510-8530 | Educacionhibrida |

### Modelo y dispositivos de una instancia

Los grafos de `graphs/` son plantillas. Cada instancia guarda sus valores en `instancia.json` (la por defecto, en
`%LOCALAPPDATA%\InferenceServer\instancia.json`):

| Campo | Que fija | Si falta |
|---|---|---|
| `llm` | modelo del grafo `llm` (`OpenVINO/<id>`, bajado en `models\OpenVINO`) | `OpenVINO/gemma-4-E4B-it-int4-ov` |
| `tool_parser`, `reasoning_parser` | parsers del grafo `llm`; `null` deja que OVMS los detecte | `null` |
| `plugin_config` | `plugin_config` del grafo `llm`; `{{CACHE}}` es la cache compartida | `CACHE_DIR` y `prompt_lookup: true` |
| `device` | dispositivo de `llm` y `embed-ingest` (`GPU`, `GPU.N`, `CPU`) | `GPU` |
| `device_oido` | dispositivo de Whisper en el perfil `gpu` | `GPU` |
| `perfil` | `npu` o `gpu` para `stt` | `npu` |

```cmd
run.bat -Detach -Instancia nova -Puerto 8340 -Dispositivo GPU.1 -DispositivoOido GPU.1 -Profile gpu
```

En una instancia con nombre, lo que se pasa a `run.bat` queda guardado en `instancia.json` y vale para los proximos
arranques; lo que no se pasa sale de ahi. En la instancia por defecto, que comparten varias demos, lo pasado vale solo
para ese arranque y no se guarda. `run.bat` imprime siempre lo efectivo, por ejemplo
`[ovms] Instancia nova: main en GPU, oido en NPU.` Con la instancia detenida,
`run.bat` regenera grafos y configuraciones y escribe solo los archivos que cambiaron, por un temporal que reemplaza
al original. Con la instancia en marcha no escribe nada (OVMS relee sus archivos cuando cambian): si se pidieron otros
dispositivos, avisa que el cambio se aplica al reiniciarla. Un `instancia.json` que no se puede leer o con un valor
invalido queda apartado como `instancia.json.corrupto`, con un aviso, y la instancia arranca con los valores de
fabrica.

Un dispositivo que no existe (por ejemplo `GPU.9`) no deja el servable en error: OVMS 2026.4.1 termina enseguida, sin
nada en su log, y el supervisor deja de relanzarlo tras tres caidas.

`run.bat`, `stop.bat` y los cambios de modelo toman el candado de la instancia (`run\instancia.lock`): con otra
operacion en curso salen con codigo 3 y "La instancia <nombre> esta ocupada por otra operacion". `-SinCandado` es
interno: lo usa el cambio de modelo, que ya tiene el candado.

### Cambio de modelo de lenguaje

```cmd
powershell -File modelo.ps1 -Instancia nova -Puerto 8340 -Modelo OpenVINO/Qwen3-8B-int4-ov -ToolParser hermes3 -ReasoningParser qwen3 -DescargaGB 4.9
```

Baja el modelo si falta (reanudable; `-DescargaGB` es obligatorio en ese caso y exige ese espacio mas 2 GB libres),
guarda el `instancia.json` anterior como `instancia.json.anterior`, reescribe el grafo `llm`, reinicia solo `main`
(`stt` sigue en marcha) y espera a que cargue. Solo modelos `OpenVINO/*-int4-ov` ya convertidos. `-PluginConfig <json>`
y `-Dispositivo GPU.N` cambian tambien esos valores; `-SoloBajar` solo baja. La salida va como `[modelo] bajando`,
`[modelo] cargando (N s)`, `[modelo] listo en N s`, `[modelo] error: <motivo>`, y la ultima linea es siempre
`[modelo] fin <codigo>`:

| Codigo | Significado |
|---|---|
| 0 | listo con el modelo nuevo |
| 1 | fallo y quedo el anterior |
| 2 | faltan datos o no hay disco |
| 3 | instancia ocupada |

Si el modelo no carga, vuelve al anterior y reinicia `main` con el. Deja de esperar antes del tope si OVMS marca el
servable con `FAILED_PRECONDITION` (un modelo que no se puede leer) o si el supervisor se rinde (un dispositivo
inexistente: `ovms.exe` termina sin error en su log). Si el proceso muere a mitad, queda la marca `run\cambio` y el
proximo `run.bat` de la instancia vuelve al anterior antes de lanzar. `stop.bat` durante un cambio le pide cancelar
(`run\cancelar`), espera hasta 60 s a que vuelva al anterior y despues detiene; durante la descarga, la corta (queda
reanudable), y durante la vuelta al anterior deja de esperar su carga. Si a los 60 s el cambio no solto la instancia,
`stop.bat` termina ese `modelo.ps1` (solo uno de la misma instancia) junto con la descarga que lanzo (`ovms.exe --pull`),
vuelve al anterior y detiene. Una descarga no empieza si ya hay otro `ovms.exe --pull` del mismo modelo en marcha: sale
con 1 y "Ya hay una descarga de <modelo> en curso".

`-Desacoplado` se relanza por WMI, fuera del arbol de procesos de quien lo llama (un lanzador que se cierra no lo
mata), con la instalacion como `-Raiz` (respeta un `LOCALAPPDATA` redirigido) y escribe su salida en
`instancias\<nombre>\logs\modelo.log`. La llamada toma antes el candado: con la instancia ocupada sale con 3 sin tocar el
registro de la operacion en curso; un error de los datos sale con 2 y queda en el registro (`[modelo] fin 2`). Si no,
vuelve cuando el proceso relanzado tomo el candado y empezo el registro (`[modelo] inicio (PID n)`), con su PID; el
relanzado espera hasta 5 s a que la llamada suelte el candado, y si termina sin tomarlo la llamada sale con su codigo. Un JSON en la linea de comandos de
PowerShell 5.1 pierde sus comillas: escapar como `'{\"CACHE_DIR\":\"{{CACHE}}\"}'`.

`versions.json` lleva `api`: la version de esta interfaz de scripts que exigen las demos (hoy 2).

## Como lo usan los clientes

API estilo OpenAI. El campo `model` es obligatorio: sin el, OVMS responde 412.

| Tarea | Ruta | `model` |
|---|---|---|
| Chat | `POST http://127.0.0.1:8300/v3/chat/completions` | `llm` |
| Embeddings | `POST http://127.0.0.1:8300/v3/embeddings` | `embed` o `embed-ingest` |
| Voz a texto | `POST http://127.0.0.1:8310/v3/audio/transcriptions` | `whisper` |
| Estado | `GET http://127.0.0.1:<puerto>/v1/config` | |

Los embeddings rechazan con 400 las entradas de mas de 512 tokens. Mientras un proceso
carga, `/v1/config` responde `{}`.

## Perfil alternativo

`run.bat -Profile gpu` sirve Whisper en la GPU en vez de la NPU, para equipos donde la NPU
no este disponible. Comparte la GPU con el modelo de lenguaje, asi que la latencia de
transcripcion no esta garantizada.

## Reglas de operacion

- Evitar dos procesos usando la NPU a la vez (una caida observada, sin medicion). Los scripts no arrancan si
  encuentran un `ovms.exe` ajeno a esta instalacion, y avisan si ya corre otra instancia de esta.
- Para detener, usar `stop.bat`: matar `ovms.exe` a mano hace que el supervisor lo relance.
- El servidor Flask del puerto 8200 puede seguir existiendo, pero si corre al mismo tiempo
  comparte la GPU. `run.bat` lo avisa.
- No ejecutar `setupvars` de OVMS en una consola donde corra otro Python: fija `PYTHONHOME`.
- Esta rama no se fusiona a `master` hasta que sirva tambien el modelo con herramientas que
  usan los clientes actuales de Flask y pase `smoke_tools.py` contra OVMS.

## Mediciones

Core Ultra 7 268V, Arc 140V, NPU, 32 GB, 2026-10-01.

| Que | Valor |
|---|---|
| Primer arranque de `stt` (compila la cache de NPU) | 223 s |
| Primer arranque de `main` | 41 s |
| Arranque de ambos con cache | 20 s |
| Recuperacion de `stt` tras matar el proceso | 6,8 s |
| Arranque de `stt` en el perfil GPU | 17 s |
| Memoria de `main` y `stt` | 8,2 GB y 2,6 GB |
| Coseno entre el embedding de CPU y el de GPU del mismo texto | 0,9996 |
| Cambio de Gemma 4 E4B a Qwen3-8B ya bajado, carga de `main` (2026-11-26) | 17 s |
| Vuelta al anterior tras un modelo que no carga o un dispositivo inexistente (2026-11-26) | 12-14 s |
