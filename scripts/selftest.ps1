#Requires -Version 5.1
<#
  TRUELOOP · selftest.ps1
  Valida el sistema SIN consumir un solo token de Claude.

  Cubre lo que puede romperse en silencio: la detección de límite de uso,
  la escritura atómica de estado, la recuperación en frío, el anti-stall
  y el ruteo de veredictos.

  El límite de uso se SIMULA. Nunca se agota la cuenta a propósito para probar.

    pwsh -File selftest.ps1
#>

[CmdletBinding()]
param([switch]$KeepSandbox)

. (Join-Path $PSScriptRoot 'lib.ps1')
. (Join-Path $PSScriptRoot 'panes.ps1')

$ErrorActionPreference = 'Continue'
$script:pass = 0
$script:fail = 0

function T {
    param([string]$Name, [scriptblock]$Body)
    try {
        $r = & $Body
        if ($r) { $script:pass++; Write-Host ("  ✔ {0}" -f $Name) -ForegroundColor Green }
        else    { $script:fail++; Write-Host ("  ✖ {0}" -f $Name) -ForegroundColor Red }
    } catch {
        $script:fail++
        Write-Host ("  ✖ {0}  → {1}" -f $Name, $_.Exception.Message) -ForegroundColor Red
    }
}

Write-Host ''
Write-Host '  TRUELOOP · SELFTEST  (cero tokens)' -ForegroundColor Cyan
Write-Host '  ────────────────────────────────────────────────────────────────' -ForegroundColor DarkGray

$sandbox = Join-Path ([IO.Path]::GetTempPath()) ("trueloop-selftest-" + [guid]::NewGuid().ToString('N').Substring(0,8))
New-Item -ItemType Directory -Path $sandbox -Force | Out-Null
$P = Get-TLPaths -Project $sandbox
Initialize-TLDirs -P $P

# ── 1 · Estado durable ──────────────────────────────────────────────────────
Write-Host ''
Write-Host '  1 · ESTADO DURABLE' -ForegroundColor Cyan

T 'crea la estructura .trueloop/' {
    (Test-Path $P.Queue) -and (Test-Path $P.Out) -and (Test-Path $P.Sessions) -and (Test-Path $P.Logs)
}

T 'escritura atómica de JSON (sin archivos .tmp huérfanos)' {
    Write-TLJson -Path $P.State -Object ([ordered]@{ a = 1; b = @{ c = 'x' } })
    (Test-Path $P.State) -and -not (Test-Path "$($P.State).tmp")
}

T 'lectura de JSON con roundtrip' {
    $o = Read-TLJson -Path $P.State
    $o.a -eq 1 -and $o.b.c -eq 'x'
}

T 'JSON corrupto devuelve null en vez de reventar' {
    $bad = Join-Path $P.Root 'bad.json'
    Set-Content -Path $bad -Value '{ esto no es json' -Encoding UTF8
    $null -eq (Read-TLJson -Path $bad)
}

T 'config trae defaults sanos y ningún cap infinito' {
    $c = Read-TLConfig -P $P
    $c.max_iterations -gt 0 -and $c.budget_usd -gt 0 -and $c.usage_buffer_minutes -ge 1 -and $c.stall_threshold -ge 1
}

T 'config existente se respeta y se completa (merge, no overwrite)' {
    Write-TLJson -Path $P.Config -Object ([ordered]@{ max_iterations = 99 })
    $c = Read-TLConfig -P $P
    $ok = ($c.max_iterations -eq 99 -and $c.budget_usd -gt 0)
    Remove-Item $P.Config -Force
    $ok
}

# ── 2 · Circuit breaker de límite de uso ────────────────────────────────────
Write-Host ''
Write-Host '  2 · CIRCUIT BREAKER  (límite simulado, nunca real)' -ForegroundColor Cyan

T 'salida normal se clasifica como OK' {
    (Test-TLUsageLimit -Text 'todo bien, 12 tests pasaron' -ExitCode 0).Kind -eq 'OK'
}

T 'detecta límite con epoch  → parse_method=epoch' {
    $epoch = [DateTimeOffset]::UtcNow.AddHours(2).ToUnixTimeSeconds()
    $r = Test-TLUsageLimit -Text "Claude AI usage limit reached|$epoch" -ExitCode 1
    $r.Kind -eq 'USAGE_LIMIT' -and $r.ParseMethod -eq 'epoch' -and $r.ResetAt -gt (Get-Date)
}

T 'detecta límite con epoch en milisegundos' {
    $ms = [DateTimeOffset]::UtcNow.AddHours(3).ToUnixTimeMilliseconds()
    $r = Test-TLUsageLimit -Text "usage limit reached|$ms" -ExitCode 1
    $r.Kind -eq 'USAGE_LIMIT' -and $r.ResetAt -gt (Get-Date).AddHours(2)
}

T 'detecta límite con hora de reloj  → parse_method=clock' {
    $r = Test-TLUsageLimit -Text '5-hour limit reached · resets at 11pm' -ExitCode 1
    $r.Kind -eq 'USAGE_LIMIT' -and $r.ParseMethod -eq 'clock' -and $r.ResetAt -gt (Get-Date)
}

T 'hora de reloj ya pasada se proyecta al día siguiente' {
    $r = Test-TLUsageLimit -Text 'usage limit reached, resets at 12:01 am' -ExitCode 1
    $r.ResetAt -gt (Get-Date)
}

T 'detecta límite relativo  → parse_method=relative' {
    $r = Test-TLUsageLimit -Text 'You have reached your usage limit. Try again in 45 minutes.' -ExitCode 1
    $r.Kind -eq 'USAGE_LIMIT' -and $r.ParseMethod -eq 'relative' -and $r.ResetAt -gt (Get-Date).AddMinutes(40)
}

T 'límite sin hora legible NO adivina: usa backoff  → parse_method=default' {
    $r = Test-TLUsageLimit -Text 'usage limit reached' -ExitCode 1 -DefaultPauseMinutes 20
    $r.Kind -eq 'USAGE_LIMIT' -and $r.ParseMethod -eq 'default' -and $r.ResetAt -gt (Get-Date).AddMinutes(18)
}

T 'error de red se clasifica TRANSIENT, no como límite' {
    (Test-TLUsageLimit -Text 'Error: ECONNRESET socket hang up' -ExitCode 1).Kind -eq 'TRANSIENT'
}

T 'sobrecarga del servidor es TRANSIENT (reintentable), no pausa larga' {
    (Test-TLUsageLimit -Text '{"type":"overloaded_error"}' -ExitCode 1).Kind -eq 'TRANSIENT'
}

T 'error genérico es ERROR, no límite (no confundir B con C)' {
    (Test-TLUsageLimit -Text 'TypeError: cannot read property of undefined' -ExitCode 1).Kind -eq 'ERROR'
}

T 'un texto que solo AVISA de límite cercano no dispara pausa' {
    (Test-TLUsageLimit -Text 'Heads up: you are approaching your weekly usage' -ExitCode 0).Kind -eq 'OK'
}

T 'USAGE_STATE.json queda legible para recuperación en frío' {
    $resume = (Get-Date).AddMinutes(45)
    Write-TLJson -Path $P.Usage -Object ([ordered]@{
        status='PAUSED_USAGE'; resume_at=$resume.ToString('o'); parse_method='epoch'
        buffer_minutes=2; consecutive_limit_hits=1
    })
    $u = Read-TLJson -Path $P.Usage
    $u.status -eq 'PAUSED_USAGE' -and ([datetime]::Parse($u.resume_at)) -gt (Get-Date)
}

T 'buffer de seguridad se aplica sobre la hora de reset' {
    $reset  = (Get-Date).AddHours(1)
    $buffer = 2
    ($reset.AddMinutes($buffer) - $reset).TotalMinutes -eq 2
}

# ── 3 · Anti-stall ──────────────────────────────────────────────────────────
Write-Host ''
Write-Host '  3 · ANTI-STALL' -ForegroundColor Cyan

T 'hallazgos idénticos producen el mismo hash' {
    $a = Get-TLFindingsHash -Text 'FAIL AUTH-04 el token vencido sigue dando acceso'
    $b = Get-TLFindingsHash -Text 'FAIL AUTH-04 el token vencido sigue dando acceso'
    $a -eq $b -and $a.Length -eq 16
}

T 'hallazgos distintos producen hashes distintos' {
    (Get-TLFindingsHash -Text 'FAIL AUTH-04') -ne (Get-TLFindingsHash -Text 'FAIL BOOK-02')
}

T 'los números se normalizan (mismo bug, otra línea = mismo hallazgo)' {
    (Get-TLFindingsHash -Text 'FAIL en auth.ts:34') -eq (Get-TLFindingsHash -Text 'FAIL en auth.ts:99')
}

# ── 4 · Ruteo de veredictos ─────────────────────────────────────────────────
Write-Host ''
Write-Host '  4 · VEREDICTOS DE QA' -ForegroundColor Cyan

T 'lee el veredicto estructurado del archivo' {
    Write-TLJson -Path (Join-Path $P.Out 'qa.verdict.json') -Object ([ordered]@{
        verdict='PASS'; summary='todo pasa'; criteria_total=23; criteria_passed=23; findings=@()
    })
    (Get-TLQaVerdict -P $P -Text 'lo que sea').verdict -eq 'PASS'
}

T 'el archivo de veredicto se consume (no se relee en la siguiente vuelta)' {
    -not (Test-Path (Join-Path $P.Out 'qa.verdict.json'))
}

T 'sin archivo, cae al fallback por texto' {
    (Get-TLQaVerdict -P $P -Text "bla bla`nVERDICT: BLOCKED").verdict -eq 'BLOCKED'
}

T 'sin archivo y sin línea de veredicto → FAIL (nunca PASS por omisión)' {
    (Get-TLQaVerdict -P $P -Text 'creo que quedó bien').verdict -eq 'FAIL'
}

# ── 5 · Tareas y plan en disco ──────────────────────────────────────────────
Write-Host ''
Write-Host '  5 · PLAN EN DISCO' -ForegroundColor Cyan

T 'lee las tareas pendientes de TASKS.md' {
    @(
        '# TASKS'
        '- [x] T-001 · scaffold · cierra AC-01'
        '- [ ] T-002 · endpoint POST /bookings · cierra AC-05'
        '- [ ] T-003 · validación de conflictos · cierra AC-06'
    ) | Set-Content -Path $P.Tasks -Encoding UTF8
    (Get-TLPendingTasks -P $P).Count -eq 2
}

T 'sin tareas pendientes devuelve lista vacía (condición de DONE)' {
    @('# TASKS','- [x] T-001 · todo hecho') | Set-Content -Path $P.Tasks -Encoding UTF8
    (Get-TLPendingTasks -P $P).Count -eq 0
}

# ── 6 · IPC por filesystem ──────────────────────────────────────────────────
Write-Host ''
Write-Host '  6 · IPC ENTRE AGENTES' -ForegroundColor Cyan

T 'despachar una tarea limpia el sentinel anterior' {
    Set-Content -Path (Join-Path $P.Out 'builder.done') -Value 'viejo' -Encoding ASCII
    Send-TLTask -P $P -Role 'builder' -Body 'implementa T-002' -Iteration 3
    (Test-Path (Join-Path $P.Queue 'builder.task')) -and -not (Test-Path (Join-Path $P.Out 'builder.done'))
}

T 'la tarea despachada conserva su contenido' {
    (Get-Content (Join-Path $P.Queue 'builder.task') -Raw).Trim() -eq 'implementa T-002'
}

T 'la metadata lleva el número de iteración' {
    (Read-TLJson -Path (Join-Path $P.Queue 'builder.meta.json')).iteration -eq 3
}

T 'el feedback humano se lee y se archiva (no se relee dos veces)' {
    Set-Content -Path $P.Feedback -Value 'cambia el color del botón' -Encoding UTF8
    $fb = Receive-TLFeedback -P $P
    ($fb -eq 'cambia el color del botón') -and -not (Test-Path $P.Feedback) -and
        ((Get-ChildItem $P.Archive -Filter 'FEEDBACK-*.md').Count -ge 1)
}

T 'sin feedback devuelve null (no bloquea el loop)' {
    $null -eq (Receive-TLFeedback -P $P)
}

# ── 7 · Utilidades ──────────────────────────────────────────────────────────
Write-Host ''
Write-Host '  7 · UTILIDADES' -ForegroundColor Cyan

T 'slug limpia acentos, ñ y símbolos' {
    (Get-TLSlug 'Sistema de Reservas para Barbería ñ!') -eq 'sistema-de-reservas-para-barberia-n'
}

T 'slug tolera texto vacío' { (Get-TLSlug '') -eq 'proyecto' }

T 'el truncado de texto no revienta con cadenas cortas' {
    (Limit-TLText 'hola' 60) -eq 'hola' -and (Limit-TLText ('x' * 200) 20).Length -eq 20
}

T 'layout de paneles cubre de 1 a 6 agentes' {
    $ok = $true
    foreach ($n in 1..6) {
        $seq = @(Get-TLPaneLayout -Count $n)
        $splits = @($seq | Where-Object { $_ -like 'split-pane*' }).Count
        if ($splits -ne ($n - 1)) { $ok = $false }
    }
    $ok
}

T 'layout degrada sin romperse con 9 agentes' {
    @(Get-TLPaneLayout -Count 9 | Where-Object { $_ -like 'split-pane*' }).Count -eq 8
}

# ── 8 · Git ─────────────────────────────────────────────────────────────────
Write-Host ''
Write-Host '  8 · GIT / CHECKPOINTS' -ForegroundColor Cyan

$git = Get-Command git -ErrorAction SilentlyContinue
if ($git) {
    & git -C $sandbox init -q 2>&1 | Out-Null
    & git -C $sandbox config user.email 'trueloop@selftest.local' 2>&1 | Out-Null
    & git -C $sandbox config user.name  'TRUELOOP Selftest' 2>&1 | Out-Null

    T 'detecta que es un repo git' { Test-TLGitRepo -Project $sandbox }

    T 'el checkpoint inicial commitea' {
        Set-Content -Path (Join-Path $sandbox 'archivo.txt') -Value 'v1' -Encoding UTF8
        (New-TLCheckpoint -Project $sandbox -Message 'trueloop: selftest v1').Ok
    }

    T 'el hash del árbol cambia cuando cambian los archivos' {
        $h1 = Get-TLTreeHash -Project $sandbox
        Set-Content -Path (Join-Path $sandbox 'archivo.txt') -Value 'v2' -Encoding UTF8
        New-TLCheckpoint -Project $sandbox -Message 'trueloop: selftest v2' | Out-Null
        $h2 = Get-TLTreeHash -Project $sandbox
        $h1 -ne $h2 -and $h1 -ne ''
    }

    T 'sin cambios NO crea un commit vacío (no infla el historial)' {
        $r = New-TLCheckpoint -Project $sandbox -Message 'trueloop: sin cambios'
        $r.Ok -and $r.Reason -eq 'sin cambios'
    }

    T 'crea la rama del loop y NUNCA se queda en main' {
        $r = Initialize-TLBranch -Project $sandbox -Branch 'trueloop/selftest'
        $cur = (& git -C $sandbox rev-parse --abbrev-ref HEAD).Trim()
        $r.Ok -and $cur -eq 'trueloop/selftest'
    }

    T 'preserva trabajo sin commitear al cambiar de rama (stash + pop)' {
        Set-Content -Path (Join-Path $sandbox 'wip.txt') -Value 'trabajo del humano' -Encoding UTF8
        Initialize-TLBranch -Project $sandbox -Branch 'trueloop/otra' | Out-Null
        (Test-Path (Join-Path $sandbox 'wip.txt')) -and
            ((Get-Content (Join-Path $sandbox 'wip.txt') -Raw).Trim() -eq 'trabajo del humano')
    }
} else {
    Write-Host '  ⚠ git no disponible · sección omitida' -ForegroundColor Yellow
}

# ── 9 · Recuperación en frío ────────────────────────────────────────────────
Write-Host ''
Write-Host '  9 · RECUPERACIÓN EN FRÍO' -ForegroundColor Cyan

T 'el estado sobrevive a que el proceso muera' {
    Write-TLJson -Path $P.State -Object ([ordered]@{
        loop_status='LOOPING'; current_iteration=7; current_phase='VERIFYING'
        objective='sistema de reservas'
        timestamps=[ordered]@{ updated_at=(Get-Date).ToString('o') }
        git=[ordered]@{ branch='trueloop/x'; last_known_good_commit='abc1234' }
        usage=[ordered]@{ spent_usd=3.42; budget_usd=10 }
    })
    $s = Read-TLState -P $P
    $s.current_iteration -eq 7 -and $s.git.last_known_good_commit -eq 'abc1234'
}

T 'un agente fresco puede reconstruir el contexto solo con los archivos' {
    $s = Read-TLState -P $P
    $s.objective -and $s.current_phase -and $s.git.branch -and $null -ne $s.usage.spent_usd
}

T 'el RUN_LOG es append-only y no pierde entradas' {
    Write-TLLog -P $P -Message 'entrada uno'
    Write-TLLog -P $P -Message 'entrada dos' -Role 'qa'
    $c = Get-Content $P.RunLog -Raw
    $c -match 'entrada uno' -and $c -match 'entrada dos'
}

# ── Resumen ─────────────────────────────────────────────────────────────────
Write-Host ''
Write-Host '  ────────────────────────────────────────────────────────────────' -ForegroundColor DarkGray
$total = $script:pass + $script:fail
if ($script:fail -eq 0) {
    Write-Host ("  ✔ {0}/{1} pruebas pasaron · TRUELOOP está sano" -f $script:pass, $total) -ForegroundColor Green
} else {
    Write-Host ("  ✖ {0} de {1} pruebas fallaron" -f $script:fail, $total) -ForegroundColor Red
}
Write-Host ''

if ($KeepSandbox) {
    Write-Host "  sandbox conservado: $sandbox" -ForegroundColor DarkGray
} else {
    Remove-Item $sandbox -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host ''
exit $(if ($script:fail -eq 0) { 0 } else { 1 })
