#Requires -Version 5.1
<#
  TRUELOOP · watchdog.ps1
  Supervisor externo del circuit breaker de límite de uso.

  Consume CERO tokens mientras espera: es un proceso de PowerShell durmiendo.
  Su única misión es que un loop pausado por límite de cuenta vuelva a la vida
  a la hora exacta, aunque se haya cerrado la terminal o reiniciado la máquina.

  Se invoca de dos formas:
    - Directo:            pwsh -File watchdog.ps1 -Project C:\dev\myapp
    - Tarea programada:   lo registra trueloop.ps1 con -Watchdog task
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Project,
    [switch]$Once
)

. (Join-Path $PSScriptRoot 'lib.ps1')
. (Join-Path $PSScriptRoot 'panes.ps1')

$Project = (Resolve-Path -LiteralPath $Project).Path
$P = Get-TLPaths -Project $Project

$host.UI.RawUI.WindowTitle = 'TRUELOOP · watchdog'

Write-TLBanner -Role 'watchdog' -Status 'WAITING' -Task 'vigilando el estado del loop'
Write-TLSay 'watchdog activo · cero tokens mientras espera' 'watchdog' 'dim'
Write-TLSay "proyecto: $Project" 'watchdog' 'dim'

do {
    $usage = Read-TLJson -Path $P.Usage
    $state = Read-TLState -P $P

    if (-not $state) {
        Write-TLSay 'no hay STATE.json — nada que vigilar' 'watchdog' 'warn'
        break
    }

    if ($state.loop_status -in @('DONE','FAILED')) {
        Write-TLSay "el loop terminó en estado $($state.loop_status) — el watchdog se retira" 'watchdog' 'ok'
        break
    }

    if ($usage -and $usage.status -eq 'PAUSED_USAGE' -and $usage.resume_at) {

        $resumeAt = [datetime]::Parse($usage.resume_at)

        Write-TLSay '── pausa por límite de uso detectada ──' 'watchdog' 'warn'
        Write-TLSay "mensaje original: $(Limit-TLText $usage.raw_message 120)" 'watchdog' 'dim'
        Write-TLSay "método de detección del reset: $($usage.parse_method)" 'watchdog' 'dim'
        if ($usage.parse_method -eq 'default') {
            Write-TLSay 'la hora de reset NO se pudo leer: es una espera calculada, no leída.' 'watchdog' 'warn'
        }

        if ((Get-Date) -lt $resumeAt) {
            Wait-TLUntil -Until $resumeAt -Reason 'límite de uso de la cuenta' -Role 'watchdog'
        }

        # ¿Alguien más ya lo reanudó mientras dormíamos?
        $usageNow = Read-TLJson -Path $P.Usage
        if ($usageNow -and $usageNow.status -eq 'OK') {
            Write-TLSay 'el orquestador inline ya reanudó · el watchdog no hace nada' 'watchdog' 'ok'
        } else {
            Write-TLSay 'reconstruyendo el equipo desde el estado en disco...' 'watchdog' 'ok'

            Write-TLJson -Path $P.Usage -Object ([ordered]@{
                status = 'OK'; resumed_at = (Get-Date).ToString('o')
                resumed_by = 'watchdog'; consecutive_limit_hits = 0
            })

            $s = Read-TLState -P $P
            $s.loop_status = 'LOOPING'
            $s.usage.pause_reason = $null
            $s.usage.resume_after = $null
            Write-TLState -P $P -State $s
            Write-TLLog -P $P -Message 'watchdog externo reanudó el loop' -Role 'watchdog'

            $orch = Join-Path $P.Launch 'orchestrator.ps1'
            if (Test-Path $orch) {
                $roles = @()
                foreach ($a in $s.active_agents) { $roles += $a.role }
                $workers = @{}
                foreach ($r in $roles) {
                    $lf = Join-Path $P.Launch "$r.ps1"
                    if (Test-Path $lf) { $workers[$r] = $lf }
                }
                $opened = Start-TLPanes -P $P -OrchestratorLauncher $orch -WorkerLaunchers $workers -Roles $roles
                if (-not $opened) {
                    Start-TLWindows -P $P -OrchestratorLauncher $orch -WorkerLaunchers $workers -Roles $roles | Out-Null
                }
                Write-TLSay 'equipo relanzado · el loop continúa desde el estado en disco' 'watchdog' 'ok'
            } else {
                Write-TLSay 'no se encontró el lanzador del orquestador · relanza con /trueloop -Resume' 'watchdog' 'error'
            }
        }

        if ($Once) { break }
    }

    if ($Once) { break }
    Start-Sleep -Seconds 30

} while ($true)

Write-TLSay 'watchdog terminado' 'watchdog' 'dim'
