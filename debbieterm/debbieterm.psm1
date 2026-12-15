# modules\debbieterm\debbieterm.psm1
#
# DebbieTerm for Android, served by your own agent. The APK and its
# version.json live in an update folder the operator controls (a NAS folder
# on the LAN/tailnet, say); this module is the shopfront:
#
#   pane        current staged version, a QR code encoding the update-folder
#               address for the phone, an APK download button, setup form
#   routes      GET state, POST config, GET download (APK proxy with Range),
#               GET version.json (manifest proxy) under
#               /api/modules/debbieterm/
#   tool        debbieterm_status
#
# Why the phone still updates from the folder, not from these routes: core
# puts /api/modules/* behind the dashboard session gate, and the DebbieTerm
# updater deliberately sends no session cookie to its update source. So the
# QR code encodes the folder address (reachable on LAN/tailnet with no
# login, exactly like Eve's update folder), while the download button here
# proxies through the agent for a signed-in browser that may not reach the
# folder directly. If core ever grows a public-route allowlist for store
# apps, the phone could point at the agent instead; until then this split
# is honest and works.
#
# No operator defaults: the update-folder address ships empty and is set
# once in the pane (or DEBBIETERM_UPSTREAM_URL). http is accepted only for
# private/tailnet/local hosts, mirroring the phone app's own URL guard;
# https anywhere. No credentials, query or fragment in the address.

$script:AppRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
foreach ($helper in @('http.psm1', 'secrets.psm1')) {
    $helperPath = Join-Path $script:AppRoot $helper
    if (Test-Path -LiteralPath $helperPath) {
        Import-Module $helperPath -Force -DisableNameChecking -WarningAction SilentlyContinue
    }
}

function Get-DebbieTermConfigPath {
    if ($env:DEBBIETERM_CONFIG_PATH) { return [string]$env:DEBBIETERM_CONFIG_PATH }
    # Container mutable home, same convention as the curiosity app. The
    # folder check (not the file) matters on first save, before any config
    # exists; as a store app $script:AppRoot may be empty in this scope.
    if (Test-Path -LiteralPath '/data/data') { return '/data/data/debbieterm.json' }
    if ($script:AppRoot -and (Test-Path -LiteralPath (Join-Path $script:AppRoot 'secrets.psm1'))) {
        return (Join-Path (Join-Path $script:AppRoot 'data') 'debbieterm.json')
    }
    return (Join-Path $PSScriptRoot 'debbieterm.config.json')
}

function Read-DebbieTermConfigFile {
    $path = Get-DebbieTermConfigPath
    if (-not (Test-Path -LiteralPath $path)) { return [pscustomobject]@{} }
    try {
        $cfg = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        if ($cfg) { return $cfg }
    } catch {
        throw "debbieterm config at $path is unreadable ($($_.Exception.Message)); fix or delete it and save again from the pane"
    }
    return [pscustomobject]@{}
}

function Test-DebbieTermFolderUrl {
    # Returns the normalised folder URL (trailing slash) or throws with a
    # message the pane can show. Same rules as the phone app's guard.
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Url)
    $u = $Url.Trim()
    if (-not $u) { return '' }
    $uri = $null
    try { $uri = [uri]$u } catch { throw 'debbieterm: that is not a valid address' }
    if ($uri.Scheme -notin @('http', 'https')) { throw 'debbieterm: address must start with http:// or https://' }
    if ($uri.UserInfo) { throw 'debbieterm: no username/password in the address' }
    if ($uri.Query -or $uri.Fragment) { throw 'debbieterm: no ?query or #fragment in the folder address' }
    if ($uri.Scheme -eq 'http') {
        $h = $uri.Host.ToLowerInvariant()
        $private = $false
        if ($h -eq 'localhost' -or $h.EndsWith('.local') -or $h -notmatch '\.') { $private = $true }
        elseif ($h -match '^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$') {
            $a = [int]$Matches[1]; $b = [int]$Matches[2]
            if ($a -eq 10 -or $a -eq 127 -or ($a -eq 192 -and $b -eq 168) -or
                ($a -eq 172 -and $b -ge 16 -and $b -le 31) -or
                ($a -eq 100 -and $b -ge 64 -and $b -le 127) -or
                ($a -eq 169 -and $b -eq 254)) { $private = $true }
        }
        if (-not $private) { throw 'debbieterm: plain http is only for private/LAN/tailnet addresses - use https for anything public' }
    }
    if (-not $u.EndsWith('/')) { $u += '/' }
    return $u
}

function Get-DebbieTermSettings {
    $cfg = Read-DebbieTermConfigFile
    $upstream = if ($env:DEBBIETERM_UPSTREAM_URL) { [string]$env:DEBBIETERM_UPSTREAM_URL } else { [string]$cfg.upstream_url }
    $phone = [string]$cfg.phone_url
    try { $upstream = Test-DebbieTermFolderUrl $upstream } catch { $upstream = '' }
    try { $phone = Test-DebbieTermFolderUrl $phone } catch { $phone = '' }
    if (-not $phone) { $phone = $upstream }
    return [pscustomobject]@{
        UpstreamUrl = $upstream
        PhoneUrl    = $phone
        ConfigPath  = (Get-DebbieTermConfigPath)
    }
}

function Set-DebbieTermConfig {
    param([string]$UpstreamUrl = '', [string]$PhoneUrl = '')
    $upstream = Test-DebbieTermFolderUrl $UpstreamUrl
    $phone = Test-DebbieTermFolderUrl $PhoneUrl
    $path = Get-DebbieTermConfigPath
    $dir = Split-Path -Path $path -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $doc = [pscustomobject]@{ upstream_url = $upstream; phone_url = $phone }
    [System.IO.File]::WriteAllText($path, ($doc | ConvertTo-Json -Depth 4), [System.Text.UTF8Encoding]::new($false))
    if (-not $IsWindows) { try { & chmod 600 $path 2>$null | Out-Null } catch { } }
    return (Get-DebbieTermSettings)
}

function Get-DebbieTermManifest {
    # Fetches and validates <upstream>version.json. Returns $null with the
    # reason in Error when nothing is staged or the folder is unreachable -
    # the pane shows that honestly instead of a spinner forever.
    param([int]$TimeoutSec = 10)
    $s = Get-DebbieTermSettings
    if (-not $s.UpstreamUrl) {
        return [pscustomobject]@{ ok = $false; configured = $false; manifest = $null; error = 'No update folder set yet - paste its address in the pane and save.' }
    }
    try {
        $raw = Invoke-RestMethod -Method GET -Uri ($s.UpstreamUrl + 'version.json') -TimeoutSec $TimeoutSec -ErrorAction Stop
    } catch {
        $status = $null
        if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
        $msg = if ($status -eq 404) { 'Nothing staged yet: the folder has no version.json.' }
               elseif ($status) { "Update folder answered HTTP $status for version.json." }
               else { "Cannot reach the update folder ($($_.Exception.Message))." }
        return [pscustomobject]@{ ok = $false; configured = $true; manifest = $null; error = $msg }
    }
    $file = [string]$raw.file
    $sha = ([string]$raw.sha256).ToLowerInvariant()
    $valid = $false
    try {
        $valid = ([string]$raw.version) -and ([long]$raw.versionCode -gt 0) -and
                 ($file -match '^[A-Za-z0-9._-]+\.apk$') -and ([long]$raw.size -gt 0) -and
                 ($sha -match '^[0-9a-f]{64}$')
    } catch { $valid = $false }
    if (-not $valid) {
        return [pscustomobject]@{ ok = $false; configured = $true; manifest = $null; error = 'version.json is there but does not look like a DebbieTerm manifest (needs version, versionCode, file, size, sha256).' }
    }
    return [pscustomobject]@{
        ok         = $true
        configured = $true
        error      = ''
        manifest   = [pscustomobject]@{
            version     = [string]$raw.version
            versionCode = [long]$raw.versionCode
            file        = $file
            size        = [long]$raw.size
            sha256      = $sha
            notes       = [string]$raw.notes
        }
    }
}

function Get-DebbieTermState {
    $s = Get-DebbieTermSettings
    $m = Get-DebbieTermManifest
    return [pscustomobject]@{
        ok           = $true
        configured   = [bool]$s.UpstreamUrl
        upstream_url = $s.UpstreamUrl
        phone_url    = $s.PhoneUrl
        manifest     = $m.manifest
        error        = $m.error
    }
}

function Send-DebbieTermApkProxy {
    # Streams the staged APK from the update folder to this signed-in
    # browser, forwarding Range so a dropped download can resume. The
    # manifest decides the file name (bare .apk only, validated above), so
    # this route can never be aimed at anything else in the folder.
    param([Parameter(Mandatory)]$Ctx)
    $m = Get-DebbieTermManifest
    if (-not $m.ok) {
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $m.error }) 404
        return
    }
    $s = Get-DebbieTermSettings
    $req = [System.Net.HttpWebRequest]::Create($s.UpstreamUrl + $m.manifest.file)
    $req.Method = 'GET'
    $req.Timeout = 30000
    $req.ReadWriteTimeout = 120000
    $range = [string]$Ctx.Request.Headers['Range']
    if ($range -match '^bytes=\d*-\d*$' -and $range -ne 'bytes=-') {
        # Forward verbatim (validated shape only): covers open-ended and
        # suffix ranges without depending on AddRange overload quirks.
        try { $req.Headers.Add('Range', $range) } catch { }
    }
    $resp = $null
    try {
        try { $resp = $req.GetResponse() }
        catch [System.Net.WebException] {
            if ($_.Exception.Response) { $resp = $_.Exception.Response } else { throw }
        }
        $out = $Ctx.Response
        $out.StatusCode = [int]$resp.StatusCode
        $out.ContentType = 'application/vnd.android.package-archive'
        if ($resp.ContentLength -ge 0) { $out.ContentLength64 = $resp.ContentLength }
        $out.Headers.Add('Accept-Ranges', 'bytes')
        $out.Headers.Add('Content-Disposition', ('attachment; filename="' + $m.manifest.file + '"'))
        $contentRange = $resp.Headers['Content-Range']
        if ($contentRange) { $out.Headers.Add('Content-Range', $contentRange) }
        $stream = $resp.GetResponseStream()
        try { $stream.CopyTo($out.OutputStream, 65536) } finally { $stream.Dispose() }
        $out.Close()
    } catch {
        try { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = "debbieterm: download proxy failed ($($_.Exception.Message))" }) 502 } catch { }
    } finally {
        if ($resp) { $resp.Dispose() }
    }
}

# ---------------------------------------------------------------------------
# Agent tool
# ---------------------------------------------------------------------------
function Get-DebbieTermTools {
    @(
        [pscustomobject]@{
            name        = 'debbieterm_status'
            policy      = 'allow'
            description = 'Report the DebbieTerm Android app update folder this agent serves from and the version staged there (version, versionCode, size, notes), or that no folder is configured / nothing is staged yet. Read-only. Use when asked about getting or updating the phone app; the operator installs from the DebbieTerm pane QR code/download.'
            parameters  = @{ type = 'object'; properties = @{}; required = @() }
            handler     = 'Invoke-DebbieTermStatusTool'
        }
    )
}

function Invoke-DebbieTermStatusTool { param($A, $Job, $ArgsObj) return (Invoke-DebbieTermTool 'debbieterm_status' $ArgsObj) }

function Invoke-DebbieTermTool {
    param([string]$Name, $Arguments = @{})
    try {
        switch ($Name) {
            'debbieterm_status' {
                $state = Get-DebbieTermState
                if (-not $state.configured) {
                    return 'debbieterm: no update folder configured on this agent yet. The operator sets it in the DebbieTerm pane (Apps > DebbieTerm); nothing is shipped pre-filled.'
                }
                if (-not $state.manifest) {
                    return "debbieterm: update folder is $($state.upstream_url) but $($state.error)"
                }
                $mb = [Math]::Round($state.manifest.size / 1MB, 1)
                $notes = if ($state.manifest.notes) { " Notes: $($state.manifest.notes)" } else { '' }
                return "debbieterm: version $($state.manifest.version) (code $($state.manifest.versionCode), $mb MB) is staged at $($state.upstream_url). The operator gets it from the DebbieTerm pane QR code/download; the phone then updates itself from that folder.$notes"
            }
            default { return "debbieterm: unknown tool '$Name'." }
        }
    } catch {
        return "debbieterm: $($_.Exception.Message)"
    }
}

# ---------------------------------------------------------------------------
# Dashboard routes: /api/modules/debbieterm/*
# (behind the dashboard session gate in core - see header for why the
# phone itself talks to the folder, not to these routes)
# ---------------------------------------------------------------------------
function Invoke-ModuleRoute {
    param($S, $Ctx, [string]$Path, [string]$Method, $Body = $null)

    if ($Path -notlike '/api/modules/debbieterm/*') { return $false }
    $action = $Path.Substring('/api/modules/debbieterm/'.Length).Trim('/')

    try {
        switch ("$Method $action") {
            'GET state' {
                Send-JsonResponse $Ctx (Get-DebbieTermState)
                return $true
            }
            'POST config' {
                $saved = Set-DebbieTermConfig -UpstreamUrl ([string]$Body.upstream_url) -PhoneUrl ([string]$Body.phone_url)
                Send-JsonResponse $Ctx (Get-DebbieTermState)
                return $true
            }
            'GET version.json' {
                $m = Get-DebbieTermManifest
                if (-not $m.ok) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $m.error }) 404
                } else {
                    Send-JsonResponse $Ctx $m.manifest
                }
                return $true
            }
            'GET download' {
                Send-DebbieTermApkProxy $Ctx
                return $true
            }
            default {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'unknown debbieterm action' }) 404
                return $true
            }
        }
    } catch {
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        return $true
    }
}

Export-ModuleMember -Function @(
    'Get-DebbieTermConfigPath', 'Get-DebbieTermSettings', 'Set-DebbieTermConfig',
    'Test-DebbieTermFolderUrl', 'Get-DebbieTermManifest', 'Get-DebbieTermState',
    'Get-DebbieTermTools', 'Invoke-DebbieTermTool', 'Invoke-DebbieTermStatusTool',
    'Invoke-ModuleRoute'
)
