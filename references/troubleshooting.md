# TRUELOOP · Troubleshooting (Windows)

## Lo primero, siempre

```powershell
pwsh -File "$env:USERPROFILE\.claude-personal\skills\trueloop\scripts\preflight.ps1" -Project .
pwsh -File "$env:USERPROFILE\.claude-personal\skills\trueloop\scripts\selftest.ps1"
```

El selftest corre 47 pruebas y **no consume un solo token**. Si pasa, el problema
no está en TRUELOOP: está en el entorno o en el proyecto.

---

## Por qué TRUELOOP no usa el modo nativo de paneles

No es capricho, es una limitación real de la plataforma en Windows:

| Capacidad de Claude Code | Windows nativo | WSL2 / macOS |
|---|---|---|
| Agent Teams **in-process** | ✅ | ✅ |
| Agent Teams **paneles divididos** | ❌ requiere tmux o iTerm2 | ✅ |
| **Mensajería entre sesiones** | ❌ solo macOS/Linux/WSL2 | ✅ |
| Subagentes (`Task`) | ✅ | ✅ |
| Skills, hooks, `/loop`, `/goal` | ✅ | ✅ |

Por eso TRUELOOP construye sus propios paneles con Windows Terminal y coordina por
**filesystem** en vez de por mensajería. Efecto secundario feliz: el loop es
inspeccionable (todo son archivos que puedes abrir) y sobrevive a que se muera
cualquier agente.

---

## Problemas comunes

### No se abren los paneles

```powershell
Get-Command wt.exe
```

Sin Windows Terminal, TRUELOOP abre ventanas independientes automáticamente. Funciona
igual, se ve peor. Instálalo desde Microsoft Store si quieres la rejilla.

Si `wt` existe pero no pasa nada: revisa `.trueloop/launch/*.ps1` - son los lanzadores
generados. Córrelos a mano para ver el error real:

```powershell
pwsh -NoExit -File .\.trueloop\launch\builder.ps1
```

### "No se encontró el ejecutable 'claude'"

```powershell
Get-Command claude
$env:PATH -split ';' | Select-String claude
```

TRUELOOP busca en el PATH y en las rutas típicas de instalación. Si usas un instalador
raro, agrégalo al PATH.

### Los agentes arrancan con el perfil equivocado

Este es **el** problema si tienes perfiles separados (personal y trabajo). Cada panel
hereda `CLAUDE_CONFIG_DIR` del lanzador generado.

```powershell
Get-Content .\.trueloop\launch\builder.ps1 | Select-String CLAUDE_CONFIG_DIR
```

Si no aparece la línea, relanza pasando el perfil explícito:

```powershell
pwsh -File "<skill>\scripts\trueloop.ps1" -Project . -Objective "..." `
     -ConfigDir "$env:USERPROFILE\.claude-personal"
```

### La ejecución de scripts está bloqueada

Los lanzadores ya usan `-ExecutionPolicy Bypass`. Si aun así falla:

```powershell
Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
```

### El worker se queda en WAITING para siempre

El orquestador y el worker se comunican por archivos. Revisa:

```powershell
Get-ChildItem .\.trueloop\queue\    # ¿hay <rol>.task?
Get-ChildItem .\.trueloop\out\      # ¿hay <rol>.done?
Get-Content .\.trueloop\logs\<rol>-*.log -Tail 40
```

Si hay un `<rol>.task.claimed` colgado, el worker murió a media tarea. Bórralo y
el orquestador re-despachará en la siguiente iteración.

### El loop pausó y no reanudó

```powershell
Get-Content .\.trueloop\USAGE_STATE.json
```

- `parse_method: epoch|clock|relative` → la hora se **leyó** del mensaje. Confiable.
- `parse_method: default` → la hora **no se pudo leer**. Es un backoff calculado
  (20 min, luego 40, tope 60). Deliberadamente conservador: mejor esperar de más
  que martillar la API contra un límite.

Para reanudar a mano:

```powershell
pwsh -File "<skill>\scripts\trueloop.ps1" -Project . -Engine -Resume
```

Para que el resume sobreviva a cerrar la terminal o reiniciar la máquina:

```powershell
pwsh -File "<skill>\scripts\trueloop.ps1" -Project . -Objective "..." -Watchdog task
```

### El loop se detuvo en STALLED

Eso **no es una falla del sistema: es el sistema funcionando.** Dos rondas produjeron
el mismo hallazgo sin cambio en el árbol de git. Reintentar habría quemado presupuesto
sin generar información nueva.

Las tres salidas reales:

1. **Descomponer** la tarea atorada en piezas más chicas → edita `TASKS.md`
2. **Traer conocimiento** → `/trueloop-council` con `researcher`, o spawnear un especialista
3. **Decidir tú** → `/trueloop-say` con la respuesta que el loop no podía inferir

Escalar es un resultado válido. Iterar en círculos no.

### El loop se detuvo en BLOCKED

```powershell
Get-Content .\.trueloop\ISSUES.md
```

Ahí está la pregunta exacta que necesita respuesta humana. Contéstala con
`/trueloop-say` y el loop reanuda solo.

### El QA siempre da PASS a la primera

Sospecha. Casi siempre significa una de dos cosas:

- Los criterios de aceptación son demasiado laxos → revisa `SPEC.md`. Si dicen
  "funciona correctamente" en vez de traer un comando, ese es el problema.
- El QA está leyendo el código en vez de ejecutarlo → revisa `logs/qa-*.log`
  y busca si de verdad corrió comandos.

Un QA que nunca encuentra nada no está verificando.

### El repo quedó raro

```powershell
git branch -a                # tu rama del loop es trueloop/<slug>
git log --oneline -20
git stash list               # si el árbol estaba sucio al arrancar, está aquí
git reset --hard <last_known_good_commit>
```

TRUELOOP nunca commitea a `main`, nunca hace `push --force`, nunca borra ramas y
nunca reescribe historia previa. Si tu árbol estaba sucio al arrancar, hizo `stash`
con etiqueta `trueloop-preflight-<fecha>` y lo devolvió después.

### Se está gastando de más

```powershell
Get-Content .\.trueloop\STATE.json | ConvertFrom-Json | Select-Object -Expand usage
```

Palancas, de la más efectiva a la menos:

1. Bajar `max_iterations` en `.trueloop/config.json`
2. Pasar el `builder` a un modelo más barato (`models.builder: "sonnet"` o `"haiku"`)
3. Bajar `max_turns_per_call`
4. Bajar `budget_usd` - es un tope duro
5. Correr `/trueloop-council` con `cost-guardian`

Nunca subas los topes "nada más para ver si termina". Ese es el camino directo a
descubrir el gasto cuando ya pasó.

---

## Reinicio limpio

```powershell
Remove-Item .\.trueloop -Recurse -Force    # borra todo el estado del loop
git checkout <tu-rama-original>
git branch -D trueloop/<slug>              # opcional: borra la rama del loop
```

El código commiteado en la rama del loop **no se pierde** al borrar `.trueloop/`.
Lo único que se va es la memoria del loop.

---

## Desinstalar TRUELOOP

```powershell
pwsh -File "<skill>\scripts\install.ps1" -Uninstall
```

Quita los skills y los subagentes. **No toca** los `.trueloop/` de tus proyectos ni
los respaldos de `settings.json`.
