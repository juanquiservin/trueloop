#Requires -Version 5.1
<#
  TRUELOOP · worker.ps1
  Corre en su propio panel. Espera tareas del orquestador, las ejecuta con
  Claude Code y devuelve el resultado por filesystem.

  Este proceso NO decide nada: solo ejecuta y reporta. Toda la lógica de loop
  vive en el orquestador. Así un worker puede morir y ser reconstruido sin que
  el loop pierda el hilo.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Project,
    [Parameter(Mandatory)][string]$Role,
    [Parameter(Mandatory)][string]$SkillDir,
    [string]$Model,
    [string]$Effort,
    [int]$PollMs = 700
)

. (Join-Path $PSScriptRoot 'lib.ps1')

$P   = Get-TLPaths -Project $Project
$cfg = Read-TLConfig -P $P

if (-not $Model)  { if ($cfg.models.PSObject.Properties.Name -contains $Role) { $Model = $cfg.models.$Role } else { $Model = 'sonnet' } }
if (-not $Effort) { if ($cfg.effort.PSObject.Properties.Name -contains $Role) { $Effort = $cfg.effort.$Role } }

$sysFile = Join-Path $SkillDir "templates/roles/$Role.md"
if (-not (Test-Path $sysFile)) { $sysFile = $null }

$host.UI.RawUI.WindowTitle = "TRUELOOP · $Role"

Write-TLBanner -Role $Role -Status 'WAITING' -Task 'esperando al orquestador' -LastResult '-'
Write-TLSay "worker listo · modelo=$Model · proyecto=$Project" $Role 'dim'
Write-TLSay "puedes leer todo aquí; para intervenir usa /trueloop-say desde tu sesión principal" $Role 'dim'

$taskFile   = Join-Path $P.Queue  "$Role.task"
$metaFile   = Join-Path $P.Queue  "$Role.meta.json"
$claimFile  = Join-Path $P.Queue  "$Role.task.claimed"
$outFile    = Join-Path $P.Out    "$Role.json"
$doneFile   = Join-Path $P.Out    "$Role.done"
$stopFile   = Join-Path $P.Root   'STOP'

$iteration  = 0
$lastResult = '-'

while ($true) {

    if (Test-Path $stopFile) {
        Write-TLBanner -Role $Role -Status 'DONE' -Task 'apagado solicitado' -Iteration $iteration -LastResult $lastResult
        Write-TLSay 'el orquestador pidió apagar. Cerrando worker.' $Role 'ok'
        Write-TLSay 'esta ventana se puede cerrar.' $Role 'dim'
        break
    }

    if (-not (Test-Path $taskFile)) { Start-Sleep -Milliseconds $PollMs; continue }

    # Reclamar la tarea de forma atómica
    try { Move-Item -Path $taskFile -Destination $claimFile -Force }
    catch { Start-Sleep -Milliseconds $PollMs; continue }

    $body = Get-Content -Path $claimFile -Raw -Encoding UTF8
    $meta = Read-TLJson -Path $metaFile
    if ($meta -and $meta.iteration) { $iteration = [int]$meta.iteration }

    $firstLine = ($body -split "`n" | Where-Object { $_.Trim() } | Select-Object -First 1)
    Write-TLBanner -Role $Role -Status 'WORKING' -Task $firstLine -Iteration $iteration -LastResult $lastResult

    # QA arranca SIEMPRE con contexto fresco: no puede heredar el razonamiento del Builder.
    $fresh = ($Role -eq 'qa')

    $res = $null
    try {
        $res = Invoke-TLClaude -P $P -Role $Role -Prompt $body `
                  -SystemPromptFile $sysFile -Model $Model -Effort $Effort `
                  -PermissionMode $cfg.permission_mode `
                  -MaxTurns $cfg.max_turns_per_call `
                  -Iteration $iteration `
                  -FreshSession:$fresh `
                  -DefaultPauseMinutes $cfg.default_pause_minutes
    } catch {
        $res = [pscustomobject]@{
            Role=$Role; Kind='ERROR'; ResetAt=$null; ParseMethod=$null; LimitRaw=$null
            Text="Excepción del worker: $($_.Exception.Message)"; IsError=$true
            ExitCode=-1; CostUsd=0; LogFile=$null
        }
    }

    $payload = [ordered]@{
        role         = $Role
        iteration    = $iteration
        kind         = $res.Kind
        is_error     = [bool]$res.IsError
        exit_code    = $res.ExitCode
        cost_usd     = $res.CostUsd
        text         = $res.Text
        log_file     = $res.LogFile
        reset_at     = $(if ($res.ResetAt) { $res.ResetAt.ToString('o') } else { $null })
        parse_method = $res.ParseMethod
        limit_raw    = $res.LimitRaw
        finished_at  = (Get-Date).ToString('o')
    }
    Write-TLJson -Path $outFile -Object $payload

    switch ($res.Kind) {
        'USAGE_LIMIT' {
            $lastResult = 'LÍMITE DE USO — pausado'
            Write-TLBanner -Role $Role -Status 'PAUSED_USAGE' -Task $firstLine -Iteration $iteration -LastResult $lastResult
            Write-TLSay "límite de uso detectado ($($res.ParseMethod)). El orquestador maneja la pausa." $Role 'warn'
            if ($res.ResetAt) { Write-TLSay "reset estimado: $($res.ResetAt.ToString('yyyy-MM-dd HH:mm:ss'))" $Role 'warn' }
        }
        'TRANSIENT' {
            $lastResult = 'error transitorio'
            Write-TLSay 'error transitorio (red/API). El orquestador reintentará.' $Role 'warn'
        }
        'ERROR' {
            $lastResult = 'ERROR'
            Write-TLBanner -Role $Role -Status 'FAILED' -Task $firstLine -Iteration $iteration -LastResult $lastResult
            Write-TLSay "falló: $(Limit-TLText $res.Text 120)" $Role 'error'
        }
        default {
            $lastResult = Limit-TLText $res.Text 60
            Write-TLBanner -Role $Role -Status 'WAITING' -Task 'entregado al orquestador' -Iteration $iteration -LastResult $lastResult
            $costTxt = '{0:N4}' -f $res.CostUsd
            Write-TLSay "listo · costo aprox `$$costTxt · log: $(Split-Path $res.LogFile -Leaf)" $Role 'ok'
        }
    }

    Remove-Item $claimFile -Force -ErrorAction SilentlyContinue
    Set-Content -Path $doneFile -Value (Get-Date).ToString('o') -Encoding ASCII
}
