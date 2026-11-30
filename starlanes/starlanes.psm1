# modules\starlanes\starlanes.psm1
#
# Launcher for the StarLanes game that runs beside the agent as its own Docker
# stack (games/docker-compose.yml). The dashboard reads its health, and - when
# it has the game's owner credentials - logs in server-side and reads the
# galaxy snapshot, so the agent can answer "what is my ship doing" without a
# browser.
#
# The game keeps its own origin: its pages use absolute links (/login, /home),
# so the launcher embeds it in an iframe rather than proxying it under a path.

# A module is its own scope: http.psm1 must be imported here or Send-JsonResponse
# is not found when a route answers (and the caller only sees "no module handled
# that route").
$script:AppRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$script:HttpModule = Join-Path $script:AppRoot 'http.psm1'
if (Test-Path -LiteralPath $script:HttpModule) {
    Import-Module $script:HttpModule -Force -DisableNameChecking -WarningAction SilentlyContinue
}

$script:StatusUrl = 'http://host.docker.internal:3100/'

# One cached game session: the login cookie lasts 7 days, we refresh at 20 min
# so a restart of the game (which keeps its users, not its sessions) is picked
# up without every status call paying for a login.
$script:Sess = $null

# The galaxy snapshot is not cheap (the game ticks its world while building
# it), so a page refresh must not pay 3 seconds every time. Ten seconds is
# short enough that a move made in the game shows up while you are looking.
$script:Tel = $null
$script:TelAt = [datetime]::MinValue

# The game counts failed logins and locks an account after a few. A wrong or
# empty password must therefore be a quiet, remembered failure - not one login
# attempt per page refresh, which would lock the owner out of their own game.
$script:AuthFailAt = [datetime]::MinValue
$script:AuthFailWhy = ''

function Get-StarLanesUrl {
    # The URL the server side should use. host.docker.internal is the host as
    # seen from inside this container; the browser needs the host's own name,
    # which the page derives from window.location.
    $u = [string]$env:PA_STARLANES_URL
    if ($u) { return $u.TrimEnd('/') }
    return $script:StatusUrl.TrimEnd('/')
}

function Get-StarLanesCredentials {
    # The game's owner account. It is the same person as the dashboard's primary
    # user: STARLANES_ADMIN_USER seeds that name in the game, and these two
    # variables let the launcher log in as it. Defaults match the game's own
    # documented default so a home install works with no configuration.
    $user = [string]$env:PA_STARLANES_USER
    if (-not $user) { $user = 'owner' }
    # No fallback password on purpose. The game's default is 'admin', but a
    # wrong guess costs a failed-login strike against the owner's own account,
    # so an unset variable means "telemetry off", not "try the default".
    $pass = [string]$env:PA_STARLANES_PASS
    return [pscustomobject]@{ user = $user.Trim(); pass = $pass }
}

function Test-StarLanes {
    # One bounded probe. Returns status, how long it took, and the page title if
    # it answered with HTML - enough to tell "down" from "up but broken".
    $url = Get-StarLanesUrl
    $out = [pscustomobject]@{
        ok      = $false
        up      = $false
        url     = $url
        status  = 0
        ms      = 0
        title   = ''
        error   = ''
    }

    $client = $null
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromSeconds(5)
        $resp = $client.GetAsync($url).GetAwaiter().GetResult()
        $out.status = [int]$resp.StatusCode
        $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $out.up = ($out.status -ge 200 -and $out.status -lt 500)
        $m = [regex]::Match($body, '(?is)<title[^>]*>(.*?)</title>')
        if ($m.Success) { $out.title = [System.Net.WebUtility]::HtmlDecode($m.Groups[1].Value.Trim()) }
        $out.ok = $out.up
    } catch {
        $out.error = [string]$_.Exception.Message
    } finally {
        if ($client) { try { $client.Dispose() } catch { } }
        $sw.Stop()
        $out.ms = [int]$sw.ElapsedMilliseconds
    }
    return $out
}

function Connect-StarLanes {
    # POST /login as JSON (the login page does exactly this) and keep the
    # `starlanes=...` cookie. The cookie is HttpOnly, which is irrelevant here:
    # this is a server-side client, not a browser.
    $c = Get-StarLanesCredentials
    if (-not $c.pass) {
        return [pscustomobject]@{ ok = $false; error = 'telemetry is not configured - set PA_STARLANES_PASS to the game admin password' }
    }
    if ($script:AuthFailWhy -and (([datetime]::UtcNow) - $script:AuthFailAt).TotalSeconds -lt 60) {
        return [pscustomobject]@{ ok = $false; error = $script:AuthFailWhy }
    }

    $client = $null
    try {
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromSeconds(6)
        $json = @{ username = $c.user; password = $c.pass } | ConvertTo-Json -Compress
        $body = [System.Net.Http.StringContent]::new($json, [System.Text.Encoding]::UTF8, 'application/json')
        $resp = $client.PostAsync((Get-StarLanesUrl) + '/login', $body).GetAwaiter().GetResult()
        if (-not $resp.IsSuccessStatusCode) {
            $why = 'HTTP ' + [int]$resp.StatusCode
            if ([int]$resp.StatusCode -eq 401) {
                $why = 'the game rejected the login - PA_STARLANES_USER / PA_STARLANES_PASS do not match its admin account'
                $script:AuthFailWhy = $why
                $script:AuthFailAt = [datetime]::UtcNow
            }
            return [pscustomobject]@{ ok = $false; error = $why }
        }
        $script:AuthFailWhy = ''
        $raw = ''
        $vals = $null
        if ($resp.Headers.TryGetValues('Set-Cookie', [ref]$vals)) {
            foreach ($v in $vals) {
                if ([string]$v -match '^\s*starlanes=([^;]+)') { $raw = $Matches[1] }
            }
        }
        if (-not $raw) { return [pscustomobject]@{ ok = $false; error = 'login succeeded but no starlanes cookie came back' } }
        $script:Sess = @{ cookie = 'starlanes=' + $raw; at = [datetime]::UtcNow }
        return [pscustomobject]@{ ok = $true; user = $c.user }
    } catch {
        return [pscustomobject]@{ ok = $false; error = [string]$_.Exception.Message }
    } finally {
        if ($client) { try { $client.Dispose() } catch { } }
    }
}

function Invoke-StarLanesApi {
    # One authenticated GET against the game. Re-logs in once if the session is
    # missing, stale or refused, so callers never have to think about it.
    param([string]$Path)

    if (-not $script:Sess -or (([datetime]::UtcNow) - $script:Sess.at).TotalMinutes -gt 20) {
        $c = Connect-StarLanes
        if (-not $c.ok) { return [pscustomobject]@{ ok = $false; error = $c.error } }
    }

    $client = $null
    try {
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromSeconds(8)
        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, (Get-StarLanesUrl) + $Path)
        [void]$req.Headers.TryAddWithoutValidation('Cookie', $script:Sess.cookie)
        $resp = $client.SendAsync($req).GetAwaiter().GetResult()
        $text = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        if ([int]$resp.StatusCode -eq 401) {
            $script:Sess = $null
            return [pscustomobject]@{ ok = $false; error = 'the game refused the stored session (401)' }
        }
        if (-not $resp.IsSuccessStatusCode) { return [pscustomobject]@{ ok = $false; error = 'HTTP ' + [int]$resp.StatusCode } }
        return ($text | ConvertFrom-Json)
    } catch {
        return [pscustomobject]@{ ok = $false; error = [string]$_.Exception.Message }
    } finally {
        if ($client) { try { $client.Dispose() } catch { } }
    }
}

function Get-StarLanesTelemetry {
    # The galaxy snapshot as the agent needs it: my captain, every captain, and
    # the economy counters. All of it is the game's own /agent-snapshot payload
    # (players, economy, sectors, patrols, traffic, packs, outposts, kills); we
    # only pick out the logged-in captain so a small model does not have to.
    if ($script:Tel -and (([datetime]::UtcNow) - $script:TelAt).TotalSeconds -lt 10) {
        return $script:Tel
    }

    $c = Get-StarLanesCredentials
    $snap = Invoke-StarLanesApi '/api/games/trade/agent-snapshot'
    if (-not $snap -or -not $snap.ok) {
        $why = $(if ($snap) { $snap.error } else { 'no answer' })
        if ([string]$why -match 'no ship') { $why = 'the account exists but has no captain yet (open the game and create one)' }
        return [pscustomobject]@{ ok = $false; user = $c.user; error = $why }
    }

    $s = $snap.snapshot
    $players = @($s.players)
    $me = $players | Where-Object { [string]$_.username -eq $c.user } | Select-Object -First 1

    $captain = $null
    if ($me) {
        $captain = [pscustomobject]@{
            user      = [string]$me.username
            ship      = [string]$me.ship_name
            x         = [int]$me.x
            y         = [int]$me.y
            z         = [int]$me.z
            credits   = [int]$me.credits
            energy    = [int]$me.energy
            holdMax   = [int]$me.hold_max
            race      = [string]$me.race
            faction   = [string]$me.faction
            shipClass = [string]$me.ship_class
            wanted    = [int]$me.wanted
        }
    }

    $result = [pscustomobject]@{
        ok      = $true
        user    = $c.user
        captain = $captain
        galaxy  = [pscustomobject]@{
            players     = $players.Count
            sectors     = [int]$s.sectors
            traffic     = [int]$s.traffic
            packs       = [int]$s.packs
            patrols     = [int]$s.patrols
            outposts    = @($s.outposts).Count
            wrecks      = [int]$s.wrecks
            kills       = @($s.recentKills).Count
            circulating = [int]$s.economy.circulating
            banked      = [int]$s.economy.banked
        }
        captains = @($players | ForEach-Object {
            [pscustomobject]@{
                user    = [string]$_.username
                ship    = [string]$_.ship_name
                credits = [int]$_.credits
                at      = ('{0},{1},{2}' -f [int]$_.x, [int]$_.y, [int]$_.z)
            }
        })
        ms      = 0
    }
    $script:Tel = $result
    $script:TelAt = [datetime]::UtcNow
    return $result
}

function Get-StarLanesTools {
    @(
        [pscustomobject]@{
            name        = 'starlanes_status'
            policy      = 'allow'
            description = 'Check whether the StarLanes game beside the dashboard is up. Returns its URL, HTTP status, response time and page title, or the connection error. Read-only.'
            parameters  = @{
                type       = 'object'
                properties = @{}
                required   = @()
            }
            handler     = 'Invoke-StarLanesStatusTool'
        },
        [pscustomobject]@{
            name        = 'starlanes_captain'
            policy      = 'allow'
            description = 'Read the captain and galaxy telemetry from the StarLanes game: my ship, credits, energy, position, plus how many captains, sectors, patrols, packs and outposts exist and how many credits are circulating. Logs in server-side with the game owner account; read-only.'
            parameters  = @{
                type       = 'object'
                properties = @{}
                required   = @()
            }
            handler     = 'Invoke-StarLanesCaptainTool'
        }
    )
}

function Invoke-StarLanesStatusTool {
    param($A, $Job, $ArgsObj)

    $s = Test-StarLanes
    if ($s.up) {
        return ('StarLanes is up at ' + $s.url + ' (HTTP ' + $s.status + ', ' + $s.ms + ' ms' +
            $(if ($s.title) { ', "' + $s.title + '"' } else { '' }) + ').')
    }
    $why = $(if ($s.error) { $s.error } else { 'HTTP ' + $s.status })
    return ('StarLanes is not reachable at ' + $s.url + ' - ' + $why + '. Start it with: cd games && docker compose up -d')
}

function Invoke-StarLanesCaptainTool {
    param($A, $Job, $ArgsObj)

    $t = Get-StarLanesTelemetry
    if (-not $t.ok) { return ('No StarLanes telemetry: ' + $t.error) }
    if (-not $t.captain) {
        return ('StarLanes is up and ' + $t.user + ' has no captain yet. Open the game (Apps > StarLanes) and create one.')
    }
    $c = $t.captain
    $g = $t.galaxy
    $lines = @(
        ('Captain ' + $c.user + ' flies the "' + $c.ship + '" (' + $c.race + ', ' + $c.faction + ', ' + $c.shipClass + ') at sector ' + $c.x + ',' + $c.y + ',' + $c.z + '.'),
        ('Credits: ' + $c.credits + '. Energy: ' + $c.energy + '. Hold: ' + $c.holdMax + '. Wanted level: ' + $c.wanted + '.'),
        ('Galaxy: ' + $g.players + ' captains, ' + $g.sectors + ' charted sectors, ' + $g.patrols + ' patrols, ' + $g.packs + ' raider packs, ' + $g.outposts + ' outposts, ' + $g.kills + ' recent kills.'),
        ('Economy: ' + $g.circulating + ' credits in captains'' hands, ' + $g.banked + ' banked.')
    )
    if (@($t.captains).Count -gt 1) {
        $others = @($t.captains | Where-Object { [string]$_.user -ne $c.user } | ForEach-Object { $_.user + ' ("' + $_.ship + '", ' + $_.credits + 'cr at ' + $_.at + ')' })
        $lines += ('Other captains: ' + ($others -join '; ') + '.')
    }
    return ($lines -join ' ')
}

function Invoke-ModuleRoute {
    param($S, $Ctx, $Path, [string]$Method, $Body = $null)

    if ($Path -notlike '/api/modules/starlanes/*') { return $false }

    $action = $Path.Substring('/api/modules/starlanes/'.Length).Trim('/')

    if ($Method -eq 'GET' -and $action -eq 'status') {
        $s = Test-StarLanes
        # The page needs a URL its own browser can reach; it overrides the host
        # itself, so the server value is information, not the link.
        Send-JsonResponse $Ctx ([pscustomobject]@{
            ok     = [bool]$s.ok
            up     = [bool]$s.up
            url    = $s.url
            status = [int]$s.status
            ms     = [int]$s.ms
            title  = [string]$s.title
            error  = [string]$s.error
        })
        return $true
    }

    if ($Method -eq 'GET' -and $action -eq 'captain') {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $t = Get-StarLanesTelemetry
        $sw.Stop()
        $payload = [ordered]@{
            ok      = [bool]$t.ok
            user    = [string]$t.user
            ms      = [int]$sw.ElapsedMilliseconds
            error   = [string]$(if ($t.ok) { '' } else { $t.error })
            captain = $t.captain
            galaxy  = $t.galaxy
            captains = @($t.captains)
        }
        Send-JsonResponse $Ctx ([pscustomobject]$payload)
        return $true
    }

    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'unknown starlanes action' }) 404
    return $true
}

Export-ModuleMember -Function @(
    'Get-StarLanesTools', 'Invoke-StarLanesStatusTool', 'Invoke-StarLanesCaptainTool',
    'Invoke-ModuleRoute', 'Test-StarLanes', 'Get-StarLanesTelemetry', 'Connect-StarLanes'
)
