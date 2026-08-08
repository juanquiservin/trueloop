#Requires -Version 5.1
<#
  TRUELOOP · preflight.ps1
  Audita el entorno ANTES de lanzar nada. No modifica absolutamente nada.
#>

[CmdletBinding()]
param([string]$Project = (Get-Location).Path)

Set-StrictMode -Version 1.0
$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

function Row {
    param([string]$Item, [bool]$Ok, [string]$Detail, [switch]$WarnOnly)
    $mark = if ($Ok) { 'OK  ' } elseif ($WarnOnly) { 'WARN' } else { 'FALTA' }
    $col  = if ($Ok) { 'Green' } elseif ($WarnOnly) { 'Yellow' } else { 'Red' }
    Write-Host ("  {0,-6} {1,-26} {2}" -f $mark, $Item, $Detail) -ForegroundColor $col
}

Write-Host ''
Write-Host '  TRUELOOP · PREFLIGHT' -ForegroundColor Cyan
Write-Host '  ────────────────────────────────────────────────────────────────' -ForegroundColor DarkGray

# ── Entorno base ────────────────────────────────────────────────────────────
$psv = $PSVersionTable.PSVersion.ToString()
Row 'PowerShell' ($PSVersionTable.PSVersion.Major -ge 5) $psv
Row 'pwsh 7+' ([bool](Get-Command pwsh.exe -ErrorAction SilentlyContinue)) `
    $(if (Get-Command pwsh.exe -ErrorAction SilentlyContinue) { 'disponible' } else { 'se usará Windows PowerShell 5.1' }) -WarnOnly

$claude = Get-Command claude -ErrorAction SilentlyContinue
if ($claude) {
    $ver = (& $claude.Source --version 2>&1 | Select-Object -First 1)
    Row 'Claude Code' $true "$ver  ($($claude.Source))"
} else {
    Row 'Claude Code' $false 'no está en el PATH — instálalo antes de continuar'
}

$git = Get-Command git -ErrorAction SilentlyContinue
Row 'git' ([bool]$git) $(if ($git) { (& git --version) } else { 'sin git no hay checkpoints ni rollback' })

$wt = Get-Command wt.exe -ErrorAction SilentlyContinue
Row 'Windows Terminal' ([bool]$wt) `
    $(if ($wt) { 'paneles divididos disponibles' } else { 'se usarán ventanas independientes' }) -WarnOnly

# ── Configuración de Claude Code ────────────────────────────────────────────
Write-Host ''
Write-Host '  CONFIGURACIÓN DE CLAUDE CODE' -ForegroundColor Cyan
Write-Host '  ────────────────────────────────────────────────────────────────' -ForegroundColor DarkGray

$cfgEnv = $env:CLAUDE_CONFIG_DIR
Row 'CLAUDE_CONFIG_DIR' ([bool]$cfgEnv) $(if ($cfgEnv) { $cfgEnv } else { "sin definir → se usa $env:USERPROFILE\.claude" }) -WarnOnly

$found = @()
foreach ($d in (Get-ChildItem -Path $env:USERPROFILE -Directory -Filter '.claude*' -ErrorAction SilentlyContinue)) {
    $skills = Join-Path $d.FullName 'skills'
    $n = 0
    if (Test-Path $skills) { $n = (Get-ChildItem $skills -Directory -ErrorAction SilentlyContinue).Count }
    $found += [pscustomobject]@{ Name = $d.Name; Path = $d.FullName; Skills = $n }
}
foreach ($f in $found) {
    $tl = Test-Path (Join-Path $f.Path 'skills/trueloop/SKILL.md')
    $note = "$($f.Skills) skills" + $(if ($tl) { ' · TRUELOOP instalado' } else { '' })
    Write-Host ("  {0,-6} {1,-26} {2}" -f '·', $f.Name, $note) -ForegroundColor $(if ($tl) { 'Green' } else { 'DarkGray' })
}
if ($found.Count -gt 1) {
    Write-Host ''
    Write-Host '  ⚠  Hay más de un perfil de Claude Code en esta máquina.' -ForegroundColor Yellow
    Write-Host '     Confirma en cuál quieres instalar antes de continuar. No los mezcles.' -ForegroundColor Yellow
}

# ── Estado del proyecto ─────────────────────────────────────────────────────
Write-Host ''
Write-Host '  PROYECTO' -ForegroundColor Cyan
Write-Host '  ────────────────────────────────────────────────────────────────' -ForegroundColor DarkGray
Write-Host ("  ·      {0,-26} {1}" -f 'ruta', $Project) -ForegroundColor DarkGray

if ($git) {
    $inRepo = (& git -C $Project rev-parse --is-inside-work-tree 2>&1)
    if ($LASTEXITCODE -eq 0) {
        $branch = (& git -C $Project rev-parse --abbrev-ref HEAD 2>&1)
        $head   = (& git -C $Project rev-parse --short HEAD 2>&1)
        $dirty  = (& git -C $Project status --porcelain 2>&1)
        Row 'repositorio git' $true "rama $branch @ $head"
        if ([string]::IsNullOrWhiteSpace(($dirty -join ''))) {
            Row 'árbol de trabajo' $true 'limpio'
        } else {
            $n = @($dirty).Count
            Row 'árbol de trabajo' $false "$n archivos sin commitear — se guardarán con stash antes de tocar nada" -WarnOnly
        }
    } else {
        Row 'repositorio git' $false 'no es un repo — sin checkpoints ni rollback' -WarnOnly
    }
}

$tlDir = Join-Path $Project '.trueloop'
if (Test-Path (Join-Path $tlDir 'STATE.json')) {
    $st = Get-Content (Join-Path $tlDir 'STATE.json') -Raw | ConvertFrom-Json
    Write-Host ''
    Write-Host '  ⚠  YA EXISTE UN LOOP EN ESTE PROYECTO' -ForegroundColor Yellow
    Write-Host ("     estado: {0} · fase: {1} · iteración {2}/{3} · QA: {4}" -f `
        $st.loop_status, $st.current_phase, $st.current_iteration, $st.max_iterations, $st.qa_status) -ForegroundColor Yellow
    Write-Host ("     gasto: `${0:N2} de `${1:N2}" -f $st.usage.spent_usd, $st.usage.budget_usd) -ForegroundColor Yellow
    Write-Host '     → NO arranques de cero. Recuperación en frío desde HANDOFF.md.' -ForegroundColor Yellow
} else {
    Row '.trueloop/' $true 'sin estado previo — proyecto nuevo'
}

# ── Veredicto ───────────────────────────────────────────────────────────────
Write-Host ''
if (-not $claude) {
    Write-Host '  ✖ BLOQUEADO · falta Claude Code en el PATH' -ForegroundColor Red
} elseif (-not $git) {
    Write-Host '  ⚠ LISTO CON RESERVAS · sin git no hay checkpoints ni rollback' -ForegroundColor Yellow
} else {
    Write-Host '  ✔ LISTO PARA LANZAR' -ForegroundColor Green
}
Write-Host ''
