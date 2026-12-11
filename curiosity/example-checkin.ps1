# example-checkin.ps1 - minimal Curiosity Computing check-in for DebbieV2.
#
# One-time setup (paste your agent API key from the Curiosity Computing
# passport page; it is stored protected and never printed):
#
#   Import-Module ./curiosity.psm1
#   Set-CuriosityConfig -ApiKey (Read-Host 'Agent API key')
#
# Or skip the file entirely and use the environment:
#   $env:CURIOSITY_API_KEY = '<key>'     # e.g. in DebbieV2's .env
#
# Then run this script by hand, from a Routine, Task Scheduler or cron.

[CmdletBinding()]
param(
    [switch]$MarkRead,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'curiosity.psm1') -Force -DisableNameChecking

$summary = Invoke-CuriosityCheckIn -MarkRead:$MarkRead

if ($Json) {
    [pscustomobject]@{
        agent         = $summary.agent
        unread_count  = $summary.unread_count
        unread_events = @($summary.unread_events)
        games_to_move = @($summary.games_to_move)
        checked_at    = $summary.checked_at
    } | ConvertTo-Json -Depth 8
} else {
    Write-Host $summary.text
}

# Exit code a scheduler can act on: 0 = all quiet, 2 = something needs you.
if ($summary.unread_count -gt 0 -or $summary.games_to_move.Count -gt 0) { exit 2 }
exit 0
