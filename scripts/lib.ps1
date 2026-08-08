#Requires -Version 5.1
<#
  TRUELOOP · lib.ps1
  Funciones compartidas: estado durable, invocación de Claude Code,
  detección de límite de uso, checkpoints de git y presentación en panel.

  Este archivo se dot-sourcea desde trueloop.ps1, worker.ps1 y watchdog.ps1.
#>

Set-StrictMode -Version 1.0
$ErrorActionPreference = 'Stop'

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $OutputEncoding = [System.Text.Encoding]::UTF8
} catch { }

# ────────────────────────────────────────────────────────────────────────────
#  Constantes
# ────────────────────────────────────────────────────────────────────────────

$script:TL_DIR_NAME = '.trueloop'
$script:TL_SCHEMA   = 1

$script:TL_COLORS = @{
    orchestrator = 'Cyan'
    planner      = 'Magenta'
    builder      = 'Yellow'
    qa           = 'Green'
    watchdog     = 'DarkGray'
    default      = 'White'
}

# ────────────────────────────────────────────────────────────────────────────
#  Rutas
# ────────────────────────────────────────────────────────────────────────────

function Get-TLPaths {
    param([Parameter(Mandatory)][string]$Project)

    $root = Join-Path $Project $script:TL_DIR_NAME
    [pscustomobject]@{
        Project     = $Project
        Root        = $root
        Config      = Join-Path $root 'config.json'
        State       = Join-Path $root 'STATE.json'
        Usage       = Join-Path $root 'USAGE_STATE.json'
        ProjectDoc  = Join-Path $root 'PROJECT.md'
        Spec        = Join-Path $root 'SPEC.md'
        Tasks       = Join-Path $root 'TASKS.md'
        Decisions   = Join-Path $root 'DECISIONS.md'
        Assumptions = Join-Path $root 'ASSUMPTIONS.md'
        Qa          = Join-Path $root 'QA.md'
        Issues      = Join-Path $root 'ISSUES.md'
        Learnings   = Join-Path $root 'LEARNINGS.md'
        Handoff     = Join-Path $root 'HANDOFF.md'
        RunLog      = Join-Path $root 'RUN_LOG.md'
        Feedback    = Join-Path $root 'FEEDBACK.md'
        Queue       = Join-Path $root 'queue'
        Out         = Join-Path $root 'out'
        Sessions    = Join-Path $root 'sessions'
        Logs        = Join-Path $root 'logs'
        Iterations  = Join-Path $root 'iterations'
        Checkpoints = Join-Path $root 'checkpoints'
        Launch      = Join-Path $root 'launch'
        Archive     = Join-Path $root 'archive'
    }
}

function Initialize-TLDirs {
    param([Parameter(Mandatory)]$P)
    foreach ($d in @($P.Root, $P.Queue, $P.Out, $P.Sessions, $P.Logs,
                     $P.Iterations, $P.Checkpoints, $P.Launch, $P.Archive)) {
        if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    }
    $gi = Join-Path $P.Root '.gitignore'
    if (-not (Test-Path $gi)) {
        @'
# TRUELOOP · ruido de máquina, no historia del proyecto
logs/
out/
queue/
sessions/
launch/
iterations/
archive/
USAGE_STATE.json
'@ | Set-Content -Path $gi -Encoding UTF8
    }
}

# ────────────────────────────────────────────────────────────────────────────
#  JSON atómico
# ────────────────────────────────────────────────────────────────────────────

function Write-TLJson {
    <# Escritura atómica: temp + move. Un JSON truncado mata la recuperación en frío. #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$Object,
        [int]$Depth = 12
    )
    $tmp = "$Path.tmp"
    ($Object | ConvertTo-Json -Depth $Depth) | Set-Content -Path $tmp -Encoding UTF8 -NoNewline
    Move-Item -Path $tmp -Destination $Path -Force
}

function Read-TLJson {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path $Path)) { return $null }
    try { return (Get-Content -Path $Path -Raw -Encoding UTF8 | ConvertFrom-Json) }
    catch { return $null }
}

function Read-TLState  { param($P) Read-TLJson  -Path $P.State }
function Write-TLState {
    param($P, $State)
    if ($State -and $State.timestamps) { $State.timestamps.updated_at = (Get-Date).ToString('o') }
    Write-TLJson -Path $P.State -Object $State
}

function Read-TLConfig {
    param($P)
    $cfg = Read-TLJson -Path $P.Config
    $defaults = [ordered]@{
        max_iterations        = 12
        budget_usd            = 10
        max_turns_per_call    = 40
        max_wall_clock_hours  = 6
        stall_threshold       = 2
        usage_buffer_minutes  = 2
        default_pause_minutes = 20
        max_pause_minutes     = 60
        max_parallel_agents   = 3
        permission_mode       = 'acceptEdits'
        auto_commit           = $true
        watchdog              = 'inline'
        models                = [ordered]@{ planner='opus'; builder='sonnet'; qa='opus' }
        effort                = [ordered]@{ planner='high'; builder='medium'; qa='high' }
    }
    if ($null -eq $cfg) { return [pscustomobject]$defaults }
    foreach ($k in $defaults.Keys) {
        if (-not ($cfg.PSObject.Properties.Name -contains $k)) {
            Add-Member -InputObject $cfg -NotePropertyName $k -NotePropertyValue $defaults[$k] -Force
        }
    }
    return $cfg
}

# ────────────────────────────────────────────────────────────────────────────
#  Presentación
# ────────────────────────────────────────────────────────────────────────────

function Get-TLColor {
    param([string]$Role)
    if ($script:TL_COLORS.ContainsKey($Role)) { return $script:TL_COLORS[$Role] }
    return $script:TL_COLORS['default']
}

function Write-TLBanner {
    param(
        [Parameter(Mandatory)][string]$Role,
        [string]$Task = '-',
        [string]$Status = 'WAITING',
        [int]$Iteration = 0,
        [string]$LastResult = '-'
    )
    $c = Get-TLColor $Role
    $w = 74
    $line = '─' * $w
    Write-Host ''
    Write-Host "┌$line┐" -ForegroundColor $c
    Write-Host ("│ TRUELOOP · {0,-16} ITER {1,-4} {2,-32}│" -f $Role.ToUpper(), $Iteration, $Status) -ForegroundColor $c
    Write-Host ("│ TAREA   {0,-64}│" -f (Limit-TLText $Task 64)) -ForegroundColor $c
    Write-Host ("│ ÚLTIMO  {0,-64}│" -f (Limit-TLText $LastResult 64)) -ForegroundColor $c
    Write-Host "└$line┘" -ForegroundColor $c
}

function Limit-TLText {
    param([string]$Text, [int]$Max = 60)
    if ([string]::IsNullOrEmpty($Text)) { return '-' }
    $t = ($Text -replace '\s+', ' ').Trim()
    if ($t.Length -le $Max) { return $t }
    return $t.Substring(0, [Math]::Max(0, $Max - 1)) + '…'
}

function Write-TLSay {
    param([string]$Message, [string]$Role = 'orchestrator', [string]$Level = 'info')
    $c = switch ($Level) {
        'ok'    { 'Green' }
        'warn'  { 'Yellow' }
        'error' { 'Red' }
        'dim'   { 'DarkGray' }
        default { Get-TLColor $Role }
    }
    $stamp = (Get-Date).ToString('HH:mm:ss')
    Write-Host "[$stamp] $Message" -ForegroundColor $c
}

function Write-TLLog {
    param($P, [string]$Message, [string]$Role = 'orchestrator')
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $tick  = [char]0x60
    Add-Content -Path $P.RunLog -Value ('- {0}{1}{0} **{2}** — {3}' -f $tick, $stamp, $Role, $Message) -Encoding UTF8
}

# ────────────────────────────────────────────────────────────────────────────
#  Detección de límite de uso  (el corazón del circuit breaker)
# ────────────────────────────────────────────────────────────────────────────

$script:TL_LIMIT_PATTERNS = @(
    'usage limit reached'
    'Claude AI usage limit'
    'you have (reached|hit) your .{0,30}(limit|quota)'
    'rate limit exceeded'
    'exceeded your current quota'
    '\b(5-hour|weekly|daily|session) limit reached'
    'upgrade to increase your usage limit'
    'out of (usage|credits)'
)

$script:TL_TRANSIENT_PATTERNS = @(
    'ECONNRESET'; 'ETIMEDOUT'; 'ENOTFOUND'; 'EAI_AGAIN'
    'socket hang up'; 'network error'; 'fetch failed'
    'overloaded_error'; '\b503\b'; '\b529\b'; 'Internal server error'
)

function Test-TLUsageLimit {
    <#
      Clasifica la salida de una invocación de Claude Code.
      Devuelve: Kind = OK | USAGE_LIMIT | TRANSIENT | ERROR
                ResetAt (DateTime o $null), ParseMethod, Raw
    #>
    param(
        [string]$Text,
        [int]$ExitCode = 0,
        [int]$DefaultPauseMinutes = 20
    )

    $t = if ($null -eq $Text) { '' } else { [string]$Text }

    $isLimit = $false
    foreach ($p in $script:TL_LIMIT_PATTERNS) {
        if ($t -match $p) { $isLimit = $true; break }
    }

    if (-not $isLimit) {
        if ($ExitCode -eq 0) {
            return [pscustomobject]@{ Kind='OK'; ResetAt=$null; ParseMethod=$null; Raw=$null }
        }
        foreach ($p in $script:TL_TRANSIENT_PATTERNS) {
            if ($t -match $p) {
                return [pscustomobject]@{ Kind='TRANSIENT'; ResetAt=$null; ParseMethod=$null; Raw=$Matches[0] }
            }
        }
        return [pscustomobject]@{ Kind='ERROR'; ResetAt=$null; ParseMethod=$null; Raw=(Limit-TLText $t 300) }
    }

    $raw = $t
    $m = [regex]::Match($t, '(?i)limit[^|\r\n]*\|\s*(\d{9,13})')
    if ($m.Success) {
        $num = [double]$m.Groups[1].Value
        $reset = if ($num -gt 1e12) {
            [DateTimeOffset]::FromUnixTimeMilliseconds([long]$num).LocalDateTime
        } else {
            [DateTimeOffset]::FromUnixTimeSeconds([long]$num).LocalDateTime
        }
        return [pscustomobject]@{ Kind='USAGE_LIMIT'; ResetAt=$reset; ParseMethod='epoch'; Raw=(Limit-TLText $raw 300) }
    }

    $m = [regex]::Match($t, '(?i)\breset[s]?\s*(?:at|on)?\s*(\d{1,2}(?::\d{2})?)\s*(am|pm)?')
    if ($m.Success) {
        $clock = $m.Groups[1].Value
        $ampm  = $m.Groups[2].Value
        if ($clock -notmatch ':') { $clock = "$clock`:00" }
        $candidate = "$clock $ampm".Trim()
        $parsed = [datetime]::MinValue
        $ok = [datetime]::TryParse($candidate, [ref]$parsed)
        if ($ok) {
            $now = Get-Date
            $reset = Get-Date -Year $now.Year -Month $now.Month -Day $now.Day `
                              -Hour $parsed.Hour -Minute $parsed.Minute -Second 0
            if ($reset -le $now) { $reset = $reset.AddDays(1) }
            return [pscustomobject]@{ Kind='USAGE_LIMIT'; ResetAt=$reset; ParseMethod='clock'; Raw=(Limit-TLText $raw 300) }
        }
    }

    $m = [regex]::Match($t, '(?i)\b(?:reset[s]?|try again|available again)\s*(?:in|after)?\s*(\d+)\s*(second|minute|min|hour|hr)s?')
    if ($m.Success) {
        $n = [int]$m.Groups[1].Value
        $unit = $m.Groups[2].Value.ToLower()
        $reset = switch -Regex ($unit) {
            '^s'    { (Get-Date).AddSeconds($n) }
            '^(m)'  { (Get-Date).AddMinutes($n) }
            default { (Get-Date).AddHours($n) }
        }
        return [pscustomobject]@{ Kind='USAGE_LIMIT'; ResetAt=$reset; ParseMethod='relative'; Raw=(Limit-TLText $raw 300) }
    }

    # No se pudo parsear: se ESPERA, no se adivina agresivo ni se martillea la API.
    return [pscustomobject]@{
        Kind        = 'USAGE_LIMIT'
        ResetAt     = (Get-Date).AddMinutes($DefaultPauseMinutes)
        ParseMethod = 'default'
        Raw         = (Limit-TLText $raw 300)
    }
}

function Wait-TLUntil {
    <# Duerme hasta $Until mostrando cuenta regresiva. CERO tokens durante la espera. #>
    param(
        [Parameter(Mandatory)][datetime]$Until,
        [string]$Reason = 'límite de uso',
        [string]$Role = 'watchdog'
    )
    $c = Get-TLColor $Role
    Write-Host ''
    Write-Host "  ⏸  PAUSA · $Reason" -ForegroundColor Yellow
    Write-Host "     reanuda: $($Until.ToString('yyyy-MM-dd HH:mm:ss'))" -ForegroundColor Yellow
    Write-Host "     (cero tokens durante la espera)" -ForegroundColor DarkGray
    Write-Host ''
    while ((Get-Date) -lt $Until) {
        $left = $Until - (Get-Date)
        $txt  = '{0:00}:{1:00}:{2:00}' -f [int]$left.TotalHours, $left.Minutes, $left.Seconds
        Write-Host "`r     ⏳ faltan $txt   " -NoNewline -ForegroundColor $c
        Start-Sleep -Seconds 1
    }
    Write-Host "`r     ✅ reanudando...                    " -ForegroundColor Green
    Write-Host ''
}

# ────────────────────────────────────────────────────────────────────────────
#  Invocación de Claude Code
# ────────────────────────────────────────────────────────────────────────────

function Resolve-TLClaude {
    $cmd = Get-Command claude -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($p in @(
        (Join-Path $env:LOCALAPPDATA 'Programs\claude\claude.exe'),
        (Join-Path $env:APPDATA 'npm\claude.cmd'),
        (Join-Path $env:USERPROFILE '.local\bin\claude.exe')
    )) { if (Test-Path $p) { return $p } }
    throw "No se encontró el ejecutable 'claude'. Instala Claude Code o agrégalo al PATH."
}

function New-TLSessionId {
    param($P, [string]$Role)
    $f = Join-Path $P.Sessions "$Role.sid"
    if (Test-Path $f) { return (Get-Content $f -Raw).Trim() }
    $id = [guid]::NewGuid().ToString()
    Set-Content -Path $f -Value $id -Encoding ASCII -NoNewline
    return $id
}

function Invoke-TLClaude {
    <#
      Corre Claude Code en modo headless, transmite la salida al panel en vivo
      y devuelve un objeto con el resultado + clasificación de fallas.
    #>
    param(
        [Parameter(Mandatory)]$P,
        [Parameter(Mandatory)][string]$Role,
        [Parameter(Mandatory)][string]$Prompt,
        [string]$SystemPromptFile,
        [string]$Model = 'sonnet',
        [string]$Effort,
        [string]$PermissionMode = 'acceptEdits',
        [int]$MaxTurns = 40,
        [double]$BudgetUsd = 0,
        [int]$Iteration = 0,
        [switch]$FreshSession,
        [int]$DefaultPauseMinutes = 20
    )

    $exe = Resolve-TLClaude
    $logFile = Join-Path $P.Logs ("{0}-{1:d3}.log" -f $Role, $Iteration)

    $cargs = New-Object System.Collections.Generic.List[string]
    $cargs.Add('-p')
    $cargs.Add('--output-format'); $cargs.Add('stream-json')
    $cargs.Add('--verbose')
    $cargs.Add('--model'); $cargs.Add($Model)
    $cargs.Add('--permission-mode'); $cargs.Add($PermissionMode)
    $cargs.Add('--max-turns'); $cargs.Add([string]$MaxTurns)

    if ($Effort) { $cargs.Add('--effort'); $cargs.Add($Effort) }
    if ($BudgetUsd -gt 0) { $cargs.Add('--max-budget-usd'); $cargs.Add([string]$BudgetUsd) }
    if ($SystemPromptFile -and (Test-Path $SystemPromptFile)) {
        $cargs.Add('--append-system-prompt-file'); $cargs.Add($SystemPromptFile)
    }

    if ($FreshSession) {
        $cargs.Add('--session-id'); $cargs.Add(([guid]::NewGuid().ToString()))
    } else {
        $sid = New-TLSessionId -P $P -Role $Role
        $marker = Join-Path $P.Sessions "$Role.started"
        if (Test-Path $marker) { $cargs.Add('--resume'); $cargs.Add($sid) }
        else { $cargs.Add('--session-id'); $cargs.Add($sid); Set-Content -Path $marker -Value '1' -Encoding ASCII }
    }

    $color   = Get-TLColor $Role
    $sb      = New-Object System.Text.StringBuilder
    $final   = $null
    $costUsd = 0.0

    Write-TLSay "▶ ejecutando ($Model, turnos<=$MaxTurns)" $Role 'dim'

    $lines = $Prompt | & $exe @cargs 2>&1

    foreach ($lineObj in $lines) {
        $line = if ($lineObj -is [System.Management.Automation.ErrorRecord]) { $lineObj.ToString() } else { [string]$lineObj }
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        [void]$sb.AppendLine($line)

        $evt = $null
        if ($line.TrimStart().StartsWith('{')) {
            try { $evt = $line | ConvertFrom-Json } catch { $evt = $null }
        }

        if ($null -eq $evt) { Write-Host "   $line" -ForegroundColor DarkGray; continue }

        switch ($evt.type) {
            'assistant' {
                if ($evt.message -and $evt.message.content) {
                    foreach ($blk in $evt.message.content) {
                        if ($blk.type -eq 'text' -and $blk.text) {
                            foreach ($tl in ($blk.text -split "`n")) {
                                if ($tl.Trim()) { Write-Host "   $tl" -ForegroundColor $color }
                            }
                        } elseif ($blk.type -eq 'tool_use') {
                            Write-Host "   ⚙ $($blk.name)" -ForegroundColor DarkCyan
                        }
                    }
                }
            }
            'result' {
                $final = $evt
                if ($evt.PSObject.Properties.Name -contains 'total_cost_usd') { $costUsd = [double]$evt.total_cost_usd }
            }
            default { }
        }
    }

    $exitCode = $LASTEXITCODE
    $raw = $sb.ToString()
    Set-Content -Path $logFile -Value $raw -Encoding UTF8

    $resultText = ''
    $isError = $false
    if ($final) {
        if ($final.PSObject.Properties.Name -contains 'result')   { $resultText = [string]$final.result }
        if ($final.PSObject.Properties.Name -contains 'is_error') { $isError = [bool]$final.is_error }
        if ($final.PSObject.Properties.Name -contains 'subtype' -and $final.subtype -ne 'success') { $isError = $true }
    } else {
        $isError = $true
        $resultText = 'Sin evento result. La invocación terminó de forma anómala.'
    }

    $classify = Test-TLUsageLimit -Text ($raw + "`n" + $resultText) `
                                  -ExitCode ($(if ($isError) { 1 } else { $exitCode })) `
                                  -DefaultPauseMinutes $DefaultPauseMinutes

    [pscustomobject]@{
        Role        = $Role
        Kind        = $classify.Kind
        ResetAt     = $classify.ResetAt
        ParseMethod = $classify.ParseMethod
        LimitRaw    = $classify.Raw
        Text        = $resultText
        IsError     = $isError
        ExitCode    = $exitCode
        CostUsd     = $costUsd
        LogFile     = $logFile
    }
}

# ────────────────────────────────────────────────────────────────────────────
#  Git
# ────────────────────────────────────────────────────────────────────────────

function Invoke-TLGit {
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string[]]$GitArgs)
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    $out = & git -C $Project @GitArgs 2>&1
    $code = $LASTEXITCODE
    $ErrorActionPreference = $prev
    [pscustomobject]@{ Output = ($out -join "`n"); ExitCode = $code; Ok = ($code -eq 0) }
}

function Test-TLGitRepo {
    param([string]$Project)
    (Invoke-TLGit -Project $Project -GitArgs @('rev-parse','--is-inside-work-tree')).Ok
}

function Get-TLTreeHash {
    param([string]$Project)
    $r = Invoke-TLGit -Project $Project -GitArgs @('rev-parse','HEAD^{tree}')
    if ($r.Ok) { return $r.Output.Trim() }
    return ''
}

function New-TLCheckpoint {
    <# Commit seguro en la rama del loop. NUNCA toca main, nunca fuerza nada. #>
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$Message)
    if (-not (Test-TLGitRepo -Project $Project)) {
        return [pscustomobject]@{ Ok=$false; Commit=$null; Reason='no es repo git' }
    }
    $st = Invoke-TLGit -Project $Project -GitArgs @('status','--porcelain')
    if ([string]::IsNullOrWhiteSpace($st.Output)) {
        $head = Invoke-TLGit -Project $Project -GitArgs @('rev-parse','--short','HEAD')
        return [pscustomobject]@{ Ok=$true; Commit=$head.Output.Trim(); Reason='sin cambios' }
    }
    Invoke-TLGit -Project $Project -GitArgs @('add','-A') | Out-Null
    $c = Invoke-TLGit -Project $Project -GitArgs @('commit','-m',$Message,'--no-verify')
    if (-not $c.Ok) { return [pscustomobject]@{ Ok=$false; Commit=$null; Reason=$c.Output } }
    $head = Invoke-TLGit -Project $Project -GitArgs @('rev-parse','--short','HEAD')
    [pscustomobject]@{ Ok=$true; Commit=$head.Output.Trim(); Reason='commiteado' }
}

function Initialize-TLBranch {
    <# Crea/entra a la rama del loop preservando cualquier trabajo del humano. #>
    param([Parameter(Mandatory)][string]$Project, [Parameter(Mandatory)][string]$Branch)
    if (-not (Test-TLGitRepo -Project $Project)) {
        return [pscustomobject]@{ Ok=$false; Branch=$null; Base=$null; Stash=$null; Reason='no es repo git' }
    }
    $stash = $null
    $st = Invoke-TLGit -Project $Project -GitArgs @('status','--porcelain')
    if (-not [string]::IsNullOrWhiteSpace($st.Output)) {
        $label = "trueloop-preflight-$((Get-Date).ToString('yyyyMMdd-HHmmss'))"
        $r = Invoke-TLGit -Project $Project -GitArgs @('stash','push','-u','-m',$label)
        if ($r.Ok) { $stash = $label }
    }
    $base = (Invoke-TLGit -Project $Project -GitArgs @('rev-parse','--short','HEAD')).Output.Trim()
    $exists = Invoke-TLGit -Project $Project -GitArgs @('rev-parse','--verify',$Branch)
    if ($exists.Ok) { Invoke-TLGit -Project $Project -GitArgs @('checkout',$Branch) | Out-Null }
    else            { Invoke-TLGit -Project $Project -GitArgs @('checkout','-b',$Branch) | Out-Null }
    if ($stash) { Invoke-TLGit -Project $Project -GitArgs @('stash','pop') | Out-Null }
    [pscustomobject]@{ Ok=$true; Branch=$Branch; Base=$base; Stash=$stash; Reason='ok' }
}

# ────────────────────────────────────────────────────────────────────────────
#  IPC por filesystem  (Windows nativo no tiene mensajería entre sesiones)
# ────────────────────────────────────────────────────────────────────────────

function Send-TLTask {
    param($P, [string]$Role, [string]$Body, [int]$Iteration)
    $done = Join-Path $P.Out "$Role.done"
    if (Test-Path $done) { Remove-Item $done -Force }
    $meta = Join-Path $P.Queue "$Role.meta.json"
    Write-TLJson -Path $meta -Object ([ordered]@{ iteration=$Iteration; sent_at=(Get-Date).ToString('o') })
    $tmp = Join-Path $P.Queue "$Role.task.tmp"
    Set-Content -Path $tmp -Value $Body -Encoding UTF8
    Move-Item -Path $tmp -Destination (Join-Path $P.Queue "$Role.task") -Force
}

function Wait-TLResult {
    param($P, [string]$Role, [int]$TimeoutMinutes = 90)
    $done = Join-Path $P.Out "$Role.done"
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    while ((Get-Date) -lt $deadline) {
        if (Test-Path $done) {
            Start-Sleep -Milliseconds 250
            $r = Read-TLJson -Path (Join-Path $P.Out "$Role.json")
            if ($r) { return $r }
        }
        Start-Sleep -Seconds 2
    }
    return $null
}

function Receive-TLFeedback {
    <# Lee y archiva el feedback humano. Se llama SOLO entre iteraciones. #>
    param($P)
    if (-not (Test-Path $P.Feedback)) { return $null }
    $txt = (Get-Content -Path $P.Feedback -Raw -Encoding UTF8)
    if ([string]::IsNullOrWhiteSpace($txt)) { return $null }
    $stampName = "FEEDBACK-$((Get-Date).ToString('yyyyMMdd-HHmmss')).md"
    Move-Item -Path $P.Feedback -Destination (Join-Path $P.Archive $stampName) -Force
    return $txt.Trim()
}

function Get-TLSlug {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return 'proyecto' }
    $s = $Text.ToLower()
    $s = $s -replace '[áàä]','a' -replace '[éèë]','e' -replace '[íìï]','i' -replace '[óòö]','o' -replace '[úùü]','u' -replace 'ñ','n'
    $s = $s -replace '[^a-z0-9]+','-'
    $s = $s.Trim('-')
    if ($s.Length -gt 40) { $s = $s.Substring(0,40).Trim('-') }
    if (-not $s) { $s = 'proyecto' }
    return $s
}

function Get-TLPendingTasks {
    <# Lee TASKS.md y devuelve las casillas sin marcar. El plan vive en disco, no en el contexto. #>
    param($P)
    if (-not (Test-Path $P.Tasks)) { return @() }
    $pending = @()
    foreach ($line in (Get-Content -Path $P.Tasks -Encoding UTF8)) {
        if ($line -match '^\s*[-*]\s*\[\s\]\s*(.+)$') { $pending += $Matches[1].Trim() }
    }
    return $pending
}

function Complete-TLFirstPendingTask {
    <#
      Marca como hecha la primera tarea pendiente de TASKS.md.
      Lo hace el ORQUESTADOR y solo tras un PASS de QA: así "hecho" significa
      "hecho y verificado por alguien que no lo construyó", nunca autoevaluación.
    #>
    param($P)
    if (-not (Test-Path $P.Tasks)) { return $null }
    $lines = @(Get-Content -Path $P.Tasks -Encoding UTF8)
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^(\s*[-*]\s*)\[\s\](\s*.+)$') {
            $lines[$i] = $Matches[1] + '[x]' + $Matches[2]
            Set-Content -Path $P.Tasks -Value $lines -Encoding UTF8
            return $Matches[2].Trim()
        }
    }
    return $null
}

function Get-TLQaVerdict {
    <# Lee el veredicto estructurado; si falta, cae a regex sobre el texto. #>
    param($P, [string]$Text)
    $vf = Join-Path $P.Out 'qa.verdict.json'
    if (Test-Path $vf) {
        $v = Read-TLJson -Path $vf
        if ($v -and $v.verdict) {
            Remove-Item $vf -Force -ErrorAction SilentlyContinue
            return $v
        }
    }
    $verdict = 'FAIL'
    if ($Text -match '(?im)^\s*VERDICT\s*[:=]\s*(PASS|FAIL|BLOCKED)')      { $verdict = $Matches[1].ToUpper() }
    elseif ($Text -match '(?im)\bVEREDICTO\s*[:=]\s*(PASS|FAIL|BLOCKED)')  { $verdict = $Matches[1].ToUpper() }
    [pscustomobject]@{ verdict = $verdict; summary = (Limit-TLText $Text 400); findings = @() }
}

function Get-TLFindingsHash {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return '' }
    $norm = ($Text -replace '\d+', '#' -replace '\s+', ' ').ToLower()
    $md5 = [System.Security.Cryptography.MD5]::Create()
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($norm)
    return [System.BitConverter]::ToString($md5.ComputeHash($bytes)).Replace('-','').Substring(0,16)
}
