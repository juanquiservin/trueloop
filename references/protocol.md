# TRUELOOP · Protocolo del loop

El loop **no vive en el modelo**. Vive en `scripts/trueloop.ps1`.
Esa es la decisión de diseño más importante de todo el sistema:
un loop que depende de que un modelo se acuerde de seguir iterando no es un loop,
es una esperanza. Y sobre todo: un modelo no puede esperar tres horas a que se
resetee su propio límite de uso. Un proceso sí.

---

## 1. Máquina de estados

```
                    ┌──────────┐
                    │   INIT   │
                    └────┬─────┘
                         ▼
                  ┌─────────────┐
                  │  PLANNING   │  Planner escribe SPEC.md
                  └──────┬──────┘
                         ▼
      ┌──────────► ┌─────────────┐
      │            │  BUILDING   │  Builder implementa la tarea
      │            └──────┬──────┘
      │                   ▼
      │            ┌─────────────┐
      │            │ VERIFYING   │  QA (contexto independiente)
      │            └──────┬──────┘
      │                   │
      │      ┌────────────┼────────────┐
      │      ▼            ▼            ▼
      │    FAIL        BLOCKED        PASS
      │      │            │            │
      │      ▼            ▼            ▼
      │  ┌────────┐  ┌─────────┐  ┌────────────────┐
      └──┤DIAGNOSE│  │ESCALATE │  │ ¿quedan tareas?│
         └────────┘  └─────────┘  └───┬────────┬───┘
          (Planner)   (Orquestador)  sí        no
                                      │         ▼
                                      │      ┌──────┐
                                      └──────┤ DONE │
                                             └──────┘
```

### Estados de `STATE.json → loop_status`

| Estado | Significado | Quién lo saca de ahí |
|---|---|---|
| `INIT` | Estado creado, aún no arranca | El orquestador, automático |
| `LOOPING` | Corriendo normal | — |
| `PAUSED_USAGE` | Límite de cuenta alcanzado, esperando reset | El circuit breaker, automático |
| `PAUSED_USER` | El humano pidió pausa | El humano, con `/trueloop-resume` |
| `BLOCKED` | Falta una decisión o un permiso humano | El humano |
| `STALLED` | Iterando sin producir información nueva | El orquestador cambia de estrategia |
| `FAILED` | Error irrecuperable del entorno | El humano |
| `DONE` | DoD cumplido y verificado | — |

### Estados por agente

`PLANNING` · `WORKING` · `TESTING` · `WAITING` · `BLOCKED` · `FAILED` · `PASS` ·
`PAUSED_USAGE` · `DONE`

Cada panel muestra en su encabezado: **ROL · TAREA ACTUAL · ESTADO · ITERACIÓN ·
ÚLTIMO RESULTADO**. Ese encabezado es la interfaz: si el humano tiene que leer
los logs para saber qué pasa, el panel está mal hecho.

---

## 2. Una iteración, paso a paso

```
1.  ¿Hay feedback humano nuevo?     → leer FEEDBACK.md, integrarlo, archivarlo
2.  ¿Estamos pausados por uso?      → dormir hasta RESUME_AT (cero tokens)
3.  Elegir la siguiente tarea       → TASKS.md, respetando dependencias
4.  Despachar al BUILDER            → queue/builder.task
5.  Esperar resultado               → out/builder.json
6.  Checkpoint de git               → commit en la rama del loop
7.  Despachar al QA                 → contexto independiente, veredicto con schema
8.  Esperar veredicto               → out/qa.json
9.  Enrutar según veredicto         → PASS / FAIL / BLOCKED
10. Chequeo de stall                → ¿produjo información nueva?
11. Persistir todo                  → STATE.json · HANDOFF.md · RUN_LOG.md
12. Chequear caps                   → iteraciones · presupuesto · tiempo
13. Volver a 1, o terminar
```

### El punto 10 es el que salva el presupuesto

**Cada iteración fallida debe producir información nueva.**
Si el árbol de git no cambió *y* QA reportó exactamente el mismo hallazgo,
esa iteración no fue trabajo: fue una repetición cara.

Nunca re-ejecutes la misma instrucción fallida esperando otro resultado.

---

## 3. Ruteo de veredictos

### `PASS`
Marca la tarea completa. Commit con mensaje que referencia los criterios cerrados.
Actualiza `LAST_KNOWN_GOOD_COMMIT`. ¿Quedan tareas? Siguiente. ¿No? → evaluar DoD global.

### `FAIL`
Registra en `QA.md` con evidencia completa. **El Planner diagnostica antes de que el
Builder toque nada:**

| Causa | Acción | Quién |
|---|---|---|
| Bug de implementación | Corregir el código | Builder |
| Error de arquitectura | Rediseñar, actualizar `SPEC.md` | Planner |
| Requisito mal entendido | **Preguntar al humano.** No adivinar. | Orquestador |
| Test equivocado | Corregir el test y registrarlo en `DECISIONS.md` | Builder |
| Falta conocimiento | Spawnear `researcher` | Orquestador |
| Fuera de competencia | Spawnear el especialista que toque | Orquestador |

Un `FAIL` mal diagnosticado se convierte en tres iteraciones perdidas. Este paso
cuesta un minuto y ahorra veinte.

### `BLOCKED`
Se escala inmediatamente. Motivos legítimos: falta una decisión humana · se requiere
un permiso de alto impacto · falta una credencial · una dependencia externa está caída ·
el requisito es ambiguo de verdad.

El orquestador intenta desbloquear con lo que tiene; si no puede, deja
`loop_status = BLOCKED`, escribe exactamente qué necesita y **detiene el gasto**.
Un loop bloqueado que sigue consumiendo es el peor de los dos mundos.

---

## 4. Detección de stall

Se rastrea por iteración:

- hash del árbol de git (`git rev-parse HEAD^{tree}`)
- huella de los hallazgos de QA (criterio + severidad, normalizado)
- resultado de los tests
- conteo de archivos tocados
- si aparecieron regresiones

**Disparadores de `STALLED`:**

| Señal | Umbral |
|---|---|
| Mismo hallazgo de QA con el mismo árbol de git | 2 rondas |
| Cero archivos tocados por el Builder | 2 rondas |
| El mismo test falla igual | 3 rondas |
| Una regresión reaparece | 2 veces |
| Iteraciones totales | `max_iterations` (default 12) |

Cuando dispara, el orquestador **cambia de estrategia**, no reintenta:

1. Diagnostica por qué se detuvo el avance
2. Descompone la tarea atorada en piezas más chicas
3. Spawnea un especialista o un `researcher`
4. Revierte a `LAST_KNOWN_GOOD_COMMIT` si hubo regresión severa
5. Si nada aplica → `BLOCKED` y le pregunta al humano

Escalar es un resultado válido. Quemar presupuesto no.

---

## 5. Aislamiento de escritura

Dos agentes escribiendo el mismo archivo terminan en sobreescritura silenciosa,
que es peor que un conflicto: no avisa.

**Reglas**

- Cada agente tiene un conjunto de archivos declarado en `STATE.json → file_ownership`.
- El QA **nunca** escribe código de producto. Solo `QA.md` e `ISSUES.md`.
- El Planner **nunca** escribe código. Solo documentos de planeación.
- Si dos builders son necesarios en paralelo, van en **worktrees de git separados**
  (`git worktree add`), y se integran con merge explícito y verificación después.
- Ante duda: serializa. Un loop lento y correcto le gana a uno rápido y corrupto.

---

## 6. Git como sistema de checkpoints

```
main                    ← intacta, jamás se toca
 └─ trueloop/<slug>     ← rama del loop, aquí vive todo
     ├─ checkpoint inicial (antes de tocar nada)
     ├─ commit por tarea verificada
     └─ tag trueloop-good-<n> en cada PASS
```

**Prohibido siempre:** `push --force` · borrar ramas del usuario · reescribir historia
previa · commitear a `main` · `checkout` destructivo con cambios sin guardar.

`LAST_KNOWN_GOOD_COMMIT` se actualiza en cada `PASS`. Ante regresión severa,
`git reset --hard` **a ese commit** — nunca más atrás, nunca a algo del usuario.

Si el repo estaba sucio al arrancar, el orquestador hace `git stash` con mensaje
identificable y lo reporta. Nunca descarta trabajo del humano.

---

## 7. Modos de falla y su recuperación

| # | Falla | Detección | Recuperación |
|---|---|---|---|
| **A** | Límite de contexto | Compactación, respuestas degradadas | Persistir a disco → arrancar agente fresco desde `HANDOFF.md` |
| **B** | Límite de uso de la cuenta | Mensaje de límite en la salida | **Pausar a cero tokens** hasta reset + buffer |
| **C** | Error de API | Exit != 0, `is_error` | Backoff exponencial, 3 intentos, luego escalar |
| **D** | Red caída | Error de conexión | Esperar 60s, reintentar, sin consumir tokens |
| **E** | Agente muerto | Sin salida, proceso terminado | Reconstruir desde estado en disco |

Confundir **B** con **C** es el error clásico: se reintenta contra un límite de cuenta,
se agota el presupuesto en errores, y el loop muere sin haber avanzado nada.

### El caso B, en detalle

1. **Alto inmediato.** Cero reintentos.
2. Extraer la hora de reset del mensaje (epoch · "resets at 3pm" · "in 2 hours").
3. `RESUME_AT = reset + buffer` (default **2 min**, configurable).
4. Escribir `USAGE_STATE.json`, actualizar `HANDOFF.md`, checkpoint de git.
5. `loop_status = PAUSED_USAGE`, suspender workers.
6. **Dormir con cuenta regresiva visible.** Cero tokens durante toda la espera.
7. A la hora exacta: reconstruir equipo desde disco y continuar la tarea pendiente.

Si la hora de reset no se puede parsear, se usa el default configurado y se **duplica**
en cada fallo consecutivo hasta un tope de 60 min. Nunca se martillea la API.

---

## 8. Prevención del límite de contexto (caso A)

No esperes a quedarte sin contexto para persistir. Antes de compactar, y al menos
cada 3 iteraciones, se actualizan `STATE.json`, `HANDOFF.md`, `DECISIONS.md` y `RUN_LOG.md`.

`HANDOFF.md` es el examen de esto. Debe contestar, para alguien que llega sin
absolutamente ningún contexto previo:

- ¿Qué estamos construyendo y por qué?
- ¿Dónde estamos exactamente?
- ¿Qué se acaba de intentar y qué pasó?
- ¿Qué sigue, en concreto?
- ¿Qué NO hay que volver a intentar y por qué?
- ¿Cuál es el último commit bueno conocido?

Si un agente fresco no puede continuar leyendo ese archivo, el archivo está mal escrito.

---

## 9. Caps por default

| Cap | Default | Setting |
|---|---|---|
| Iteraciones | 12 | `max_iterations` |
| Presupuesto USD | 10 | `budget_usd` |
| Turnos por invocación | 40 | `max_turns_per_call` |
| Reloj de pared | 6 h | `max_wall_clock_hours` |
| Rondas de stall antes de escalar | 2 | `stall_threshold` |
| Buffer post-reset | 2 min | `usage_buffer_minutes` |
| Agentes concurrentes | 3 | `max_parallel_agents` |

Todos configurables en `.trueloop/config.json`. Ninguno es infinito por diseño:
un loop sin tope es un agujero en la cartera con una barra de progreso.

---

## 10. Definition of Done global

`DONE` requiere **todo** lo siguiente:

- [ ] Todas las tareas requeridas completas
- [ ] Todos los criterios de aceptación pasan, con evidencia
- [ ] Tests verdes
- [ ] QA independiente en `PASS`
- [ ] Cero blockers críticos abiertos
- [ ] Revisiones de especialistas requeridas en `PASS`
- [ ] Repo en estado coherente y commiteado
- [ ] `SPEC.md`, `DECISIONS.md`, `LEARNINGS.md`, `HANDOFF.md` actualizados
- [ ] El orquestador verificó alineación con el objetivo **original**

Ese último punto existe porque los loops largos derivan. Se cumplen todos los criterios
y se entrega algo que ya no es lo que se pidió. La comparación final es contra
`PROJECT.md`, no contra `SPEC.md`.

Si falta alguno: `LOOPING`, `BLOCKED`, `PAUSED_USAGE` o `STALLED`. Nunca "creo que ya".
