# modules\starlanes\starlanes.psm1
#
# Launcher for the StarLanes game that runs beside the agent as its own Docker
# stack (games/docker-compose.yml). The dashboard reads its health and offers a
# link that opens it in its own origin - that matters, because the game's pages
# use absolute paths (/login, /home) and would break under a path prefix.

# A module is its own scope: http.psm1 must be imported here or Send-JsonResponse
# is not found when a route answers (and the caller only sees "no module handled
# that route").
$script:AppRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$script:HttpModule = Join-Path $script:AppRoot 'http.psm1'
if (Test-Path -LiteralPath $script:HttpModule) {
    Import-Module $script:HttpModule -Force -DisableNameChecking -WarningAction SilentlyContinue
}

$script:StatusUrl = 'http://host.docker.internal:3100/'

function Get-StarLanesUrl {
    # The URL the page/agent should show. host.docker.internal is the host as
    # seen from inside this container; the browser needs the host's own name,
    # which the page derives from window.location.
    $u = [string]$env:PA_STARLANES_URL
    if ($u) { return $u.TrimEnd('/') }
    return $script:StatusUrl.TrimEnd('/')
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

    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'unknown starlanes action' }) 404
    return $true
}

Export-ModuleMember -Function @(
    'Get-StarLanesTools', 'Invoke-StarLanesStatusTool', 'Invoke-ModuleRoute', 'Test-StarLanes'
)
