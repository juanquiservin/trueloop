# TRUELOOP · Estado durable

**El filesystem es la autoridad. El contexto del modelo es memoria de trabajo temporal.**

Todo lo que importa vive en `.trueloop/` dentro del proyecto. Un agente de reemplazo,
arrancado sin ningún contexto previo, tiene que poder leer estos archivos y continuar.

---

## Estructura

```
.trueloop/
├── config.json          Configuración del loop (caps, modelos, política)
├── PROJECT.md           Objetivo ORIGINAL del humano. Nunca se reescribe.
├── SPEC.md              Especificación del Planner (sí evoluciona, con registro)
├── STATE.json           Estado de máquina. La fuente de verdad del loop.
├── TASKS.md             Tareas con dependencias y dueño
├── DECISIONS.md         Bitácora de decisiones: qué, por qué, qué se descartó
├── ASSUMPTIONS.md       Supuestos explícitos, marcados validado/pendiente
├── QA.md                Hallazgos de QA por iteración, con evidencia
├── ISSUES.md            Problemas abiertos con severidad
├── LEARNINGS.md         Qué pasó · por qué · arreglo · prevención · lección
├── HANDOFF.md           Brief de arranque en frío. El archivo más importante.
├── RUN_LOG.md           Bitácora append-only de todo lo que ocurrió
├── USAGE_STATE.json     Estado del circuit breaker de límite de uso
├── FEEDBACK.md          ← Aquí cae lo que el humano dice con /trueloop-say
├── queue/               Tareas despachadas a cada rol (IPC de entrada)
│   └── <rol>.task
├── out/                 Resultados de cada rol (IPC de salida)
│   ├── <rol>.json
│   └── <rol>.done
├── sessions/            UUID de sesión por rol, para --resume
│   └── <rol>.sid
├── logs/                Salida cruda por rol e iteración
│   └── <rol>-<iter>.log
├── iterations/          Snapshot por iteración (evidencia, screenshots)
│   └── 001/
└── checkpoints/         Metadatos de checkpoints de git
```

### Qué se commitea y qué no

Se recomienda commitear: `PROJECT.md`, `SPEC.md`, `DECISIONS.md`, `ASSUMPTIONS.md`,
`LEARNINGS.md`, `config.json`. Son la memoria del proyecto y valen para el humano.

Se recomienda ignorar: `logs/`, `out/`, `queue/`, `sessions/`, `iterations/`.
Son máquina, no historia. El instalador escribe un `.trueloop/.gitignore` con eso.

---

## `STATE.json`

```jsonc
{
  "schema_version": 1,
  "project_id": "trueloop-a1b2c3d4",
  "project_name": "reservas-barberia",
  "objective": "Sistema de agendamiento para barbería con 6 barberos y horarios distintos",

  "loop_status": "LOOPING",       // INIT|LOOPING|PAUSED_USAGE|PAUSED_USER|BLOCKED|STALLED|FAILED|DONE
  "current_phase": "VERIFYING",   // PLANNING|BUILDING|VERIFYING|DIAGNOSING|ESCALATING|REPORTING
  "current_iteration": 7,
  "max_iterations": 12,

  "active_agents": [
    { "role": "planner", "mode": "pane", "model": "opus",   "status": "WAITING",
      "session_id": "550e8400-...", "current_task": null,        "last_result": "SPEC v3 · 23 criterios" },
    { "role": "builder", "mode": "pane", "model": "sonnet", "status": "WORKING",
      "session_id": "6ba7b810-...", "current_task": "T-014",     "last_result": "3 archivos, tests locales OK" },
    { "role": "qa",      "mode": "pane", "model": "opus",   "status": "TESTING",
      "session_id": "6ba7b811-...", "current_task": "verify:T-014","last_result": "FAIL AUTH-04" }
  ],

  "file_ownership": {
    "builder": ["src/**", "tests/**"],
    "planner": [".trueloop/SPEC.md", ".trueloop/TASKS.md"],
    "qa":      [".trueloop/QA.md", ".trueloop/ISSUES.md"]
  },

  "completed_tasks": ["T-001", "T-002", "T-013"],
  "pending_tasks":   ["T-015", "T-016"],
  "blocked_tasks":   [ { "id": "T-017", "reason": "falta credencial de Stripe" } ],

  "acceptance_criteria": [
    { "id": "AC-01", "text": "npm test sale 0",              "verify": "npm test",
      "status": "PASS", "evidence": "logs/qa-006.log:12" },
    { "id": "AUTH-04","text": "sesión expirada → /login",     "verify": "npx playwright test auth",
      "status": "FAIL", "evidence": "logs/qa-007.log:142" }
  ],

  "qa_status": "FAIL",
  "unresolved_issues": [
    { "id": "ISS-003", "severity": "ALTA", "text": "bypass de auth con token vencido" }
  ],

  "git": {
    "branch": "trueloop/reservas-barberia",
    "base_commit": "a1b2c3d",
    "last_known_good_commit": "e5f6a7b",
    "last_commit": "c9d0e1f",
    "dirty_on_start": false,
    "stash_ref": null
  },

  "stall": {
    "last_tree_hash": "8f3a...",
    "last_findings_hash": "b21c...",
    "unchanged_rounds": 1,
    "threshold": 2
  },

  "usage": {
    "budget_usd": 10,
    "spent_usd": 3.42,
    "pause_reason": null,          // "usage_limit" | "user" | null
    "resume_after": null           // ISO-8601 cuando está pausado por uso
  },

  "timestamps": {
    "created_at":  "2026-08-08T10:00:00-06:00",
    "started_at":  "2026-08-08T10:04:12-06:00",
    "updated_at":  "2026-08-08T13:22:41-06:00",
    "finished_at": null
  }
}
```

**Regla de escritura**: `STATE.json` se escribe de forma atómica
(archivo temporal + `Move-Item -Force`). Un `STATE.json` truncado a media escritura
mata la recuperación en frío, que es justo el escenario donde más lo necesitas.

---

## `USAGE_STATE.json`

```jsonc
{
  "status": "PAUSED_USAGE",            // OK | PAUSED_USAGE
  "detected_at": "2026-08-08T14:03:11-06:00",
  "raw_message": "Claude AI usage limit reached|1754683200",
  "parsed_reset_at": "2026-08-08T15:00:00-06:00",
  "parse_method": "epoch",             // epoch | clock | relative | default
  "buffer_minutes": 2,
  "resume_at": "2026-08-08T15:02:00-06:00",
  "consecutive_limit_hits": 1,
  "paused_role": "builder",
  "paused_task": "T-014",
  "watchdog": "inline"                 // inline | task | none
}
```

`parse_method` importa: si dice `default`, la hora de reset **se adivinó**.
Se reporta como tal en el panel en vez de fingir precisión.

---

## `HANDOFF.md` — el archivo que hace posible la recuperación

Se reescribe completo en cada iteración. Es corto a propósito.

```markdown
# HANDOFF · 2026-08-08 13:22

## Qué construimos
Sistema de agendamiento para una barbería con 6 barberos y horarios distintos.
Objetivo original en PROJECT.md. NO cambiar el alcance sin pasar por el humano.

## Dónde estamos
Iteración 7 de 12 · fase VERIFYING · QA en FAIL.
19 de 23 criterios de aceptación pasan.

## Lo último que se intentó
Builder implementó validación de expiración de sesión (T-014, 3 archivos).
QA lo tumbó: AUTH-04 sigue fallando — el middleware valida que el token exista
pero no que `expires_at` siga vigente.

## Qué sigue
1. Builder: validar `expires_at` en `src/middleware/auth.ts:34`, no solo la existencia
2. QA: re-verificar AUTH-04 y hacer regresión sobre AC-01..AC-06

## Qué NO volver a intentar
- Validar la expiración en el cliente. Ya se intentó en la iteración 5. Se elude
  trivialmente. Decisión registrada en DECISIONS.md#2026-08-08-auth.

## Último commit bueno
e5f6a7b · rama trueloop/reservas-barberia · tag trueloop-good-6
```

---

## Secuencia de recuperación en frío

```
1. LEER          PROJECT.md · STATE.json · HANDOFF.md · SPEC.md · TASKS.md · QA.md
2. VERIFICAR     git status · rama correcta · HEAD == last_commit
3. RECONCILIAR   si el repo no coincide con el estado, gana el repo; corregir STATE.json
4. IDENTIFICAR   LAST_KNOWN_GOOD_COMMIT
5. RECONSTRUIR   spawnear los roles que STATE.json lista como activos
6. REANUDAR      la primera tarea pendiente no bloqueada
```

Nunca asumas que una sesión previa se puede resumir. Los `session_id` son una comodidad
para conservar contexto; si `--resume` falla, se arranca sesión nueva alimentada con
`HANDOFF.md` y **el loop no se entera de la diferencia**. Ese es exactamente el punto.
