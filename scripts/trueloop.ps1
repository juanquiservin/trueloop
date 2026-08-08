#Requires -Version 5.1
<#
  TRUELOOP · trueloop.ps1
  El loop vive aquí, FUERA del modelo.

  Dos modos:
    (default)  Inicializa estado, genera lanzadores, abre paneles y sale.
    -Engine    Es el orquestador propiamente: corre el loop en su panel.

  Uso típico (lo lanza el skill /trueloop):
    pwsh -File trueloop.ps1 -Project C:\dev\myapp -Objective "..." -Roles planner,builder,qa
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Project,
    [string]$Objective       = '',
    [string[]]$Roles         = @('planner','builder','qa'),
    [int]$MaxIterations      = 0,
    [double]$BudgetUsd       = 0,
    [string]$Branch          = '',
    [string]$ConfigDir       = '',
    [ValidateSet('inline','task','none')][string]$Watchdog = 'inline',
    [switch]$Engine,
    [switch]$Resume,
    [switch]$NoPanes,
    [switch]$NoGit
)

. (Join-Path $PSScriptRoot 'lib.ps1')
. (Join-Path $PSScriptRoot 'panes.ps1')

$SkillDir = Split-Path $PSScriptRoot -Parent
$Project  = (Resolve-Path -LiteralPath $Project).Path
$P        = Get-TLPaths -Project $Project

# ════════════════════════════════════════════════════════════════════════════
#  Utilidades del orquestador
# ════════════════════════════════════════════════════════════════════════════

function New-TLState {
    param($P, [string]$Objective, [string[]]$Roles, $Config, $GitInfo)
    $name = Get-TLSlug $Objective
    $agents = @()
    foreach ($r in $Roles) {
        $model = 'sonnet'
        if ($Config.models.PSObject.Properties.Name -contains $r) { $model = $Config.models.$r }
        $agents += [ordered]@{
            role = $r; mode = 'pane'; model = $model; status = 'WAITING'
            session_id = $null; current_task = $null; last_result = $null
        }
    }
    [ordered]@{
        schema_version    = 1
        project_id        = "trueloop-$([guid]::NewGuid().ToString('N').Substring(0,8))"
        project_name      = $name
        objective         = $Objective
        loop_status       = 'INIT'
        current_phase     = 'PLANNING'
        current_iteration = 0
        max_iterations    = $Config.max_iterations
        active_agents     = $agents
        file_ownership    = [ordered]@{
            builder = @('src/**','tests/**','app/**','lib/**')
            planner = @('.trueloop/SPEC.md','.trueloop/TASKS.md','.trueloop/ASSUMPTIONS.md')
            qa      = @('.trueloop/QA.md','.trueloop/ISSUES.md')
        }
        completed_tasks   = @()
        pending_tasks     = @()
        blocked_tasks     = @()
        acceptance_criteria = @()
        qa_status         = 'UNKNOWN'
        unresolved_issues = @()
        git               = [ordered]@{
            branch                 = $GitInfo.Branch
            base_commit            = $GitInfo.Base
            last_known_good_commit = $GitInfo.Base
            last_commit            = $GitInfo.Base
            dirty_on_start         = [bool]$GitInfo.Stash
            stash_ref              = $GitInfo.Stash
        }
        stall             = [ordered]@{
            last_tree_hash = ''; last_findings_hash = ''; unchanged_rounds = 0
            threshold = $Config.stall_threshold
        }
        usage             = [ordered]@{
            budget_usd = $Config.budget_usd; spent_usd = 0.0
            pause_reason = $null; resume_after = $null
        }
        timestamps        = [ordered]@{
            created_at = (Get-Date).ToString('o'); started_at = $null
            updated_at = (Get-Date).ToString('o'); finished_at = $null
        }
    }
}

function Set-TLAgent {
    param($State, [string]$Role, [string]$Status, [string]$Task, [string]$LastResult)
    foreach ($a in $State.active_agents) {
        if ($a.role -eq $Role) {
            if ($Status)     { $a.status = $Status }
            if ($PSBoundParameters.ContainsKey('Task'))       { $a.current_task = $Task }
            if ($PSBoundParameters.ContainsKey('LastResult')) { $a.last_result = $LastResult }
        }
    }
}

function Write-TLHandoff {
    param($P, $State, [string]$NextSteps, [string]$LastAttempt, [string]$DoNotRetry)
    $lines = @(
        "# HANDOFF · $((Get-Date).ToString('yyyy-MM-dd HH:mm'))"
        ''
        '## Qué construimos'
        $State.objective
        'Objetivo original completo en PROJECT.md. No cambiar el alcance sin pasar por el humano.'
        ''
        '## Dónde estamos'
        ("Iteración {0} de {1} · fase {2} · loop {3} · QA {4}" -f `
            $State.current_iteration, $State.max_iterations, $State.current_phase, $State.loop_status, $State.qa_status)
        ("Gasto acumulado: `${0:N2} de `${1:N2}" -f $State.usage.spent_usd, $State.usage.budget_usd)
        ''
        '## Lo último que se intentó'
        $(if ($LastAttempt) { $LastAttempt } else { '(sin registro)' })
        ''
        '## Qué sigue'
        $(if ($NextSteps) { $NextSteps } else { '(pendiente de determinar)' })
        ''
        '## Qué NO volver a intentar'
        $(if ($DoNotRetry) { $DoNotRetry } else { '(nada registrado todavía)' })
        ''
        '## Último commit bueno'
        ("{0} · rama {1}" -f $State.git.last_known_good_commit, $State.git.branch)
    )
    Set-Content -Path $P.Handoff -Value $lines -Encoding UTF8
}

function Invoke-TLPause {
    <# Circuit breaker: pausa a cero tokens hasta el reset + buffer. #>
    param($P, $State, $Config, $Result)

    $resetAt = if ($Result.reset_at) { [datetime]::Parse($Result.reset_at) } else { (Get-Date).AddMinutes($Config.default_pause_minutes) }
    $hits    = 1
    $prev    = Read-TLJson -Path $P.Usage
    if ($prev -and $prev.consecutive_limit_hits) { $hits = [int]$prev.consecutive_limit_hits + 1 }

    if ($Result.parse_method -eq 'default') {
        $mins = [Math]::Min($Config.default_pause_minutes * [Math]::Pow(2, $hits - 1), $Config.max_pause_minutes)
        $resetAt = (Get-Date).AddMinutes($mins)
    }
    $resumeAt = $resetAt.AddMinutes($Config.usage_buffer_minutes)

    Write-TLJson -Path $P.Usage -Object ([ordered]@{
        status                 = 'PAUSED_USAGE'
        detected_at            = (Get-Date).ToString('o')
        raw_message            = $Result.limit_raw
        parsed_reset_at        = $resetAt.ToString('o')
        parse_method           = $Result.parse_method
        buffer_minutes         = $Config.usage_buffer_minutes
        resume_at              = $resumeAt.ToString('o')
        consecutive_limit_hits = $hits
        paused_role            = $Result.role
        watchdog               = $Config.watchdog
    })

    $State.loop_status         = 'PAUSED_USAGE'
    $State.usage.pause_reason  = 'usage_limit'
    $State.usage.resume_after  = $resumeAt.ToString('o')
    Write-TLState -P $P -State $State
    Write-TLLog  -P $P -Message ("límite de uso ({0}) · reanuda {1}" -f $Result.parse_method, $resumeAt.ToString('HH:mm:ss'))

    New-TLCheckpoint -Project $P.Project -Message "trueloop: checkpoint antes de pausa por límite de uso" | Out-Null

    Write-TLSay '════════ CIRCUIT BREAKER ════════' 'orchestrator' 'warn'
    Write-TLSay "límite de uso alcanzado en el rol '$($Result.role)'" 'orchestrator' 'warn'
    if ($Result.parse_method -eq 'default') {
        Write-TLSay "no se pudo leer la hora de reset. Espera calculada (backoff #$hits), no leída." 'orchestrator' 'warn'
    } else {
        Write-TLSay "reset detectado por '$($Result.parse_method)': $($resetAt.ToString('HH:mm:ss'))" 'orchestrator' 'warn'
    }
    Write-TLSay "buffer de seguridad: $($Config.usage_buffer_minutes) min → reanuda $($resumeAt.ToString('HH:mm:ss'))" 'orchestrator' 'warn'

    if ($Config.watchdog -eq 'task') { Register-TLWatchdogTask -P $P -ResumeAt $resumeAt }

    Wait-TLUntil -Until $resumeAt -Reason "límite de uso de la cuenta" -Role 'orchestrator'

    $State.loop_status        = 'LOOPING'
    $State.usage.pause_reason = $null
    $State.usage.resume_after = $null
    Write-TLState -P $P -State $State
    Write-TLJson -Path $P.Usage -Object ([ordered]@{ status='OK'; resumed_at=(Get-Date).ToString('o'); consecutive_limit_hits=$hits })
    Write-TLLog -P $P -Message 'reanudado tras pausa por límite de uso'
}

function Register-TLWatchdogTask {
    <# Belt & suspenders: sobrevive a que se cierre la terminal o se reinicie la máquina. #>
    param($P, [datetime]$ResumeAt)
    try {
        $shell  = Get-TLShell
        $script = Join-Path $PSScriptRoot 'watchdog.ps1'
        $clean  = ($P.Project -replace '[^A-Za-z0-9]', '')
        if ($clean.Length -gt 16) { $clean = $clean.Substring($clean.Length - 16) }
        $name   = "TRUELOOP-resume-$clean"
        $action  = New-ScheduledTaskAction -Execute $shell `
                    -Argument ('-NoLogo -ExecutionPolicy Bypass -File "{0}" -Project "{1}"' -f $script, $P.Project)
        $trigger = New-ScheduledTaskTrigger -Once -At $ResumeAt
        Register-ScheduledTask -TaskName $name -Action $action -Trigger $trigger -Force -ErrorAction Stop | Out-Null
        Write-TLSay "watchdog registrado en el Programador de tareas: $name" 'orchestrator' 'dim'
    } catch {
        Write-TLSay "no se pudo registrar el watchdog externo ($($_.Exception.Message)). La pausa inline sigue activa." 'orchestrator' 'warn'
    }
}

# ════════════════════════════════════════════════════════════════════════════
#  Construcción de prompts por rol
# ════════════════════════════════════════════════════════════════════════════

function Get-TLContextBlock {
    param($P, $State, [string[]]$Include = @('PROJECT','SPEC','TASKS','QA','HANDOFF'))
    $b = New-Object System.Text.StringBuilder
    [void]$b.AppendLine('## Estado del proyecto (archivos en .trueloop/)')
    [void]$b.AppendLine("- objetivo: $($State.objective)")
    [void]$b.AppendLine("- iteración: $($State.current_iteration) de $($State.max_iterations)")
    [void]$b.AppendLine("- fase: $($State.current_phase) · QA: $($State.qa_status)")
    [void]$b.AppendLine("- rama git: $($State.git.branch) · último bueno: $($State.git.last_known_good_commit)")
    [void]$b.AppendLine('')
    [void]$b.AppendLine('Lee estos archivos antes de actuar (rutas relativas al proyecto):')
    foreach ($f in $Include) {
        switch ($f) {
            'PROJECT' { [void]$b.AppendLine('- `.trueloop/PROJECT.md` - objetivo original, no negociable') }
            'SPEC'    { [void]$b.AppendLine('- `.trueloop/SPEC.md` - especificación y criterios de aceptación') }
            'TASKS'   { [void]$b.AppendLine('- `.trueloop/TASKS.md` - tareas y dependencias') }
            'QA'      { [void]$b.AppendLine('- `.trueloop/QA.md` - hallazgos abiertos de QA') }
            'HANDOFF' { [void]$b.AppendLine('- `.trueloop/HANDOFF.md` - dónde quedamos y qué NO reintentar') }
        }
    }
    return $b.ToString()
}

function New-TLFeedbackBlock {
    param([string]$Feedback)
    if (-not $Feedback) { return '' }
    $b = New-Object System.Text.StringBuilder
    [void]$b.AppendLine('## Feedback del humano - tiene prioridad sobre cualquier conclusión previa')
    [void]$b.AppendLine('')
    [void]$b.AppendLine($Feedback)
    [void]$b.AppendLine('')
    return $b.ToString()
}

function New-TLPlannerPrompt {
    param($P, $State, [string]$Feedback, [string]$FailContext)

    $ctx = Get-TLContextBlock -P $P -State $State -Include @('PROJECT','SPEC','TASKS','QA','HANDOFF')
    $b   = New-Object System.Text.StringBuilder

    [void]$b.AppendLine($ctx)
    [void]$b.AppendLine('## Tu tarea en esta iteración')
    [void]$b.AppendLine('')

    if ($FailContext) {
        [void]$b.AppendLine('QA reportó FAIL. **Antes de que nadie toque código**, diagnostica la causa:')
        [void]$b.AppendLine('')
        [void]$b.AppendLine($FailContext)
        [void]$b.AppendLine('')
        [void]$b.AppendLine('Clasifica en exactamente UNA de estas causas:')
        [void]$b.AppendLine('bug de implementación · error de arquitectura · requisito mal entendido ·')
        [void]$b.AppendLine('test equivocado · falta conocimiento · fuera de competencia.')
        [void]$b.AppendLine('')
        [void]$b.AppendLine('Luego:')
        [void]$b.AppendLine('1. Escribe el diagnóstico en `.trueloop/DECISIONS.md` (append, con fecha).')
        [void]$b.AppendLine('2. Actualiza `.trueloop/SPEC.md` si la causa fue de diseño o de requisito.')
        [void]$b.AppendLine('3. Reescribe `.trueloop/TASKS.md` con la corrección concreta como siguiente tarea.')
        [void]$b.AppendLine('4. Si la causa es "requisito mal entendido", NO adivines: escribe la pregunta')
        [void]$b.AppendLine('   exacta para el humano en `.trueloop/ISSUES.md` y responde BLOCKED.')
    } else {
        [void]$b.AppendLine('Produce la especificación completa ANTES de que exista una línea de código.')
        [void]$b.AppendLine('')
        [void]$b.AppendLine('Escribe `.trueloop/SPEC.md` con: Objetivo · Alcance · No-alcance · Arquitectura ·')
        [void]$b.AppendLine('Requisitos funcionales · Requisitos no funcionales · Restricciones ·')
        [void]$b.AppendLine('Criterios de aceptación numerados y OBJETIVOS · Plan de verificación con el')
        [void]$b.AppendLine('comando exacto por criterio · Definition of Done.')
        [void]$b.AppendLine('')
        [void]$b.AppendLine('Escribe `.trueloop/TASKS.md` con tareas ordenadas usando casillas de verificación')
        [void]$b.AppendLine('(`- [ ] T-001 · descripción · cierra AC-0X · depende de: ...`). El orquestador las')
        [void]$b.AppendLine('lee literalmente para saber si queda trabajo pendiente.')
        [void]$b.AppendLine('')
        [void]$b.AppendLine('Escribe `.trueloop/ASSUMPTIONS.md` con todo lo que estés asumiendo sin que nadie')
        [void]$b.AppendLine('te lo haya dicho, marcado como PENDIENTE o VALIDADO.')
        [void]$b.AppendLine('')
        [void]$b.AppendLine('Apunta a 12-25 criterios de aceptación. Cada uno DEBE tener comando verificable.')
        [void]$b.AppendLine('Prohibido "se ve bien" o "hasta estar satisfecho".')
    }

    [void]$b.AppendLine('')
    [void]$b.Append((New-TLFeedbackBlock -Feedback $Feedback))
    [void]$b.AppendLine('## Reglas')
    [void]$b.AppendLine('- NO escribas código de producto. Solo documentos de planeación en `.trueloop/`.')
    [void]$b.AppendLine('- Termina con un resumen de 3 líneas: qué escribiste, qué cambió y qué sigue.')

    return $b.ToString()
}

function New-TLBuilderPrompt {
    param($P, $State, [string]$Feedback, [string]$QaFindings)

    $ctx = Get-TLContextBlock -P $P -State $State -Include @('SPEC','TASKS','QA','HANDOFF')
    $b   = New-Object System.Text.StringBuilder

    [void]$b.AppendLine($ctx)
    [void]$b.AppendLine('## Tu tarea en esta iteración')
    [void]$b.AppendLine('')
    [void]$b.AppendLine('Implementa la siguiente tarea pendiente de `.trueloop/TASKS.md` respetando sus')
    [void]$b.AppendLine('dependencias. Trabaja SOLO dentro de tus archivos: código y tests.')
    [void]$b.AppendLine('')

    if ($QaFindings) {
        [void]$b.AppendLine('### Hallazgos abiertos de QA que debes cerrar')
        [void]$b.AppendLine('')
        [void]$b.AppendLine($QaFindings)
        [void]$b.AppendLine('')
        [void]$b.AppendLine('Corrige la CAUSA, no el síntoma. Si el hallazgo revela un problema de diseño')
        [void]$b.AppendLine('y no de implementación, dilo en tu reporte en vez de parchar.')
        [void]$b.AppendLine('')
    }

    [void]$b.Append((New-TLFeedbackBlock -Feedback $Feedback))
    [void]$b.AppendLine('## Reglas')
    [void]$b.AppendLine('- Corre tus propias pruebas antes de entregar. Entrega evidencia, no confianza.')
    [void]$b.AppendLine('- No cambies un test para que pase. Si el test está mal, dilo explícitamente.')
    [void]$b.AppendLine('- No amplíes el alcance. Si hace falta algo, anótalo en `.trueloop/ISSUES.md`.')
    [void]$b.AppendLine('- No toques `.trueloop/QA.md`, `.trueloop/SPEC.md` ni `.trueloop/TASKS.md`.')
    [void]$b.AppendLine('- Ante una acción destructiva o irreversible: detente y repórtalo.')
    [void]$b.AppendLine('')
    [void]$b.AppendLine('## Formato de entrega, obligatorio al final de tu respuesta')
    [void]$b.AppendLine('')
    [void]$b.AppendLine('    ARCHIVOS: <lista>')
    [void]$b.AppendLine('    COMANDOS: <los que corriste>')
    [void]$b.AppendLine('    RESULTADO: <qué salió, literal>')
    [void]$b.AppendLine('    CRITERIOS QUE CIERRA: <IDs>')
    [void]$b.AppendLine('    PENDIENTE: <lo que quedó fuera y por qué>')

    return $b.ToString()
}

function New-TLQaPrompt {
    param($P, $State)

    # QA lee SPEC y TASKS y nada mas. HANDOFF.md queda fuera a proposito: contiene
    # "lo ultimo que se intento" - el reporte del Builder - y ese es exactamente el
    # razonamiento que el verificador no debe heredar.
    $ctx = Get-TLContextBlock -P $P -State $State -Include @('SPEC','TASKS')
    $b   = New-Object System.Text.StringBuilder

    [void]$b.AppendLine($ctx)
    [void]$b.AppendLine('## Tu tarea')
    [void]$b.AppendLine('')
    [void]$b.AppendLine('Eres el verificador independiente. Arrancas con contexto fresco a propósito:')
    [void]$b.AppendLine('no conoces el razonamiento del Builder y no te importa. Tu trabajo no es estar')
    [void]$b.AppendLine('de acuerdo, es intentar demostrar que la implementación está mal.')
    [void]$b.AppendLine('')
    [void]$b.AppendLine('1. Lee `.trueloop/SPEC.md` y toma TODOS los criterios de aceptación.')
    [void]$b.AppendLine('2. EJECUTA el plan de verificación de cada uno. Ejecutar, no leer.')
    [void]$b.AppendLine('3. Ataca casos borde, estados de error, entradas inesperadas y concurrencia.')
    [void]$b.AppendLine('4. Busca regresiones en lo que ya pasaba antes.')
    [void]$b.AppendLine('5. Si aplica, verifica visualmente y usa navegador o herramientas reales.')
    [void]$b.AppendLine('')
    [void]$b.AppendLine('## Entrega obligatoria')
    [void]$b.AppendLine('')
    [void]$b.AppendLine('a) Escribe `.trueloop/out/qa.verdict.json` con exactamente esta forma:')
    [void]$b.AppendLine('')
    [void]$b.AppendLine('    {')
    [void]$b.AppendLine('      "verdict": "PASS",')
    [void]$b.AppendLine('      "summary": "una frase",')
    [void]$b.AppendLine('      "criteria_total": 23,')
    [void]$b.AppendLine('      "criteria_passed": 19,')
    [void]$b.AppendLine('      "findings": [')
    [void]$b.AppendLine('        { "id": "AUTH-04", "severity": "ALTA", "expected": "...",')
    [void]$b.AppendLine('          "observed": "...", "repro": "...", "evidence": "...", "fix": "..." }')
    [void]$b.AppendLine('      ]')
    [void]$b.AppendLine('    }')
    [void]$b.AppendLine('')
    [void]$b.AppendLine('   `verdict` es exactamente uno de: PASS · FAIL · BLOCKED.')
    [void]$b.AppendLine('')
    [void]$b.AppendLine('b) Anexa los hallazgos a `.trueloop/QA.md` con fecha e iteración.')
    [void]$b.AppendLine('')
    [void]$b.AppendLine('c) Termina tu respuesta con la línea exacta: VERDICT: PASS   (o FAIL, o BLOCKED)')
    [void]$b.AppendLine('')
    [void]$b.AppendLine('## Reglas duras')
    [void]$b.AppendLine('- PASS solo si el 100% de los criterios fue EJECUTADO y pasó. Nada menos es PASS.')
    [void]$b.AppendLine('- Un FAIL sin reproducción accionable no es un FAIL, es una opinión.')
    [void]$b.AppendLine('- "No pude probarlo" es BLOCKED, jamás PASS.')
    [void]$b.AppendLine('- No escribas código de producto. Solo QA.md, ISSUES.md y el veredicto.')
    [void]$b.AppendLine('- No leas `.trueloop/HANDOFF.md` ni los logs del Builder. Contienen su narrativa')
    [void]$b.AppendLine('  y heredarla te contagia sus puntos ciegos. Verificas SPEC contra repo, nada más.')

    return $b.ToString()
}

# ════════════════════════════════════════════════════════════════════════════
#  MODO LANZADOR
# ════════════════════════════════════════════════════════════════════════════

if (-not $Engine) {

    Write-Host ''
    Write-Host '  ████████╗██████╗ ██╗   ██╗███████╗██╗      ██████╗  ██████╗ ██████╗ ' -ForegroundColor Cyan
    Write-Host '     ██║   ██╔══██╗██║   ██║██╔════╝██║     ██║   ██║██║   ██║██╔══██╗' -ForegroundColor Cyan
    Write-Host '     ██║   ██████╔╝██║   ██║█████╗  ██║     ██║   ██║██║   ██║██████╔╝' -ForegroundColor Cyan
    Write-Host '     ██║   ██╔══██╗██║   ██║██╔══╝  ██║     ██║   ██║██║   ██║██╔═══╝ ' -ForegroundColor Cyan
    Write-Host '     ██║   ██║  ██║╚██████╔╝███████╗███████╗╚██████╔╝╚██████╔╝██║     ' -ForegroundColor Cyan
    Write-Host ''

    Initialize-TLDirs -P $P
    $cfg = Read-TLConfig -P $P

    if ($MaxIterations -gt 0) { $cfg.max_iterations = $MaxIterations }
    if ($BudgetUsd -gt 0)     { $cfg.budget_usd     = $BudgetUsd }
    if ($Watchdog)            { $cfg.watchdog       = $Watchdog }
    Write-TLJson -Path $P.Config -Object $cfg

    $existing = Read-TLState -P $P
    if ($existing -and -not $Resume) {
        Write-TLSay "Ya existe .trueloop/STATE.json (estado: $($existing.loop_status))." 'orchestrator' 'warn'
        Write-TLSay "Usa -Resume para continuar, o borra .trueloop/ para empezar de cero." 'orchestrator' 'warn'
        exit 2
    }

    if (-not $existing) {
        if (-not $Objective) { throw 'Falta -Objective para inicializar un proyecto nuevo.' }

        $gitInfo = [pscustomobject]@{ Branch='(sin git)'; Base='-'; Stash=$null }
        if (-not $NoGit) {
            if (-not $Branch) { $Branch = "trueloop/$(Get-TLSlug $Objective)" }
            $gitInfo = Initialize-TLBranch -Project $Project -Branch $Branch
            if (-not $gitInfo.Ok) { Write-TLSay "git: $($gitInfo.Reason) - se continúa sin checkpoints" 'orchestrator' 'warn' }
        }

        $state = New-TLState -P $P -Objective $Objective -Roles $Roles -Config $cfg -GitInfo $gitInfo
        Write-TLState -P $P -State $state

        if (-not (Test-Path $P.ProjectDoc)) {
            @(
                "# PROJECT · $($state.project_name)"
                ''
                '> Este archivo es el objetivo ORIGINAL del humano. No se reescribe nunca.'
                '> Al cerrar el loop, el resultado se compara contra ESTE archivo, no contra SPEC.md.'
                ''
                '## Objetivo'
                $Objective
                ''
                '## Creado'
                (Get-Date).ToString('yyyy-MM-dd HH:mm')
            ) | Set-Content -Path $P.ProjectDoc -Encoding UTF8
        }
        foreach ($f in @($P.RunLog, $P.Decisions, $P.Qa, $P.Issues, $P.Learnings, $P.Assumptions)) {
            if (-not (Test-Path $f)) {
                $title = [IO.Path]::GetFileNameWithoutExtension($f)
                Set-Content -Path $f -Value @("# $title", '') -Encoding UTF8
            }
        }
        Write-TLLog -P $P -Message "proyecto inicializado · rama $($gitInfo.Branch) · base $($gitInfo.Base)"
    }

    $state = Read-TLState -P $P
    Remove-Item (Join-Path $P.Root 'STOP') -Force -ErrorAction SilentlyContinue

    $workerLaunchers = New-TLLaunchers -P $P -SkillDir $SkillDir -Roles $Roles -ConfigDir $ConfigDir
    $orchLauncher    = New-TLOrchestratorLauncher -P $P -SkillDir $SkillDir -ConfigDir $ConfigDir -Params @{
        Project = $Project
        Roles   = ($Roles -join ',')
        Resume  = $true
    }

    if ($NoPanes) {
        Write-TLSay 'modo sin paneles: corre el motor con -Engine en esta consola.' 'orchestrator' 'warn'
        exit 0
    }

    $ok = Start-TLPanes -P $P -OrchestratorLauncher $orchLauncher -WorkerLaunchers $workerLaunchers -Roles $Roles
    if (-not $ok) {
        Write-TLSay 'Windows Terminal no disponible · abriendo ventanas independientes' 'orchestrator' 'warn'
        Start-TLWindows -P $P -OrchestratorLauncher $orchLauncher -WorkerLaunchers $workerLaunchers -Roles $Roles | Out-Null
    }

    Write-Host ''
    Write-TLSay "equipo lanzado: $($Roles -join ' · ') (+ orquestador)" 'orchestrator' 'ok'
    Write-TLSay "proyecto: $Project" 'orchestrator' 'dim'
    Write-TLSay "rama:     $($state.git.branch)" 'orchestrator' 'dim'
    Write-TLSay "caps:     $($cfg.max_iterations) iteraciones · `$$($cfg.budget_usd) USD" 'orchestrator' 'dim'
    Write-Host ''
    Write-TLSay 'desde tu sesión de Claude Code: /trueloop-status · /trueloop-say · /trueloop-stop' 'orchestrator' 'dim'
    Write-Host ''
    exit 0
}

# ════════════════════════════════════════════════════════════════════════════
#  MODO MOTOR - el loop
# ════════════════════════════════════════════════════════════════════════════

$host.UI.RawUI.WindowTitle = 'TRUELOOP · orchestrator'
Initialize-TLDirs -P $P
$cfg   = Read-TLConfig -P $P
$state = Read-TLState  -P $P
if (-not $state) { throw "No hay .trueloop/STATE.json en $Project. Corre el modo lanzador primero." }

if (-not $state.timestamps.started_at) { $state.timestamps.started_at = (Get-Date).ToString('o') }
$state.loop_status = 'LOOPING'
Write-TLState -P $P -State $state

Write-TLBanner -Role 'orchestrator' -Status 'LOOPING' -Task $state.objective -Iteration $state.current_iteration
Write-TLSay 'el loop vive aquí, fuera del modelo. Puedes leer los otros paneles cuando quieras.' 'orchestrator' 'dim'
Write-Host ''

# Reanudar desde una pausa por límite de uso
$usage = Read-TLJson -Path $P.Usage
if ($usage -and $usage.status -eq 'PAUSED_USAGE' -and $usage.resume_at) {
    $ra = [datetime]::Parse($usage.resume_at)
    if ((Get-Date) -lt $ra) {
        Write-TLSay 'se encontró una pausa por límite de uso pendiente' 'orchestrator' 'warn'
        Wait-TLUntil -Until $ra -Reason 'límite de uso (pausa recuperada del disco)' -Role 'orchestrator'
    }
    Write-TLJson -Path $P.Usage -Object ([ordered]@{ status='OK'; resumed_at=(Get-Date).ToString('o'); consecutive_limit_hits=0 })
}

$stopFile    = Join-Path $P.Root 'STOP'
$wallClock   = [Diagnostics.Stopwatch]::StartNew()
$lastAttempt = ''
$doNotRetry  = ''
$qaFindings  = ''
$failContext = ''

function Stop-TLAll { param($P, [string]$Status, [string]$Why)
    $s = Read-TLState -P $P
    $s.loop_status = $Status
    $s.timestamps.finished_at = (Get-Date).ToString('o')
    Write-TLState -P $P -State $s
    Set-Content -Path (Join-Path $P.Root 'STOP') -Value $Why -Encoding UTF8
    Write-TLLog -P $P -Message "loop terminado: $Status - $Why"
}

# ── FASE: PLANNING ──────────────────────────────────────────────────────────
if (-not (Test-Path $P.Spec)) {
    $state.current_phase = 'PLANNING'
    Write-TLState -P $P -State $state
    Write-TLSay '── FASE PLANNING ──' 'orchestrator'

    for ($try = 1; $try -le 3; $try++) {

        $fb = Receive-TLFeedback -P $P
        Send-TLTask -P $P -Role 'planner' -Iteration 0 -Body (New-TLPlannerPrompt -P $P -State $state -Feedback $fb)
        Set-TLAgent -State $state -Role 'planner' -Status 'PLANNING' -Task 'escribir SPEC.md'
        Write-TLState -P $P -State $state

        $r = Wait-TLResult -P $P -Role 'planner' -TimeoutMinutes 90
        if (-not $r) { Stop-TLAll -P $P -Status 'FAILED' -Why 'el planner no respondió a tiempo'; exit 1 }

        $state = Read-TLState -P $P
        $state.usage.spent_usd = [double]$state.usage.spent_usd + [double]$r.cost_usd
        Write-TLState -P $P -State $state

        if ($r.kind -eq 'USAGE_LIMIT') {
            Invoke-TLPause -P $P -State $state -Config $cfg -Result $r
            $state = Read-TLState -P $P
            continue
        }
        if ($r.kind -eq 'TRANSIENT') { Start-Sleep -Seconds 60; continue }
        if ($r.kind -eq 'ERROR')     { Stop-TLAll -P $P -Status 'FAILED' -Why "planner falló: $(Limit-TLText $r.text 200)"; exit 1 }

        Set-TLAgent -State $state -Role 'planner' -Status 'WAITING' -LastResult (Limit-TLText $r.text 60)
        Write-TLState -P $P -State $state
        break
    }

    if (-not (Test-Path $P.Spec)) {
        Stop-TLAll -P $P -Status 'BLOCKED' -Why 'el planner no produjo SPEC.md - revisa su panel'
        exit 1
    }
    Write-TLLog -P $P -Message 'SPEC.md producido' -Role 'planner'
    Write-TLSay 'SPEC.md listo' 'orchestrator' 'ok'
    if (-not $NoGit) { New-TLCheckpoint -Project $Project -Message 'trueloop: SPEC inicial' | Out-Null }
}

# ── LOOP PRINCIPAL ──────────────────────────────────────────────────────────
# Etiqueta necesaria: en PowerShell, `break` dentro de un switch rompe el switch,
# no el bucle. `break mainloop` es lo que realmente sale del loop.
:mainloop while ($true) {

    $state = Read-TLState -P $P

    if (Test-Path $stopFile) { Write-TLSay 'STOP solicitado' 'orchestrator' 'warn'; break }
    if ($state.current_iteration -ge $state.max_iterations) {
        Stop-TLAll -P $P -Status 'STALLED' -Why "se alcanzó el tope de $($state.max_iterations) iteraciones"; break
    }
    if ([double]$state.usage.spent_usd -ge [double]$state.usage.budget_usd) {
        Stop-TLAll -P $P -Status 'BLOCKED' -Why "se alcanzó el tope de presupuesto (`$$($state.usage.budget_usd))"; break
    }
    if ($wallClock.Elapsed.TotalHours -ge [double]$cfg.max_wall_clock_hours) {
        Stop-TLAll -P $P -Status 'BLOCKED' -Why "se alcanzó el tope de reloj ($($cfg.max_wall_clock_hours) h)"; break
    }

    $state.current_iteration = [int]$state.current_iteration + 1
    $iter = $state.current_iteration
    Write-TLState -P $P -State $state

    Write-Host ''
    Write-TLBanner -Role 'orchestrator' -Status $state.loop_status -Iteration $iter `
                   -Task $state.objective -LastResult "QA: $($state.qa_status) · gasto: `$$('{0:N2}' -f $state.usage.spent_usd)"

    # 1 · feedback humano
    $fb = Receive-TLFeedback -P $P
    if ($fb) {
        Write-TLSay 'feedback del humano recibido - tiene prioridad' 'orchestrator' 'warn'
        Write-TLLog -P $P -Message "feedback humano: $(Limit-TLText $fb 200)"
    }

    # 2 · si venimos de FAIL, el Planner diagnostica ANTES de construir
    if ($failContext) {
        $state.current_phase = 'DIAGNOSING'; Write-TLState -P $P -State $state
        Write-TLSay '── DIAGNÓSTICO (planner) ──' 'orchestrator'
        Send-TLTask -P $P -Role 'planner' -Iteration $iter -Body (New-TLPlannerPrompt -P $P -State $state -Feedback $fb -FailContext $failContext)
        $rp = Wait-TLResult -P $P -Role 'planner' -TimeoutMinutes 60
        if ($rp) {
            $state = Read-TLState -P $P
            $state.usage.spent_usd = [double]$state.usage.spent_usd + [double]$rp.cost_usd
            Write-TLState -P $P -State $state
            if ($rp.kind -eq 'USAGE_LIMIT') { Invoke-TLPause -P $P -State $state -Config $cfg -Result $rp; $state = Read-TLState -P $P }
            if ($rp.text -match '(?i)\bBLOCKED\b') {
                Stop-TLAll -P $P -Status 'BLOCKED' -Why 'el planner necesita una decisión del humano - revisa .trueloop/ISSUES.md'
                break
            }
        }
        $fb = $null
        $failContext = ''
    }

    # 3 · BUILDING
    $state = Read-TLState -P $P
    $state.current_phase = 'BUILDING'
    Set-TLAgent -State $state -Role 'builder' -Status 'WORKING'
    Write-TLState -P $P -State $state
    Write-TLSay '── FASE BUILDING ──' 'orchestrator'

    $treeBefore = Get-TLTreeHash -Project $Project
    Send-TLTask -P $P -Role 'builder' -Iteration $iter -Body (New-TLBuilderPrompt -P $P -State $state -Feedback $fb -QaFindings $qaFindings)

    $rb = Wait-TLResult -P $P -Role 'builder' -TimeoutMinutes 120
    if (-not $rb) { Stop-TLAll -P $P -Status 'FAILED' -Why 'el builder no respondió a tiempo'; break }

    $state = Read-TLState -P $P
    $state.usage.spent_usd = [double]$state.usage.spent_usd + [double]$rb.cost_usd
    Write-TLState -P $P -State $state

    if ($rb.kind -eq 'USAGE_LIMIT') { Invoke-TLPause -P $P -State $state -Config $cfg -Result $rb; $state = Read-TLState -P $P; continue }
    if ($rb.kind -eq 'TRANSIENT')   { Write-TLSay 'error transitorio · reintento en 60 s' 'orchestrator' 'warn'; Start-Sleep -Seconds 60; continue }
    if ($rb.kind -eq 'ERROR')       { Write-TLSay "builder falló: $(Limit-TLText $rb.text 160)" 'orchestrator' 'error' }

    $lastAttempt = "Builder (iter $iter): $(Limit-TLText $rb.text 300)"
    Set-TLAgent -State $state -Role 'builder' -Status 'WAITING' -LastResult (Limit-TLText $rb.text 60)
    Write-TLState -P $P -State $state

    # 4 · checkpoint
    if ($cfg.auto_commit -and -not $NoGit) {
        $cp = New-TLCheckpoint -Project $Project -Message "trueloop iter $iter`: build"
        if ($cp.Ok -and $cp.Commit) {
            $state = Read-TLState -P $P; $state.git.last_commit = $cp.Commit; Write-TLState -P $P -State $state
            Write-TLSay "checkpoint $($cp.Commit)" 'orchestrator' 'dim'
        }
    }

    # 5 · VERIFYING (contexto independiente, siempre)
    $state = Read-TLState -P $P
    $state.current_phase = 'VERIFYING'
    Set-TLAgent -State $state -Role 'qa' -Status 'TESTING'
    Write-TLState -P $P -State $state
    Write-TLSay '── FASE VERIFYING (contexto independiente) ──' 'orchestrator'

    Send-TLTask -P $P -Role 'qa' -Iteration $iter -Body (New-TLQaPrompt -P $P -State $state)
    $rq = Wait-TLResult -P $P -Role 'qa' -TimeoutMinutes 120
    if (-not $rq) { Stop-TLAll -P $P -Status 'FAILED' -Why 'el QA no respondió a tiempo'; break }

    $state = Read-TLState -P $P
    $state.usage.spent_usd = [double]$state.usage.spent_usd + [double]$rq.cost_usd
    Write-TLState -P $P -State $state

    if ($rq.kind -eq 'USAGE_LIMIT') { Invoke-TLPause -P $P -State $state -Config $cfg -Result $rq; continue }
    if ($rq.kind -eq 'TRANSIENT')   { Start-Sleep -Seconds 60; continue }

    $verdict = Get-TLQaVerdict -P $P -Text $rq.text
    $state = Read-TLState -P $P
    $state.qa_status = $verdict.verdict
    Set-TLAgent -State $state -Role 'qa' -Status $verdict.verdict -LastResult (Limit-TLText $verdict.summary 60)
    Write-TLState -P $P -State $state
    Write-TLLog -P $P -Message "veredicto: $($verdict.verdict) - $(Limit-TLText $verdict.summary 160)" -Role 'qa'

    # 6 · anti-stall
    $treeAfter    = Get-TLTreeHash -Project $Project
    $findingsHash = Get-TLFindingsHash -Text ($verdict | ConvertTo-Json -Depth 6)
    $sameTree     = ($treeBefore -eq $treeAfter -and $treeAfter -ne '')
    $sameFindings = ($state.stall.last_findings_hash -eq $findingsHash -and $findingsHash -ne '')

    if ($sameTree -and $sameFindings) {
        $state.stall.unchanged_rounds = [int]$state.stall.unchanged_rounds + 1
        Write-TLSay "sin información nueva ($($state.stall.unchanged_rounds)/$($state.stall.threshold))" 'orchestrator' 'warn'
    } else {
        $state.stall.unchanged_rounds = 0
    }
    $state.stall.last_tree_hash     = $treeAfter
    $state.stall.last_findings_hash = $findingsHash
    Write-TLState -P $P -State $state

    if ([int]$state.stall.unchanged_rounds -ge [int]$state.stall.threshold) {
        Stop-TLAll -P $P -Status 'STALLED' -Why 'dos rondas sin información nueva - hace falta cambiar de estrategia, no reintentar'
        Write-TLSay 'STALLED · el loop se detuvo solo en vez de quemar presupuesto' 'orchestrator' 'warn'
        Write-TLSay 'siguiente paso: descompón la tarea, spawnea un researcher, o pide decisión al humano' 'orchestrator' 'warn'
        break
    }

    # 7 · ruteo del veredicto
    switch ($verdict.verdict) {
        'PASS' {
            Write-TLSay "QA: PASS" 'orchestrator' 'ok'
            if (-not $NoGit) {
                $cp = New-TLCheckpoint -Project $Project -Message "trueloop iter $iter`: verificado (QA PASS)"
                if ($cp.Ok -and $cp.Commit) {
                    $state = Read-TLState -P $P
                    $state.git.last_known_good_commit = $cp.Commit
                    $state.git.last_commit = $cp.Commit
                    Write-TLState -P $P -State $state
                    Invoke-TLGit -Project $Project -GitArgs @('tag','-f',"trueloop-good-$iter") | Out-Null
                }
            }
            $qaFindings = ''
            $closed = Complete-TLFirstPendingTask -P $P
            if ($closed) { Write-TLSay "tarea cerrada y verificada: $(Limit-TLText $closed 60)" 'orchestrator' 'ok' }
            $pending = @(Get-TLPendingTasks -P $P)
            $state = Read-TLState -P $P
            $state.pending_tasks = $pending
            Write-TLState -P $P -State $state

            if ($pending.Count -eq 0) {
                Stop-TLAll -P $P -Status 'DONE' -Why 'DoD cumplido y verificado por QA independiente'
                Write-TLSay '════ DONE ════' 'orchestrator' 'ok'
                break mainloop
            }
            Write-TLSay "quedan $($pending.Count) tareas pendientes en TASKS.md" 'orchestrator' 'dim'
        }
        'BLOCKED' {
            Stop-TLAll -P $P -Status 'BLOCKED' -Why "QA reportó BLOCKED: $(Limit-TLText $verdict.summary 200)"
            Write-TLSay 'BLOCKED · se necesita una decisión humana. El gasto se detiene aquí.' 'orchestrator' 'warn'
            break mainloop
        }
        default {
            Write-TLSay "QA: FAIL" 'orchestrator' 'warn'
            $qaFindings  = ($verdict | ConvertTo-Json -Depth 6)
            $failContext = $qaFindings
            $doNotRetry  = "Iteración $iter`: $(Limit-TLText $verdict.summary 200)"
        }
    }

    Write-TLHandoff -P $P -State (Read-TLState -P $P) `
        -LastAttempt $lastAttempt `
        -NextSteps $(if ($verdict.verdict -eq 'FAIL') { 'Planner diagnostica la causa, luego Builder corrige, luego QA re-verifica.' } else { 'Siguiente tarea pendiente de TASKS.md.' }) `
        -DoNotRetry $doNotRetry

    if ((Read-TLState -P $P).loop_status -notin @('LOOPING','PAUSED_USAGE')) { break }
}

# ── CIERRE ──────────────────────────────────────────────────────────────────
$final = Read-TLState -P $P
Write-Host ''
Write-TLBanner -Role 'orchestrator' -Status $final.loop_status -Iteration $final.current_iteration `
               -Task $final.objective -LastResult "QA: $($final.qa_status) · gasto: `$$('{0:N2}' -f $final.usage.spent_usd)"
Write-TLSay "estado final: $($final.loop_status)" 'orchestrator' $(if ($final.loop_status -eq 'DONE') { 'ok' } else { 'warn' })
Write-TLSay "iteraciones: $($final.current_iteration) · gasto: `$$('{0:N2}' -f $final.usage.spent_usd)" 'orchestrator' 'dim'
Write-TLSay "rama: $($final.git.branch) · último bueno: $($final.git.last_known_good_commit)" 'orchestrator' 'dim'
Write-Host ''
Write-TLSay 'desde tu sesión de Claude Code: /trueloop-report para el handoff completo' 'orchestrator' 'dim'
Write-Host ''
