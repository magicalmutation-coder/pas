# modules\harry-potter-pack\harry-potter-pack.psm1
#
# A store app whose product is a personality pack, not a tool. The cast itself
# is data in personality-packs\ - Get-PersonalityPacks scans
# modules\<app>\personality-packs, so installing this folder is enough for a
# new install. An install that already has a stored agent.personalities list
# needs the one-time merge below, which is why the manifest declares a
# syncFunction.

function Sync-HarryPotterPack {
    # Called by Invoke-FeatureSync at boot, after a settings save, after a
    # feature toggle and immediately after a store install. Idempotent: it only
    # adds names that are missing, and only saves when something changed.
    #
    # Reset-PersonalityPackCache and Update-PersonalityPacks are exported by
    # poweragent.psm1 (they originate in config.psm1). Without those exports a
    # nested feature module cannot see them, and the install would look like it
    # did nothing until the next restart.
    param($S)

    if (-not $S) { return $false }

    # A plain source checkout has this app folder but never ran
    # Import-FeatureAppPackage, so /assets/avatars does not have the drawings yet.
    # The store install copies them; doing it here as well makes the gallery work
    # on a fresh checkout and keeps a changed avatar current after an update.
    # It is a no-op once the file is there.
    try {
        $avSrc = Join-Path $PSScriptRoot 'avatars'
        $root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $avDest = Join-Path (Join-Path $root 'assets') 'avatars'
        if ((Test-Path -LiteralPath $avSrc) -and (Test-Path -LiteralPath (Split-Path -Parent $avDest))) {
            if (-not (Test-Path -LiteralPath $avDest)) { [void](New-Item -ItemType Directory -Path $avDest -Force) }
            foreach ($f in @(Get-ChildItem -LiteralPath $avSrc -Filter '*.svg' -File -ErrorAction SilentlyContinue)) {
                $to = Join-Path $avDest $f.Name
                $copy = $true
                if (Test-Path -LiteralPath $to) {
                    try { if ((Get-Item -LiteralPath $to).Length -eq $f.Length) { $copy = $false } } catch { }
                }
                if ($copy) { Copy-Item -LiteralPath $f.FullName -Destination $to -Force }
            }
        }
    } catch { }

    try { [void](Reset-PersonalityPackCache) } catch { }

    $changed = $false
    try { $changed = [bool](Update-PersonalityPacks $S) } catch { }

    if ($changed) {
        try { [void](Save-MonitorSettings $S) } catch { }
    }
    return $changed
}

Export-ModuleMember -Function @('Sync-HarryPotterPack', 'Remove-HarryPotterPack')

function Remove-HarryPotterPack {
    # Called by the App Store on removal (module.json "removeFunction").
    #
    # The cast is not only this folder: Sync-HarryPotterPack copied it into
    # agent.personalities, and jobs\personality-packs.json records the pack as
    # applied. Removing the folder alone would leave every character in the
    # personality list for ever - and leave the marker, so a reinstall would not
    # put them back. Both are cleaned here.
    #
    # Only entries whose prompt is byte-identical to the pack's are removed: a
    # character the operator edited, or one they wrote with the same name, is
    # theirs and survives.
    param($S)

    $note = @()
    $mine = @{}
    $ids = @()
    try {
        $packDir = Join-Path $PSScriptRoot 'personality-packs'
        foreach ($f in @(Get-ChildItem -LiteralPath $packDir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
            try { $doc = [System.IO.File]::ReadAllText($f.FullName) | ConvertFrom-Json } catch { continue }
            $id = ([string]$doc.id).Trim()
            if ($id) { $ids += ($id + '@' + [int]$doc.version) }
            foreach ($p in @($doc.personalities)) {
                $n = ([string]$p.name).Trim()
                $t = [string]$p.prompt
                if ($n -and $t) { $mine[$n] = $t }
            }
        }
    } catch { }

    if ($S -and $mine.Count) {
        try {
            $gone = [int](Remove-PersonalityPackEntries $S $mine)
            if ($gone -gt 0) { $note += ('' + $gone + ' character(s) removed') }
        } catch { $note += ('could not update the personality list: ' + $_.Exception.Message) }
    }

    # Forget the pack in the merge marker so a reinstall adds its cast again.
    try {
        $root = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
        $markerPath = Join-Path (Join-Path $root 'jobs') 'personality-packs.json'
        if ((Test-Path -LiteralPath $markerPath) -and $ids.Count) {
            $m = [System.IO.File]::ReadAllText($markerPath) | ConvertFrom-Json
            $applied = @($m.applied | Where-Object { $_ -and ($ids -notcontains [string]$_) })
            [System.IO.File]::WriteAllText($markerPath, (ConvertTo-Json -InputObject ([pscustomobject]@{ applied = @($applied) }) -Depth 4))
            $note += 'merge marker cleared'
        }
    } catch { }

    try { [void](Reset-PersonalityPackCache) } catch { }
    return ($note -join '; ')
}
