# theme.psm1 - a store app: the dashboard's look, as data
#
# A theme is one entry in themes.json: a map of CSS custom properties, an optional
# body background, optional extra rules, and two switches for the flourishes that
# need DOM. Adding a theme is editing that file; the picker, the stylesheet and the
# rails all read it, so they cannot disagree.
#
# Self-contained on purpose. The stylesheet, the mutants and their drawings are all
# served from this folder by the routes below, so installing the app is the whole
# installation - nothing is written into the dashboard's own assets\, and no core
# setting is involved. Uninstall it and the page falls back to its built-in look,
# because the two links the dashboard keeps are a 404 away from being no-ops.
#
# Routes (all under /api/modules/theme/):
#   GET  state        { active, themes[] } - the picker, and mutants.js
#   GET  theme.css    the active theme, emitted as CSS; the dashboard links it last
#                     in its head, so it wins without !important and without a
#                     flash of the default look first
#   GET  mutants.css  the tube styles, @imported by theme.css when a theme wants them
#   GET  mutants.js   builds the tubes as inline SVG
#   POST set          { id } - validated, then written next to the volume

$script:HttpModule = 'http.psm1'
foreach ($candidate in @((Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'http.psm1'), '/app/http.psm1')) {
    if (Test-Path -LiteralPath $candidate) { $script:HttpModule = $candidate; break }
}
if (Test-Path -LiteralPath $script:HttpModule) {
    Import-Module $script:HttpModule -Force -DisableNameChecking -WarningAction SilentlyContinue
}

function Get-ThemeStatePath {
    # The volume, not this folder. The store replaces the folder on an update, so a
    # choice kept inside it would be lost by the update that fixed it. /data is the
    # state root; the two-up fallback is only for running the package out of a
    # checkout where /data does not exist.
    $root = '/data'
    if (-not (Test-Path -LiteralPath $root)) {
        $root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
    }
    return (Join-Path $root 'theme.json')
}

function Get-ThemeFallback {
    return [pscustomobject]@{
        id          = 'midnight'
        label       = 'Midnight'
        description = 'The dashboard as it shipped.'
        swatch      = @('#070a11', '#22d3ee', '#a78bfa')
        vars        = $null
        body        = ''
        css         = ''
        mutants     = $false
        crt         = $false
    }
}

function Get-ThemeList {
    # Read every call: it is a small file, and "add a theme by editing themes.json
    # then reloading the page" is the whole point of it being data. A broken file
    # must not take the dashboard's look with it, so a parse failure falls back to
    # the built-in entry rather than throwing.
    $path = Join-Path $PSScriptRoot 'themes.json'
    $out = @()
    try {
        $raw = Get-Content -LiteralPath $path -Raw -ErrorAction Stop
        foreach ($t in @($raw | ConvertFrom-Json)) {
            if (-not $t -or -not $t.id) { continue }
            $out += [pscustomobject]@{
                id          = [string]$t.id
                label       = [string]$t.label
                description = [string]$t.description
                swatch      = [object[]]@($t.swatch)
                vars        = $t.vars
                body        = [string]$t.body
                css         = [string]$t.css
                mutants     = [bool]$t.mutants
                crt         = $t.crt
            }
        }
    } catch { }
    if (-not $out.Count) { $out = @(Get-ThemeFallback) }
    return ,$out
}

function Get-ThemeChoice {
    # The id the operator last picked, or '' when nothing has been chosen yet.
    $p = Get-ThemeStatePath
    try {
        if (Test-Path -LiteralPath $p -PathType Leaf) {
            $d = Get-Content -LiteralPath $p -Raw -ErrorAction Stop | ConvertFrom-Json
            if ($d -and $d.id) { return ([string]$d.id).Trim() }
        }
    } catch { }
    return ''
}

function Set-ThemeChoice {
    param([string]$Id)

    $p = Get-ThemeStatePath
    $dir = Split-Path $p -Parent
    try { if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) } } catch { }
    $doc = [pscustomobject]@{
        id      = $Id
        changed = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    }
    Set-Content -LiteralPath $p -Value ($doc | ConvertTo-Json -Compress) -Encoding utf8
    return $p
}

function Get-ThemeActive {
    # An unknown or blank choice is not an error: it means "the first theme", which
    # is the one that changes nothing. Deleting a theme that is in use therefore
    # cannot leave the dashboard unskinned or broken.
    $list = Get-ThemeList
    $want = Get-ThemeChoice
    if ($want) {
        foreach ($t in $list) { if ($t.id -eq $want) { return $t } }
    }
    return $list[0]
}

function Get-ThemeCss {
    $t = Get-ThemeActive
    $sb = New-Object System.Text.StringBuilder
    # The flourishes live in mutants.css, which this app serves itself. A theme that
    # asks for tubes or lines has to bring the stylesheet - the dashboard links only
    # theme.css. An @import has to come before any rule, so it is the first line.
    # Without it the tubes are unstyled SVG: full size, stacked in normal flow at the
    # bottom of the page.
    if ($t.mutants -or $t.crt) {
        [void]$sb.AppendLine('@import url("/api/modules/theme/mutants.css");')
    }
    [void]$sb.AppendLine('/* theme: ' + $t.id + ' - built from modules/theme/themes.json */')

    $vars = @{}
    if ($t.vars) {
        foreach ($p in $t.vars.PSObject.Properties) {
            $vars[$p.Name] = ([string]$p.Value) -replace '[\r\n]+', ' '
        }
    }
    if ($vars.Count) {
        [void]$sb.AppendLine(':root{')
        foreach ($k in $vars.Keys) { [void]$sb.AppendLine('  ' + $k + ':' + $vars[$k] + ';') }
        [void]$sb.AppendLine('}')
    }
    if ($t.body) {
        # No !important: a page that sets its own background should keep it. This rule
        # wins where it needs to because the link is later in the head.
        [void]$sb.AppendLine('body{background:' + ($t.body -replace '[\r\n]+', ' ') + ';background-attachment:fixed}')
    }
    if ($t.css) { [void]$sb.AppendLine($t.css) }
    return $sb.ToString()
}

function Send-ThemeAsset {
    # A file next to this module, served as itself. Keeping the CSS and the script
    # here rather than in the dashboard's assets\ is what makes the app installable
    # and removable without leaving anything behind.
    param($Ctx, [string]$Name, [string]$Type)

    $p = Join-Path $PSScriptRoot $Name
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) {
        Send-TextResponse $Ctx 404 'text/plain; charset=utf-8' ('no ' + $Name + ' in this app')
        return
    }
    try { $Ctx.Response.Headers.Add('Cache-Control', 'no-store') } catch { }
    Send-TextResponse $Ctx 200 $Type ([System.IO.File]::ReadAllText($p))
}

function Invoke-ModuleRoute {
    param($S, $Ctx, [string]$Path, [string]$Method, $Body = $null)

    if ($Path -notlike '/api/modules/theme/*') { return $false }
    $action = $Path.Substring('/api/modules/theme/'.Length).Trim('/').ToLowerInvariant()

    try {
        if ($Method -eq 'GET' -and $action -eq 'state') {
            $a = Get-ThemeActive
            # Assign first, then loop. Get-ThemeList returns the whole array as one
            # object (",$out"), so piping it into ForEach-Object hands the ARRAY to
            # the script block: every field comes back as a list of one and the picker
            # receives a single theme whose id is an array.
            $all = Get-ThemeList
            $list = @()
            foreach ($t in $all) {
                $list += [pscustomobject]@{
                    id          = $t.id
                    label       = $t.label
                    description = $t.description
                    swatch      = [object[]]$t.swatch
                    mutants     = [bool]$t.mutants
                    crt         = $t.crt
                    # Sent as well, so the picker can try a theme on this very page
                    # before saving it.
                    vars        = $t.vars
                    body        = $t.body
                    css         = $t.css
                }
            }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; active = $a; themes = [object[]]$list })
            return $true
        }

        if ($Method -eq 'GET' -and $action -eq 'theme.css') {
            $css = Get-ThemeCss
            try { $Ctx.Response.Headers.Add('Cache-Control', 'no-store') } catch { }
            Send-TextResponse $Ctx 200 'text/css; charset=utf-8' $css
            return $true
        }

        if ($Method -eq 'GET' -and $action -eq 'mutants.css') {
            Send-ThemeAsset $Ctx 'mutants.css' 'text/css; charset=utf-8'
            return $true
        }

        if ($Method -eq 'GET' -and $action -eq 'mutants.js') {
            Send-ThemeAsset $Ctx 'mutants.js' 'text/javascript; charset=utf-8'
            return $true
        }

        if ($Method -eq 'POST' -and $action -eq 'set') {
            $id = ([string]$Body.id).Trim()
            $known = $false
            foreach ($t in (Get-ThemeList)) { if ($t.id -eq $id) { $known = $true; break } }
            if (-not $known) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = ('there is no theme called "' + $id + '"') }) 400
                return $true
            }
            $file = Set-ThemeChoice $id
            Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok     = $true
                    file   = $file
                    active = (Get-ThemeActive)
                })
            return $true
        }

        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'unknown theme action' }) 404
        return $true
    } catch {
        try { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 500 } catch { }
        return $true
    }
}

Export-ModuleMember -Function @('Invoke-ModuleRoute', 'Get-ThemeList', 'Get-ThemeActive', 'Get-ThemeCss')
