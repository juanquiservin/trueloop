#Requires -Version 5.1
<#
  TRUELOOP · install.ps1
  Instala TRUELOOP como skill global de Claude Code.

  Principios de instalación:
    · Nunca destruye configuración existente. Hace respaldo antes de tocar nada.
    · Los cambios en settings.json son ADITIVOS, con merge, nunca sobreescritura.
    · Se niega a instalar en un perfil de trabajo salvo que se fuerce explícitamente.

  Uso:
    pwsh -File install.ps1                              # autodetecta perfil personal
    pwsh -File install.ps1 -ConfigDir "$HOME\.claude"   # destino explícito
    pwsh -File install.ps1 -Project C:\dev\myapp        # además, copia local al proyecto
    pwsh -File install.ps1 -Uninstall
#>

[CmdletBinding()]
param(
    [string]$ConfigDir = '',
    [string]$Project   = '',
    [switch]$Uninstall,
    [switch]$Force
)

Set-StrictMode -Version 1.0
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

$SkillSrc  = Split-Path $PSScriptRoot -Parent
$Stamp     = (Get-Date).ToString('yyyyMMdd-HHmmss')

# Perfiles que NUNCA se tocan sin -Force explícito.
$BlockedProfiles = @('work', 'trabajo', 'corp', 'company', 'enterprise', 'office', 'business')

function Say { param([string]$m, [string]$c = 'Gray') Write-Host "  $m" -ForegroundColor $c }

Write-Host ''
Write-Host '  TRUELOOP · INSTALADOR' -ForegroundColor Cyan
Write-Host '  ────────────────────────────────────────────────────────────────' -ForegroundColor DarkGray

# ── 1 · Resolver destino ────────────────────────────────────────────────────
if (-not $ConfigDir) {
    if ($env:CLAUDE_CONFIG_DIR) {
        $ConfigDir = $env:CLAUDE_CONFIG_DIR
        Say "destino desde CLAUDE_CONFIG_DIR: $ConfigDir" 'DarkGray'
    } else {
        $candidates = @(
            (Join-Path $env:USERPROFILE '.claude-personal'),
            (Join-Path $env:USERPROFILE '.claude')
        ) | Where-Object { Test-Path $_ }
        if ($candidates.Count -gt 0) {
            $ConfigDir = $candidates[0]
            Say "destino autodetectado: $ConfigDir" 'DarkGray'
        } else {
            $ConfigDir = Join-Path $env:USERPROFILE '.claude'
            Say "no había perfil previo · se creará: $ConfigDir" 'Yellow'
        }
    }
}

$leaf = (Split-Path $ConfigDir -Leaf).ToLower()
foreach ($b in $BlockedProfiles) {
    if ($leaf -like "*$b*" -and -not $Force) {
        Write-Host ''
        Say "✖ '$leaf' parece un perfil de TRABAJO." 'Red'
        Say '  TRUELOOP no se instala ahí por defecto, para no mezclar perfiles.' 'Red'
        Say '  Si de verdad es lo que quieres, vuelve a correr con -Force.' 'Red'
        Write-Host ''
        exit 3
    }
}

$SkillsDir = Join-Path $ConfigDir 'skills'
$AgentsDir = Join-Path $ConfigDir 'agents'
$Settings  = Join-Path $ConfigDir 'settings.json'

$MainSkills = @('trueloop','trueloop-status','trueloop-say','trueloop-stop','trueloop-report','trueloop-council')

# ── Desinstalación ──────────────────────────────────────────────────────────
if ($Uninstall) {
    Say "desinstalando de $ConfigDir" 'Yellow'
    foreach ($s in $MainSkills) {
        $p = Join-Path $SkillsDir $s
        if (Test-Path $p) { Remove-Item $p -Recurse -Force; Say "eliminado skills/$s" 'DarkGray' }
    }
    foreach ($a in (Get-ChildItem $AgentsDir -Filter 'trueloop-*.md' -ErrorAction SilentlyContinue)) {
        Remove-Item $a.FullName -Force; Say "eliminado agents/$($a.Name)" 'DarkGray'
    }
    Write-Host ''
    Say '✔ TRUELOOP desinstalado.' 'Green'
    Say '  Tus respaldos de settings.json siguen ahí, y .trueloop/ de cada proyecto no se tocó.' 'DarkGray'
    Write-Host ''
    exit 0
}

# ── 2 · Respaldo ────────────────────────────────────────────────────────────
foreach ($d in @($ConfigDir, $SkillsDir, $AgentsDir)) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
}

if (Test-Path $Settings) {
    $bak = "$Settings.trueloop-backup-$Stamp"
    Copy-Item $Settings $bak -Force
    Say "respaldo de settings.json → $(Split-Path $bak -Leaf)" 'DarkGray'
}

$existing = Join-Path $SkillsDir 'trueloop'
if (Test-Path $existing) {
    $bak = Join-Path $SkillsDir "trueloop.backup-$Stamp"
    Move-Item $existing $bak -Force
    Say "instalación previa respaldada → $(Split-Path $bak -Leaf)" 'DarkGray'
}

# ── 3 · Copiar el skill principal ───────────────────────────────────────────
$dest = Join-Path $SkillsDir 'trueloop'
New-Item -ItemType Directory -Path $dest -Force | Out-Null

Copy-Item (Join-Path $SkillSrc 'SKILL.md') $dest -Force
foreach ($sub in @('references','scripts','templates')) {
    $src = Join-Path $SkillSrc $sub
    if (Test-Path $src) { Copy-Item $src $dest -Recurse -Force }
}
Say "instalado: skills/trueloop" 'Green'

# ── 4 · Skills de control ───────────────────────────────────────────────────
$ctlSrc = Join-Path $SkillSrc 'skills'
if (Test-Path $ctlSrc) {
    foreach ($s in (Get-ChildItem $ctlSrc -Directory)) {
        $d = Join-Path $SkillsDir $s.Name
        if (Test-Path $d) { Remove-Item $d -Recurse -Force }
        Copy-Item $s.FullName $SkillsDir -Recurse -Force
        Say "instalado: skills/$($s.Name)" 'Green'
    }
}

# ── 5 · Subagentes (mentalidades reutilizables) ─────────────────────────────
$agSrc = Join-Path $SkillSrc 'agents'
if (Test-Path $agSrc) {
    $n = 0
    foreach ($a in (Get-ChildItem $agSrc -Filter '*.md')) {
        Copy-Item $a.FullName (Join-Path $AgentsDir $a.Name) -Force
        $n++
    }
    Say "instalados: $n subagentes de mentalidad en agents/" 'Green'
}

# ── 6 · Merge aditivo de settings.json ──────────────────────────────────────
$cfg = $null
if (Test-Path $Settings) {
    try { $cfg = Get-Content $Settings -Raw -Encoding UTF8 | ConvertFrom-Json } catch {
        Say '⚠ settings.json no es JSON válido. No se toca. Revísalo a mano.' 'Yellow'
    }
}
if ($null -eq $cfg) { $cfg = [pscustomobject]@{} }

$changed = $false
if (-not ($cfg.PSObject.Properties.Name -contains 'env')) {
    Add-Member -InputObject $cfg -NotePropertyName 'env' -NotePropertyValue ([pscustomobject]@{}) -Force
    $changed = $true
}
# Agent Teams nativo: útil como plan B si algún día corre en WSL/tmux. No estorba en Windows.
if (-not ($cfg.env.PSObject.Properties.Name -contains 'CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS')) {
    Add-Member -InputObject $cfg.env -NotePropertyName 'CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS' -NotePropertyValue '1' -Force
    $changed = $true
    Say 'settings: habilitado CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS (aditivo)' 'DarkGray'
}

if ($changed) {
    ($cfg | ConvertTo-Json -Depth 20) | Set-Content -Path $Settings -Encoding UTF8
    Say 'settings.json actualizado (solo se agregaron claves; nada se sobreescribió)' 'Green'
} else {
    Say 'settings.json ya estaba bien · sin cambios' 'DarkGray'
}

# ── 7 · Copia local opcional al proyecto ────────────────────────────────────
if ($Project) {
    $Project = (Resolve-Path -LiteralPath $Project).Path
    $pSkills = Join-Path $Project '.claude/skills/trueloop'
    New-Item -ItemType Directory -Path $pSkills -Force | Out-Null
    Copy-Item (Join-Path $SkillSrc 'SKILL.md') $pSkills -Force
    foreach ($sub in @('references','scripts','templates')) {
        $src = Join-Path $SkillSrc $sub
        if (Test-Path $src) { Copy-Item $src $pSkills -Recurse -Force }
    }
    Say "copia versionada del skill en $Project\.claude\skills\trueloop" 'Green'
}

# ── 8 · Resumen ─────────────────────────────────────────────────────────────
Write-Host ''
Write-Host '  ✔ TRUELOOP INSTALADO' -ForegroundColor Green
Write-Host '  ────────────────────────────────────────────────────────────────' -ForegroundColor DarkGray
Say "perfil:    $ConfigDir" 'Gray'
Say "skills:    $($MainSkills -join ' · ')" 'Gray'
Write-Host ''
Say 'Comandos:' 'Cyan'
Say '  /trueloop <objetivo>   arranca el equipo y el loop' 'Gray'
Say '  /trueloop-status       fase, iteración, QA, blockers, gasto' 'Gray'
Say '  /trueloop-say  <msg>   feedback en vivo al equipo' 'Gray'
Say '  /trueloop-council      consejo de mentalidades para una decisión' 'Gray'
Say '  /trueloop-stop         parar limpio con checkpoint' 'Gray'
Say '  /trueloop-report       handoff final' 'Gray'
Write-Host ''
if ($env:CLAUDE_CONFIG_DIR -ne $ConfigDir) {
    Say '⚠ Recuerda abrir Claude Code con este perfil:' 'Yellow'
    Say "     `$env:CLAUDE_CONFIG_DIR = '$ConfigDir'; claude" 'Yellow'
    Write-Host ''
}
Say 'Reinicia Claude Code para que cargue los skills nuevos.' 'DarkGray'
Write-Host ''
