# modules\taptap\taptap.psm1
#
# The launcher for the bundled Tap-Tap. The game itself is not this module: it is
# three processes inside the container (MariaDB, the socket.io game server, the
# Next UI) started by scripts/taptap-start.sh, and the entrypoint only runs them
# while modules/taptap exists. This module is the dashboard's view of that - it
# says whether the game is up and where to open it, and never starts anything
# itself. One supervisor, in one place.

$script:HttpModule = 'http.psm1'
foreach ($candidate in @((Join-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) 'http.psm1'), '/app/http.psm1')) {
    if (Test-Path -LiteralPath $candidate) { $script:HttpModule = $candidate; break }
}
if (Test-Path -LiteralPath $script:HttpModule) {
    Import-Module $script:HttpModule -Force -DisableNameChecking -WarningAction SilentlyContinue
}

function Test-TapTapPort {
    # A TCP connect, because "is anything listening" is the question and an HTTP
    # request to the UI would take a second per call on a cold Next.js process.
    param([int]$Port)
    try {
        $client = New-Object System.Net.Sockets.TcpClient
        $iar = $client.BeginConnect('127.0.0.1', $Port, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne(1200)
        if ($ok) { $client.EndConnect($iar) }
        $client.Close()
        return [bool]$ok
    } catch { return $false }
}

function Get-TapTapStatus {
    # Where to open it: the ttg. name when one is configured, otherwise the port on
    # this host. The address is the same one Caddy serves, not a loopback one, so
    # the link works from whatever device is looking at the dashboard.
    $domain = [string]$env:PA_GAMES_DOMAIN
    $open = ''
    if ($domain) { $open = 'https://ttg.' + $domain }
    $ui = Test-TapTapPort 3001
    $game = Test-TapTapPort 8081
    return [pscustomobject]@{
        installed = $true
        running   = [bool]($ui -and $game)
        ui        = $ui
        game      = $game
        open      = $open
        uiPort    = 3001
        gamePort  = 8081
    }
}

function Invoke-ModuleRoute {
    param($S, $Ctx, [string]$Path, [string]$Method, $Body = $null)

    if ($Path -notlike '/api/modules/taptap/*') { return $false }
    $action = $Path.Substring('/api/modules/taptap/'.Length).Trim('/').ToLowerInvariant()

    try {
        if ($Method -eq 'GET' -and $action -eq 'status') {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; status = (Get-TapTapStatus) })
            return $true
        }
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'unknown taptap action' }) 404
        return $true
    } catch {
        try { Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 500 } catch { }
        return $true
    }
}

Export-ModuleMember -Function @('Invoke-ModuleRoute', 'Get-TapTapStatus')
