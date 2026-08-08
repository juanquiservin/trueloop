#Requires -Version 5.1
<#
  TRUELOOP · panes.ps1
  Abre los paneles visibles en Windows Terminal.

  Claude Code no ofrece paneles divididos nativos en Windows (tmux/iTerm2 solo),
  así que TRUELOOP los construye: cada panel es una sesión Claude Code
  independiente, con su propio contexto, coordinada por filesystem.
  El humano ve todo y puede leer cualquier panel en cualquier momento.
#>

Set-StrictMode -Version 1.0

function Get-TLShell {
    $pwshCmd = Get-Command pwsh.exe -ErrorAction SilentlyContinue
    if ($pwshCmd) { return $pwshCmd.Source }
    return (Get-Command powershell.exe).Source
}

function New-TLLaunchers {
    <#
      Genera un lanzador por rol en .trueloop/launch/.
      Baked-in los parámetros para que la línea de comandos de wt quede simple
      y no dependa de escapes frágiles.
    #>
    param(
        [Parameter(Mandatory)]$P,
        [Parameter(Mandatory)][string]$SkillDir,
        [Parameter(Mandatory)][string[]]$Roles,
        [string]$ConfigDir
    )

    $workerPs = Join-Path $SkillDir 'scripts/worker.ps1'
    $created  = @{}

    foreach ($role in $Roles) {
        $file = Join-Path $P.Launch "$role.ps1"
        $lines = @(
            '# TRUELOOP launcher · generado automáticamente. No editar a mano.'
            '$ErrorActionPreference = ''Continue'''
        )
        if ($ConfigDir) { $lines += ('$env:CLAUDE_CONFIG_DIR = ''{0}''' -f $ConfigDir) }
        $lines += @(
            ('Set-Location -LiteralPath ''{0}''' -f $P.Project)
            ('& ''{0}'' -Project ''{1}'' -Role ''{2}'' -SkillDir ''{3}''' -f $workerPs, $P.Project, $role, $SkillDir)
            'Write-Host ""'
            'Write-Host "  · worker terminado · esta ventana se puede cerrar ·" -ForegroundColor DarkGray'
        )
        Set-Content -Path $file -Value $lines -Encoding UTF8
        $created[$role] = $file
    }
    return $created
}

function New-TLOrchestratorLauncher {
    param(
        [Parameter(Mandatory)]$P,
        [Parameter(Mandatory)][string]$SkillDir,
        [Parameter(Mandatory)][hashtable]$Params,
        [string]$ConfigDir
    )
    $file  = Join-Path $P.Launch 'orchestrator.ps1'
    $orch  = Join-Path $SkillDir 'scripts/trueloop.ps1'

    $argText = ''
    foreach ($k in $Params.Keys) {
        $v = $Params[$k]
        if ($v -is [bool]) { if ($v) { $argText += " -$k" } }
        elseif ($null -ne $v -and "$v" -ne '') { $argText += (" -{0} '{1}'" -f $k, ("$v" -replace "'", "''")) }
    }

    $lines = @(
        '# TRUELOOP orchestrator launcher · generado automáticamente.'
        '$ErrorActionPreference = ''Continue'''
    )
    if ($ConfigDir) { $lines += ('$env:CLAUDE_CONFIG_DIR = ''{0}''' -f $ConfigDir) }
    $lines += @(
        ('Set-Location -LiteralPath ''{0}''' -f $P.Project)
        ('& ''{0}''{1} -Engine' -f $orch, $argText)
        'Write-Host ""'
        'Write-Host "  · loop terminado · revisa /trueloop-report ·" -ForegroundColor DarkGray'
    )
    Set-Content -Path $file -Value $lines -Encoding UTF8
    return $file
}

function Get-TLPaneLayout {
    <#
      Secuencia de subcomandos de wt para N paneles.
      Índice 0 = orquestador (arriba-izquierda), el resto son workers.
    #>
    param([int]$Count)
    switch ($Count) {
        1 { return @() }
        2 { return @('split-pane -V') }
        3 { return @('split-pane -V', 'split-pane -H') }
        4 { return @('split-pane -V', 'split-pane -H', 'move-focus left', 'split-pane -H') }
        5 { return @('split-pane -V', 'split-pane -H', 'move-focus left', 'split-pane -H', 'move-focus right', 'split-pane -H') }
        6 { return @('split-pane -V', 'split-pane -H', 'split-pane -H', 'move-focus left', 'split-pane -H', 'split-pane -H') }
        default {
            $seq = @('split-pane -V')
            for ($i = 2; $i -lt $Count; $i++) { $seq += 'split-pane' }
            return $seq
        }
    }
}

function Start-TLPanes {
    <#
      Abre una ventana de Windows Terminal con un panel por agente.
      Devuelve $true si lo logró; $false si hay que usar el fallback.
    #>
    param(
        [Parameter(Mandatory)]$P,
        [Parameter(Mandatory)][string]$OrchestratorLauncher,
        [Parameter(Mandatory)][hashtable]$WorkerLaunchers,
        [Parameter(Mandatory)][string[]]$Roles,
        [string]$WindowTitle = 'TRUELOOP'
    )

    $wt = Get-Command wt.exe -ErrorAction SilentlyContinue
    if (-not $wt) { return $false }

    $shell = Get-TLShell
    $dir   = $P.Project

    $panes = @()
    $panes += [pscustomobject]@{ Title = 'TL·orchestrator'; Script = $OrchestratorLauncher }
    foreach ($r in $Roles) {
        if ($WorkerLaunchers.ContainsKey($r)) {
            $panes += [pscustomobject]@{ Title = "TL·$r"; Script = $WorkerLaunchers[$r] }
        }
    }

    $layout = Get-TLPaneLayout -Count $panes.Count

    function _cmd([string]$script) {
        '"{0}" -NoLogo -NoExit -ExecutionPolicy Bypass -File "{1}"' -f $shell, $script
    }

    $parts = New-Object System.Collections.Generic.List[string]
    $parts.Add(('new-tab --title "{0}" -d "{1}" {2}' -f $panes[0].Title, $dir, (_cmd $panes[0].Script)))

    $paneIdx = 1
    foreach ($step in $layout) {
        if ($step -like 'move-focus*') { $parts.Add($step); continue }
        if ($paneIdx -ge $panes.Count) { break }
        $parts.Add(('{0} --title "{1}" -d "{2}" {3}' -f $step, $panes[$paneIdx].Title, $dir, (_cmd $panes[$paneIdx].Script)))
        $paneIdx++
    }

    $argLine = ($parts -join ' ; ')

    try {
        Start-Process -FilePath $wt.Source -ArgumentList $argLine | Out-Null
        return $true
    } catch {
        Write-Warning "No se pudo abrir Windows Terminal: $($_.Exception.Message)"
        return $false
    }
}

function Start-TLWindows {
    <# Fallback: una ventana independiente por agente. Menos bonito, igual de funcional. #>
    param(
        [Parameter(Mandatory)]$P,
        [Parameter(Mandatory)][string]$OrchestratorLauncher,
        [Parameter(Mandatory)][hashtable]$WorkerLaunchers,
        [Parameter(Mandatory)][string[]]$Roles
    )
    $shell = Get-TLShell
    foreach ($r in $Roles) {
        if (-not $WorkerLaunchers.ContainsKey($r)) { continue }
        Start-Process -FilePath $shell `
            -ArgumentList @('-NoLogo','-NoExit','-ExecutionPolicy','Bypass','-File', $WorkerLaunchers[$r]) `
            -WorkingDirectory $P.Project | Out-Null
        Start-Sleep -Milliseconds 300
    }
    Start-Process -FilePath $shell `
        -ArgumentList @('-NoLogo','-NoExit','-ExecutionPolicy','Bypass','-File', $OrchestratorLauncher) `
        -WorkingDirectory $P.Project | Out-Null
    return $true
}
