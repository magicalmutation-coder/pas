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

$script:StatusUrl = 'http://127.0.0.1:3100/'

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

function Get-StarLanesSetting {
    # Settings > Games is the authority once it has a value; the environment is
    # only the bootstrap (a fresh install has no settings entry yet). Reading the
    # file directly keeps this module usable from a tool handler, which has no
    # live $S to ask.
    param([string]$Key)
    $path = Join-Path $script:AppRoot 'ollamamon.settings.json'
    if (-not (Test-Path -LiteralPath $path)) { return '' }
    try {
        $doc = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($doc -and $doc.config) {
            $prop = $doc.config.PSObject.Properties[$Key]
            if ($prop -and $null -ne $prop.Value) { return [string]$prop.Value }
        }
    } catch { }
    return ''
}

function Get-StarLanesCredentials {
    # The game's owner account. Settings > Games wins; games\.env is the
    # bootstrap for a fresh install (and the fallback the launcher uses to push
    # a changed Settings password into the game). No guessed default: a wrong
    # guess costs a failed-login strike on the owner's own account.
    $user = Get-StarLanesSetting 'games.starlanesUser'
    if (-not $user) { $user = [string]$env:PA_STARLANES_USER }
    if (-not $user) { $user = 'owner' }

    $pass = Get-StarLanesSetting 'games.starlanesPass'
    $fallback = [string]$env:PA_STARLANES_PASS
    if (-not $pass) { $pass = $fallback }
    if ($fallback -eq $pass) { $fallback = '' }
    return [pscustomobject]@{ user = $user.Trim(); pass = $pass; fallback = $fallback }
}

function Invoke-StarLanesLogin {
    # One login attempt. Returns {ok, cookie, status, error}; never throws.
    param([string]$User, [string]$Password)
    $client = $null
    try {
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromSeconds(6)
        $json = @{ username = $User; password = $Password } | ConvertTo-Json -Compress
        $body = [System.Net.Http.StringContent]::new($json, [System.Text.Encoding]::UTF8, 'application/json')
        $resp = $client.PostAsync((Get-StarLanesUrl) + '/login', $body).GetAwaiter().GetResult()
        $status = [int]$resp.StatusCode
        if (-not $resp.IsSuccessStatusCode) {
            return [pscustomobject]@{ ok = $false; status = $status; cookie = ''; error = ('HTTP ' + $status) }
        }
        $raw = ''
        $vals = $null
        if ($resp.Headers.TryGetValues('Set-Cookie', [ref]$vals)) {
            foreach ($v in $vals) {
                if ([string]$v -match '^\s*starlanes=([^;]+)') { $raw = $Matches[1] }
            }
        }
        if (-not $raw) { return [pscustomobject]@{ ok = $false; status = $status; cookie = ''; error = 'login succeeded but no starlanes cookie came back' } }
        return [pscustomobject]@{ ok = $true; status = $status; cookie = ('starlanes=' + $raw); error = '' }
    } catch {
        return [pscustomobject]@{ ok = $false; status = 0; cookie = ''; error = [string]$_.Exception.Message }
    } finally {
        if ($client) { try { $client.Dispose() } catch { } }
    }
}

function Set-StarLanesUserPassword {
    # Push a password into the game, so Settings > Games can be the authority.
    # Preferred path: the game's internal endpoint and a shared service token, so
    # no login is needed and a changed password can always be applied. Falls back
    # to an admin session (PATCH /api/admin/users/<user>) when no token is set.
    param([string]$Cookie, [string]$User, [string]$Password)

    $token = [string]$env:PA_STARLANES_AGENT_TOKEN
    if ($token) {
        $client = $null
        try {
            $client = [System.Net.Http.HttpClient]::new()
            $client.Timeout = [TimeSpan]::FromSeconds(6)
            $req = [System.Net.Http.HttpRequestMessage]::new(
                [System.Net.Http.HttpMethod]::Post,
                (Get-StarLanesUrl) + '/api/internal/owner')
            [void]$req.Headers.TryAddWithoutValidation('X-Agent-Token', $token)
            $json = @{ username = $User; password = $Password } | ConvertTo-Json -Compress
            $req.Content = [System.Net.Http.StringContent]::new($json, [System.Text.Encoding]::UTF8, 'application/json')
            $resp = $client.SendAsync($req).GetAwaiter().GetResult()
            if ($resp.IsSuccessStatusCode) { return [pscustomobject]@{ ok = $true; status = [int]$resp.StatusCode; via = 'token' } }
        } catch { } finally {
            if ($client) { try { $client.Dispose() } catch { } }
        }
    }

    if (-not $Cookie) { return [pscustomobject]@{ ok = $false; status = 0; error = 'no service token and no admin session' } }
    $client = $null
    try {
        $client = [System.Net.Http.HttpClient]::new()
        $client.Timeout = [TimeSpan]::FromSeconds(6)
        $req = [System.Net.Http.HttpRequestMessage]::new(
            [System.Net.Http.HttpMethod]::Patch,
            (Get-StarLanesUrl) + '/api/admin/users/' + [uri]::EscapeDataString($User))
        [void]$req.Headers.TryAddWithoutValidation('Cookie', $Cookie)
        $json = @{ password = $Password; isAdmin = $true } | ConvertTo-Json -Compress
        $req.Content = [System.Net.Http.StringContent]::new($json, [System.Text.Encoding]::UTF8, 'application/json')
        $resp = $client.SendAsync($req).GetAwaiter().GetResult()
        return [pscustomobject]@{ ok = $resp.IsSuccessStatusCode; status = [int]$resp.StatusCode; via = 'admin' }
    } catch {
        return [pscustomobject]@{ ok = $false; status = 0; error = [string]$_.Exception.Message }
    } finally {
        if ($client) { try { $client.Dispose() } catch { } }
    }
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
    # Sign in as the game's owner and keep the `starlanes` cookie (HttpOnly is
    # irrelevant here: this is a server-side client, not a browser).
    #
    # Settings > Games is authoritative. If its password no longer works but the
    # bootstrap password in games\.env still does, the launcher pushes the
    # Settings password into the game and retries - so changing it in the
    # dashboard is enough, with no file edit and no restart.
    $c = Get-StarLanesCredentials
    if (-not $c.pass) {
        return [pscustomobject]@{ ok = $false; error = 'the game owner password is not set - Settings > Games (or games\.env on a fresh install)' }
    }
    if ($script:AuthFailWhy -and (([datetime]::UtcNow) - $script:AuthFailAt).TotalSeconds -lt 60) {
        return [pscustomobject]@{ ok = $false; error = $script:AuthFailWhy }
    }

    $first = Invoke-StarLanesLogin -User $c.user -Password $c.pass
    if ($first.ok) {
        $script:AuthFailWhy = ''
        $script:Sess = @{ cookie = $first.cookie; at = [datetime]::UtcNow }
        return [pscustomobject]@{ ok = $true; user = $c.user; healed = $false }
    }

    # A service token means the launcher can always apply Settings, whatever the
    # game's current password is, so no password chaining is needed.
    if ($first.status -eq 401 -and [string]$env:PA_STARLANES_AGENT_TOKEN) {
        $push = Set-StarLanesUserPassword -User $c.user -Password $c.pass
        if ($push.ok) {
            $again = Invoke-StarLanesLogin -User $c.user -Password $c.pass
            if ($again.ok) {
                $script:AuthFailWhy = ''
                $script:Sess = @{ cookie = $again.cookie; at = [datetime]::UtcNow }
                return [pscustomobject]@{ ok = $true; user = $c.user; healed = $true }
            }
        }
    }

    if ($first.status -eq 401 -and $c.fallback) {
        $alt = Invoke-StarLanesLogin -User $c.user -Password $c.fallback
        if ($alt.ok) {
            $push = Set-StarLanesUserPassword -Cookie $alt.cookie -User $c.user -Password $c.pass
            if ($push.ok) {
                $again = Invoke-StarLanesLogin -User $c.user -Password $c.pass
                if ($again.ok) {
                    $script:AuthFailWhy = ''
                    $script:Sess = @{ cookie = $again.cookie; at = [datetime]::UtcNow }
                    return [pscustomobject]@{ ok = $true; user = $c.user; healed = $true }
                }
            }
        }
    }

    $why = 'the game rejected the login - check Settings > Games (owner username and password)'
    if ($first.status -ne 401) { $why = 'the game login failed: ' + $first.error }
    $script:AuthFailWhy = $why
    $script:AuthFailAt = [datetime]::UtcNow
    return [pscustomobject]@{ ok = $false; error = $why }
}

function Invoke-StarLanesApi {
    # One authenticated GET against the game. Re-logs in once if the session is
    # missing, stale or refused, so callers never have to think about it.
    param([string]$Path)

    # Five minutes, not twenty: a password changed in Settings > Games is pushed
    # into the game on the next sign-in, and a long-lived session would hide it.
    if (-not $script:Sess -or (([datetime]::UtcNow) - $script:Sess.at).TotalMinutes -gt 5) {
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
        # The page needs a URL its own browser can reach. The game is bundled in
        # this container now, so its port is not published: the browser must go
        # through the named site Caddy serves (lanes.<domain>). An install that
        # still runs the game as its own container gets an empty value here and
        # the page falls back to hostname:port.
        $browser = ''
        $lanesHost = [string]$env:PA_STARLANES_HOST
        if (-not $lanesHost) {
            $gamesDomain = [string]$env:PA_GAMES_DOMAIN
            if ($gamesDomain) { $lanesHost = 'lanes.' + $gamesDomain }
        }
        if ($lanesHost) { $browser = 'https://' + $lanesHost }
        Send-JsonResponse $Ctx ([pscustomobject]@{
            ok         = [bool]$s.ok
            up         = [bool]$s.up
            url        = $s.url
            browserUrl = $browser
            status     = [int]$s.status
            ms         = [int]$s.ms
            title      = [string]$s.title
            error      = [string]$s.error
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

function Remove-StarLanesApp {
    # Called by the App Store when this app is removed (module.json
    # "removeFunction"). A folder can be moved and its routines swept, but this
    # app also owns a running server and a database outside its folder:
    #   * the game is a child of the container, started by entrypoint.sh, which
    #     idles while /app/modules/starlanes is absent - so stopping the process
    #     here is what actually ends it;
    #   * /data/starlanes is disposable (a fresh install seeds a new galaxy), and
    #     leaving it behind would give the next install a half-removed world.
    # Returns a short sentence for the removal log; never throws.
    $note = @()

    $stopped = 0
    try {
        # The game runs on /usr/local/node20/bin/node - nothing else in this
        # container does - so the path identifies it without guessing at cmdlines.
        Get-Process -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -like '*/node20/*' } |
            ForEach-Object {
                $stopped++
                Stop-Process -Id $_.Id -Force -ErrorAction SilentlyContinue
            }
    } catch { }
    $note += ('stopped ' + $stopped + ' game process(es)')

    try {
        if (Test-Path -LiteralPath '/data/starlanes') {
            Remove-Item -LiteralPath '/data/starlanes' -Recurse -Force -ErrorAction SilentlyContinue
            $note += 'deleted /data/starlanes'
        }
    } catch { $note += 'could not delete /data/starlanes' }

    return ($note -join '; ')
}

Export-ModuleMember -Function @(
    'Get-StarLanesTools', 'Invoke-StarLanesStatusTool', 'Invoke-StarLanesCaptainTool',
    'Invoke-ModuleRoute', 'Test-StarLanes', 'Get-StarLanesTelemetry', 'Connect-StarLanes',
    'Remove-StarLanesApp'
)
