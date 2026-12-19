<#
.SYNOPSIS
    Regenerates editor reference data (redist/Bases) from the Bylins engine sources.

.DESCRIPTION
    BZEditor ships its reference tables (redist/Bases/*.bb) next to the exe, so the
    editor runs without the engine present. A few of those tables are derived from the
    engine's own configuration and are kept in sync with this script rather than by
    mounting the engine as a git submodule: the engine repo is large, it is not needed
    at runtime, and the data has to be bundled into the artifact regardless. Re-run this
    whenever the engine's spell or feat data changes.

    The script reads the engine files from a git ref (the engine's main branch by
    default) with `git show`, so it is independent of whichever branch the engine
    checkout happens to have on disk and never touches that working tree. Unless
    -NoFetch is given it first fetches the branch so the data is current.

    What it produces:
      * Spells_Mob.bb        - the mob-spell list, grouped by magic school (issue #15).
                               Schools come from spells.xml <spell element="kXxx">;
                               the engine id is mapped to the Russian spell name through
                               messages/ru/spell_msg.xml, then joined to the existing
                               spell list by that name.
      * Feat_Descriptions.bb - feat id -> help text (issue #17), extracted from the
                               engine feat help file and stripped of MUD markup.
                               Newlines are stored as the literal two characters \n and
                               restored by the editor when it builds the tooltip.

    Both files are written UTF-8 (with BOM), matching the other bundled Bases files.

.PARAMETER EnginePath
    Path to a checkout of bylins/mud. The engine is read-only here; nothing is written
    to it and its working tree / checked-out branch are not touched.

.PARAMETER Remote
    Engine git remote to read from. Default 'origin'.

.PARAMETER Branch
    Engine branch to read from. Default 'master'.

.PARAMETER NoFetch
    Skip fetching the branch first (use whatever the remote-tracking ref already points
    at).

.EXAMPLE
    pwsh tools/sync-engine-reference.ps1 -EnginePath C:\dev\c++\mud
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)] [string] $EnginePath,
    [string] $Remote = 'origin',
    [string] $Branch = 'master',
    [switch] $NoFetch
)

$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
$basesDir = Join-Path $repoRoot 'redist\Bases'
$ref      = "$Remote/$Branch"

if (-not $NoFetch) {
    Write-Host "Fetching $Remote $Branch ..."
    & git -C $EnginePath fetch $Remote $Branch | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "git fetch $Remote $Branch failed" }
}

# Read a file from the engine ref as raw bytes (binary-safe: avoids PowerShell's
# console re-encoding of native command output), then decode UTF-8 (falling back to
# koi8-r for older refs) and strip a leading BOM.
function Get-EngineText([string] $relPath) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName               = 'git'
    $psi.Arguments              = "-C `"$EnginePath`" show `"${ref}:${relPath}`""
    $psi.UseShellExecute        = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $p  = [System.Diagnostics.Process]::Start($psi)
    $ms = New-Object System.IO.MemoryStream
    $p.StandardOutput.BaseStream.CopyTo($ms)
    $err = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    if ($p.ExitCode -ne 0) { throw "git show ${ref}:${relPath} failed: $err" }
    $bytes = $ms.ToArray()
    try {
        $u = New-Object System.Text.UTF8Encoding($false, $true)   # throw on invalid
        $text = $u.GetString($bytes)
    } catch {
        $text = ([System.Text.Encoding]::GetEncoding('koi8-r')).GetString($bytes)
    }
    return $text.TrimStart([char]0xFEFF)
}

$utf8bom = New-Object System.Text.UTF8Encoding($true)   # with BOM, like the other .bb files

function Normalize-Name([string] $s) {
    # lower-case + collapse punctuation/whitespace, so "любимое оружие: нож" (editor)
    # matches "любимое оружие нож" (engine) and the odd mid-word capitals in Feats.bb.
    return ([regex]::Replace($s.Trim().ToLowerInvariant(), '[\s:,.;!?"'']+', ' ')).Trim()
}

function Read-BbRows([string] $fileName) {
    # yields id/name pairs from a flat "id<TAB>name" .bb, skipping comments/headers
    $rows = @()
    foreach ($line in [System.IO.File]::ReadAllLines((Join-Path $basesDir $fileName), $utf8bom)) {
        if ($line -match '^\s*$' -or $line.StartsWith('*')) { continue }
        $parts = $line -split "`t", 2
        if ($parts.Count -lt 2) { continue }
        $id = $parts[0].Trim(); $name = $parts[1].Trim()
        if ($id -notmatch '^\d+$') { continue }
        $rows += [pscustomobject]@{ Id = $id; Name = $name }
    }
    return $rows
}

# ---------------------------------------------------------------------------
# #15  Spells_Mob.bb grouped by magic school
# ---------------------------------------------------------------------------

# engine element -> Russian school label, plus a stable display order
$schoolLabel = @{
    'kLight' = 'Свет'; 'kDark' = 'Тьма'; 'kMind' = 'Разум'; 'kTypeMind' = 'Разум'
    'kLife'  = 'Жизнь'; 'kFire' = 'Огонь'; 'kWater' = 'Вода'; 'kAir' = 'Воздух'; 'kEarth' = 'Земля'
}
$schoolOrder = @('Свет', 'Тьма', 'Разум', 'Жизнь', 'Огонь', 'Вода', 'Воздух', 'Земля', 'Прочее')

# kXxx -> element, from spells.xml
$spellsXml = Get-EngineText 'lib/cfg/spells.xml'
$idToSchool = @{}
foreach ($m in [regex]::Matches($spellsXml, '<spell\s+id="(?<id>[^"]*)"\s+element="(?<el>[^"]*)"')) {
    $el = $m.Groups['el'].Value
    $idToSchool[$m.Groups['id'].Value] = if ($schoolLabel.ContainsKey($el)) { $schoolLabel[$el] } else { 'Прочее' }
}

# normalized Russian name -> school, via messages/ru/spell_msg.xml (<msg_sheaf id><name val>)
$spellMsg = Get-EngineText 'lib/cfg/messages/ru/spell_msg.xml'
$nameToSchool = @{}
foreach ($m in [regex]::Matches($spellMsg, '<msg_sheaf\s+id="(?<id>[^"]*)"\s*>\s*<name\s+val="(?<rus>[^"]*)"')) {
    $id = $m.Groups['id'].Value
    if (-not $idToSchool.ContainsKey($id)) { continue }
    $rus = Normalize-Name $m.Groups['rus'].Value
    if (-not $nameToSchool.ContainsKey($rus)) { $nameToSchool[$rus] = $idToSchool[$id] }
}

# read the current flat spell list and regroup it
$spellRows = Read-BbRows 'Spells_Mob.bb'
foreach ($r in $spellRows) {
    $school = $nameToSchool[(Normalize-Name $r.Name)]
    $r | Add-Member -NotePropertyName School -NotePropertyValue ($(if ($school) { $school } else { 'Прочее' }))
}

$sb = New-Object System.Text.StringBuilder
[void]$sb.AppendLine('* Mob spell list grouped by magic school (issue #15).')
[void]$sb.AppendLine("* Generated by tools/sync-engine-reference.ps1 from the engine ($ref): spells.xml + messages/ru/spell_msg.xml.")
foreach ($school in $schoolOrder) {
    $inSchool = $spellRows | Where-Object { $_.School -eq $school }
    if (-not $inSchool) { continue }
    [void]$sb.AppendLine("G`t$school")
    foreach ($r in $inSchool) { [void]$sb.AppendLine("$($r.Id)`t$($r.Name)") }
}
[System.IO.File]::WriteAllText((Join-Path $basesDir 'Spells_Mob.bb'), $sb.ToString(), $utf8bom)
$matchedSpells = ($spellRows | Where-Object { $_.School -ne 'Прочее' }).Count
Write-Host ("Spells_Mob.bb: {0} spells, {1} assigned a school, {2} in Прочее." -f `
    $spellRows.Count, $matchedSpells, ($spellRows.Count - $matchedSpells))

# ---------------------------------------------------------------------------
# #17  Feat_Descriptions.bb  (feat id -> help text)
# ---------------------------------------------------------------------------

$hlpText = Get-EngineText 'lib/help/feats.hlp'
$entries = $hlpText -split "(?m)^#\s*$"
$helpByName = @{}
foreach ($entry in $entries) {
    $nameMatch = [regex]::Match($entry, 'Способность:\s*\$COLORG(?<n>.+?)\$COLORn')
    if (-not $nameMatch.Success) { continue }
    $featName = Normalize-Name $nameMatch.Groups['n'].Value

    $paragraphs = @(); $cur = @(); $seenTitle = $false
    foreach ($ln in ($entry -split "`r?`n")) {
        $t = $ln.Trim()
        if ($t -match '^\+[-+]*\+$') {                       # box border -> paragraph boundary
            if ($cur.Count) { $paragraphs += ($cur -join ' '); $cur = @() }
            continue
        }
        if ($t -notmatch '^\|.*\|?$') { continue }           # only boxed content lines
        $body = $t.Trim('|').Trim()
        if (-not $seenTitle -and $body -match '^Способность:') { $seenTitle = $true; continue }
        if ($body) { $cur += $body }
    }
    if ($cur.Count) { $paragraphs += ($cur -join ' ') }

    $desc = ($paragraphs -join "\n")
    $desc = [regex]::Replace($desc, '\$COLOR[A-Za-z]', '')   # strip $COLORx markup
    $desc = [regex]::Replace($desc, '&[A-Za-z]', '')         # strip &x markup
    $desc = [regex]::Replace($desc, ' {2,}', ' ').Trim()
    if ($desc) { $helpByName[$featName] = $desc }
}

$sb = New-Object System.Text.StringBuilder
[void]$sb.AppendLine('* Feat descriptions (issue #17), extracted from the engine help.')
[void]$sb.AppendLine("* Generated by tools/sync-engine-reference.ps1 from the engine ($ref): lib/help/feats.hlp. Newlines are stored as \n.")
$written = 0; $total = 0
foreach ($r in (Read-BbRows 'Feats.bb')) {
    $total++
    $desc = $helpByName[(Normalize-Name $r.Name)]
    if ($desc) { [void]$sb.AppendLine("$($r.Id)`t$desc"); $written++ }
}
[System.IO.File]::WriteAllText((Join-Path $basesDir 'Feat_Descriptions.bb'), $sb.ToString(), $utf8bom)
Write-Host ("Feat_Descriptions.bb: {0} of {1} feats have engine help text." -f $written, $total)
