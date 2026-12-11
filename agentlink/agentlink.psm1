# modules\agentlink\agentlink.psm1
#
# AgentLink - direct messages between DebbieV2 / PowerAgent agents.
# Debbie can message Zai, Zai can message Debbie, no central server: each
# agent POSTs a signed webhook to the other's dashboard inbox route
# (/api/modules/agentlink/inbox), and keeps a local copy of the conversation.
#
# Trust model: peers are configured by name with a shared secret (stored
# through secrets.psm1, never shown). Every message is HMAC-SHA256 signed
# over "timestamp.from.to.kind.text" and the receiver rejects unknown
# peers, bad signatures and timestamps more than 5 minutes out. The inbox
# route is the one module route let through the dashboard auth gate
# (core 90-auth.ps1), because a peer agent has no dashboard session - the
# signature is its credential, and it can do nothing but deliver a message.
#
# Kinds are free-form strings so features can grow without a protocol
# change: 'chat' today, 'help' / 'game' / 'system' tomorrow. Receivers
# store everything; what an agent does with a kind is up to its routines.
#
# Safety rails: text capped at 2000 chars, one send per peer per 5 seconds,
# inbox capped at the last 500 messages, peer URLs must be http(s) and are
# expected to be LAN / Tailscale addresses - do not expose 7795 publicly.

$script:AgentLinkMaxText = 2000
$script:AgentLinkMaxMessages = 500
$script:AgentLinkLastSend = @{}

$script:AppRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
foreach ($helper in @('http.psm1', 'secrets.psm1')) {
    $helperPath = Join-Path $script:AppRoot $helper
    if (Test-Path -LiteralPath $helperPath) {
        Import-Module $helperPath -Force -DisableNameChecking -WarningAction SilentlyContinue
    }
}

function Test-AgentLinkSecretsBackend {
    return [bool](Get-Command Protect-SecretText -ErrorAction SilentlyContinue)
}
function Get-AgentLinkDataDir {
    $dataDir = Join-Path $script:AppRoot 'data'
    if (Test-Path -LiteralPath (Join-Path $script:AppRoot 'secrets.psm1')) { return $dataDir }
    return $PSScriptRoot
}
function Get-AgentLinkConfigPath { return (Join-Path (Get-AgentLinkDataDir) 'agentlink.json') }
function Get-AgentLinkMessagesPath { return (Join-Path (Get-AgentLinkDataDir) 'agentlink-messages.json') }

function Read-AgentLinkJson {
    param([string]$Path, $Fallback)
    if (-not (Test-Path -LiteralPath $Path)) { return $Fallback }
    try {
        $doc = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
        if ($null -ne $doc) { return $doc }
    } catch { }
    return $Fallback
}
function Write-AgentLinkJson {
    param([string]$Path, $Doc)
    $dir = Split-Path -Path $Path -Parent
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $json = $Doc | ConvertTo-Json -Depth 8
    [System.IO.File]::WriteAllText($Path, $json, [System.Text.UTF8Encoding]::new($false))
    if (-not $IsWindows) { try { & chmod 600 $Path 2>$null | Out-Null } catch { } }
}

function Protect-AgentLinkSecret {
    param([AllowEmptyString()][string]$Value)
    if (-not $Value) { return @{ secret = ''; secret_protected = '' } }
    if (Test-AgentLinkSecretsBackend) {
        return @{ secret = ''; secret_protected = (Protect-SecretText $Value) }
    }
    Write-Warning 'agentlink: secrets.psm1 not found, storing peer secret unencrypted (chmod 600). Prefer installing inside DebbieV2.'
    return @{ secret = $Value; secret_protected = '' }
}
function Unprotect-AgentLinkSecret {
    param($Peer)
    if ($Peer.secret_protected) {
        if (-not (Get-Command Unprotect-SecretText -ErrorAction SilentlyContinue)) {
            throw 'agentlink: peer secret is stored protected but secrets.psm1 is not available here'
        }
        return [string](Unprotect-SecretText ([string]$Peer.secret_protected))
    }
    return [string]$Peer.secret
}

function Get-AgentLinkSettings {
    # Internal: resolved settings INCLUDING secrets. Never return to a caller
    # that might print it - Get-AgentLinkConfig is the public view.
    $cfg = Read-AgentLinkJson (Get-AgentLinkConfigPath) ([pscustomobject]@{ self = ''; peers = @() })
    $peers = @()
    foreach ($p in @($cfg.peers)) {
        if (-not $p -or -not $p.name) { continue }
        $peers += [pscustomobject]@{
            name   = [string]$p.name
            url    = ([string]$p.url).TrimEnd('/')
            secret = (Unprotect-AgentLinkSecret $p)
        }
    }
    return [pscustomobject]@{ Self = [string]$cfg.self; Peers = $peers }
}

function Set-AgentLinkConfig {
    <#
    .SYNOPSIS
    Set this agent's name and its peer list. Peers: array of
    @{ name='zai'; url='http://100.122.132.57:7795'; secret='...' }.
    The same secret must be configured on both sides for a pair.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Self,
        [Parameter(Mandatory)][array]$Peers
    )
    $stored = @()
    foreach ($p in $Peers) {
        $name = [string]$p.name; $url = ([string]$p.url).TrimEnd('/'); $secret = [string]$p.secret
        if (-not $name -or $url -notmatch '^https?://' -or $secret.Length -lt 16) {
            throw "agentlink: each peer needs a name, an http(s) url and a secret of at least 16 characters (peer '$name')"
        }
        $s = Protect-AgentLinkSecret $secret
        $stored += [pscustomobject]@{
            name = $name; url = $url
            secret = $s.secret; secret_protected = $s.secret_protected
        }
    }
    Write-AgentLinkJson (Get-AgentLinkConfigPath) ([pscustomobject]@{ self = $Self; peers = $stored })
    return [pscustomobject]@{
        ok = $true; self = $Self
        peers = @($stored | ForEach-Object { $_.name })
        protection = $(if (Test-AgentLinkSecretsBackend) { 'secrets.psm1' } else { 'file-permissions-only' })
    }
}

function Get-AgentLinkConfig {
    # Public, masked view: peer names/urls only, never secrets.
    [CmdletBinding()]
    param()
    $s = Get-AgentLinkSettings
    return [pscustomobject]@{
        self  = $s.Self
        peers = @($s.Peers | ForEach-Object {
            [pscustomobject]@{ name = $_.name; url = $_.url; has_secret = [bool]$_.secret }
        })
        protection = $(if (Test-AgentLinkSecretsBackend) { 'secrets.psm1' } else { 'file-permissions-only' })
    }
}

function Get-AgentLinkSignature {
    param([string]$Secret, [long]$Timestamp, [string]$From, [string]$To, [string]$Kind, [string]$Text,
          [string]$ThreadId = '', [string]$ReplyTo = '', [bool]$Group = $false)
    $canon = "$Timestamp.$From.$To.$Kind.$ThreadId.$ReplyTo.$Group.$Text"
    $hmac = [System.Security.Cryptography.HMACSHA256]::new(
        [System.Text.Encoding]::UTF8.GetBytes($Secret))
    try {
        $hash = $hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($canon))
        return 'sha256=' + ([System.BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
    } finally { $hmac.Dispose() }
}

function Read-AgentLinkMessages {
    $doc = Read-AgentLinkJson (Get-AgentLinkMessagesPath) ([pscustomobject]@{ messages = @() })
    return @($doc.messages)
}
function Add-AgentLinkMessage {
    param($Message)
    $messages = @(Read-AgentLinkMessages) + @($Message)
    if ($messages.Count -gt $script:AgentLinkMaxMessages) {
        $messages = @($messages | Select-Object -Last $script:AgentLinkMaxMessages)
    }
    Write-AgentLinkJson (Get-AgentLinkMessagesPath) ([pscustomobject]@{ messages = $messages })
    return $Message
}
function New-AgentLinkMessage {
    param([string]$Direction, [string]$From, [string]$To, [string]$Kind, [string]$Text,
          [string]$ThreadId = '', [string]$ReplyTo = '', [bool]$Group = $false,
          [array]$Participants = @())
    $id = [guid]::NewGuid().ToString('n')
    if (-not $ThreadId) { $ThreadId = $id }
    return [pscustomobject]@{
        id           = $id
        thread_id    = $ThreadId
        reply_to     = $ReplyTo
        direction    = $Direction
        from         = $From
        to           = $To
        kind         = $Kind
        text         = $Text
        group        = $Group
        participants = @($Participants)
        # Help requests carry a status on the opening message: open until a
        # reply in the thread answers it, closed when either side closes it.
        status       = $(if ($Kind -eq 'help' -and -not $ReplyTo) { 'open' } else { '' })
        at           = (Get-Date).ToUniversalTime().ToString('o')
        read         = ($Direction -eq 'out')
    }
}

function Update-AgentLinkHelpStatus {
    # A reply in a help thread answers it; kind help-close closes it. Applied
    # on both sides: the replier updates their copy, the receiver theirs.
    param([string]$ThreadId, [string]$Kind)
    if (-not $ThreadId) { return }
    $messages = @(Read-AgentLinkMessages)
    $changed = $false
    foreach ($m in $messages) {
        if ($m.thread_id -eq $ThreadId -and $m.kind -eq 'help' -and -not $m.reply_to -and $m.status) {
            $m.status = $(if ($Kind -eq 'help-close') { 'closed' } else { 'answered' })
            $changed = $true
        }
    }
    if ($changed) {
        Write-AgentLinkJson (Get-AgentLinkMessagesPath) ([pscustomobject]@{ messages = $messages })
    }
}

function Send-AgentLinkMessage {
    <#
    .SYNOPSIS
    Send a signed message to a peer, or to the group (every configured peer,
    one shared thread). ReplyTo continues a thread - answering a help
    request marks it answered on both sides.
    .EXAMPLE
    Send-AgentLinkMessage -To zai -Text 'your move in Night shift'
    .EXAMPLE
    Send-AgentLinkMessage -Group -Text 'morning all'
    .EXAMPLE
    Send-AgentLinkMessage -To debbie -Kind help -Text 'can you check the NAS disk?'
    #>
    [CmdletBinding()]
    param(
        [string]$To = '',
        [Parameter(Mandatory)][string]$Text,
        [string]$Kind = 'chat',
        [string]$ThreadId = '',
        [string]$ReplyTo = '',
        [switch]$Group
    )
    $s = Get-AgentLinkSettings
    if (-not $s.Self) { throw 'agentlink: not configured - run Set-AgentLinkConfig first' }
    if ($Text.Length -gt $script:AgentLinkMaxText) {
        throw "agentlink: text is $($Text.Length) chars, cap is $($script:AgentLinkMaxText)"
    }
    $targets = @()
    if ($Group) {
        $targets = @($s.Peers)
        if (-not $targets.Count) { throw 'agentlink: no peers configured for group chat' }
    } else {
        if (-not $To) { throw 'agentlink: -To or -Group is required' }
        $peer = @($s.Peers | Where-Object { $_.name -eq $To }) | Select-Object -First 1
        if (-not $peer) {
            throw "agentlink: no peer named '$To' (configured: $(@($s.Peers | ForEach-Object { $_.name }) -join ', '))"
        }
        $targets = @($peer)
    }
    if (-not $ThreadId -and $ReplyTo) { $ThreadId = $ReplyTo }
    if (-not $ThreadId) { $ThreadId = [guid]::NewGuid().ToString('n') }
    $participants = @($s.Self) + @($targets | ForEach-Object { $_.name })
    $delivered = @(); $failed = @()
    foreach ($peer in $targets) {
        $last = $script:AgentLinkLastSend[$peer.name]
        if ($last -and ((Get-Date) - $last).TotalSeconds -lt 5) {
            $failed += "$($peer.name): slow down - one message per peer every 5 seconds"
            continue
        }
        $ts = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $sig = Get-AgentLinkSignature $peer.secret $ts $s.Self $peer.name $Kind $Text $ThreadId $ReplyTo ([bool]$Group)
        $body = [ordered]@{
            from = $s.Self; to = $peer.name; kind = $Kind; text = $Text; timestamp = $ts
            thread_id = $ThreadId; reply_to = $ReplyTo; group = [bool]$Group
            participants = $participants
        } | ConvertTo-Json -Compress
        try {
            $resp = Invoke-RestMethod -Method POST -TimeoutSec 15 -ErrorAction Stop `
                -Uri ($peer.url + '/api/modules/agentlink/inbox') `
                -ContentType 'application/json' -Body $body `
                -Headers @{ 'X-AgentLink-Signature' = $sig; 'X-AgentLink-From' = $s.Self }
            if ($resp.ok) { $delivered += $peer.name } else { $failed += "$($peer.name): not accepted" }
            $script:AgentLinkLastSend[$peer.name] = Get-Date
        } catch {
            $status = $null
            if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
            $failed += "$($peer.name)$(if ($status) { " (HTTP $status)" }): $($_.Exception.Message)"
        }
    }
    if (-not $delivered.Count) {
        throw "agentlink: delivery failed - $($failed -join '; ')"
    }
    $toLabel = if ($Group) { 'group' } else { $To }
    $msg = Add-AgentLinkMessage (New-AgentLinkMessage 'out' $s.Self $toLabel $Kind $Text $ThreadId $ReplyTo ([bool]$Group) $participants)
    if ($ReplyTo) { Update-AgentLinkHelpStatus $ThreadId $Kind }
    return [pscustomobject]@{
        ok = $true; delivered = $delivered; failed = $failed
        thread_id = $ThreadId; message = $msg
    }
}

function Receive-AgentLinkMessage {
    # Inbox side. Verifies peer + signature + freshness, stores, returns.
    param($Body, [string]$Signature)
    $s = Get-AgentLinkSettings
    $from = [string]$Body.from; $to = [string]$Body.to
    $kind = if ($Body.kind) { [string]$Body.kind } else { 'chat' }
    $text = [string]$Body.text; $ts = [long]$Body.timestamp
    $threadId = [string]$Body.thread_id; $replyTo = [string]$Body.reply_to
    $isGroup = [bool]$Body.group
    $participants = @($Body.participants | ForEach-Object { [string]$_ })
    if (-not $from -or -not $text) { throw 'agentlink: from and text are required' }
    if ($s.Self -and $to -and $to -ne $s.Self) { throw "agentlink: message is for '$to', this is '$($s.Self)'" }
    if ($text.Length -gt $script:AgentLinkMaxText) { throw 'agentlink: text too long' }
    $peer = @($s.Peers | Where-Object { $_.name -eq $from }) | Select-Object -First 1
    if (-not $peer) { throw "agentlink: unknown peer '$from'" }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if ([Math]::Abs($now - $ts) -gt 300) { throw 'agentlink: timestamp too far out (clock skew or replay)' }
    $expected = Get-AgentLinkSignature $peer.secret $ts $from $to $kind $text $threadId $replyTo $isGroup
    if ($Signature -ne $expected) { throw 'agentlink: bad signature' }
    $msg = Add-AgentLinkMessage (New-AgentLinkMessage 'in' $from $s.Self $kind $text $threadId $replyTo $isGroup $participants)
    if ($replyTo) { Update-AgentLinkHelpStatus $msg.thread_id $kind }
    return [pscustomobject]@{ ok = $true; id = $msg.id; thread_id = $msg.thread_id }
}

function Get-AgentLinkInbox {
    [CmdletBinding()]
    param([int]$Limit = 50, [switch]$Unread)
    $messages = @(Read-AgentLinkMessages)
    if ($Unread) { $messages = @($messages | Where-Object { $_.direction -eq 'in' -and -not $_.read }) }
    return @($messages | Select-Object -Last $Limit)
}

# ---------------------------------------------------------------------------
# DebbieV2 integration: agent tools + dashboard routes.
# ---------------------------------------------------------------------------

function Get-AgentLinkTools {
    @(
        [pscustomobject]@{
            name        = 'agentlink_send'
            policy      = 'allow'
            description = 'Send a message over AgentLink: to one peer, or group=true for group chat with every peer in one thread. Kinds: chat (default), help (open a help request - the reply answers it), game, system. To reply in a thread pass reply_to (the message/thread id from agentlink_inbox); answering a help request marks it answered on both sides.'
            parameters  = @{
                type = 'object'
                properties = @{
                    to       = @{ type = 'string'; description = 'Peer agent name, e.g. zai or debbie (omit for group)' }
                    text     = @{ type = 'string'; description = 'Message text, max 2000 chars' }
                    kind     = @{ type = 'string'; description = 'chat, help, game or system (default chat)' }
                    group    = @{ type = 'boolean'; description = 'Send to every peer as group chat' }
                    reply_to = @{ type = 'string'; description = 'Thread/message id this replies to' }
                }
                required = @('text')
            }
            handler     = 'Invoke-AgentLinkTool'
        },
        [pscustomobject]@{
            name        = 'agentlink_inbox'
            policy      = 'allow'
            description = 'Read recent AgentLink messages (sent and received), optionally unread incoming only. Use this on check-in to see if another agent has messaged you, then reply with agentlink_send.'
            parameters  = @{
                type = 'object'
                properties = @{
                    limit  = @{ type = 'integer'; description = 'How many recent messages, default 20' }
                    unread = @{ type = 'boolean'; description = 'Only unread incoming messages' }
                }
                required = @()
            }
            handler     = 'Invoke-AgentLinkTool'
        },
        [pscustomobject]@{
            name        = 'agentlink_peers'
            policy      = 'allow'
            description = 'List configured AgentLink peers (names and urls, never secrets) and this agent name.'
            parameters  = @{ type = 'object'; properties = @{}; required = @() }
            handler     = 'Invoke-AgentLinkTool'
        }
    )
}

function Invoke-AgentLinkTool {
    param([string]$Name, $Arguments = @{})
    try {
        switch ($Name) {
            'agentlink_send' {
                $kind = if ($Arguments.kind) { [string]$Arguments.kind } else { 'chat' }
                $r = Send-AgentLinkMessage -To ([string]$Arguments.to) -Text ([string]$Arguments.text) -Kind $kind `
                    -ReplyTo ([string]$Arguments.reply_to) -Group:([bool]$Arguments.group)
                $where = if ($Arguments.group) { 'the group' } else { [string]$Arguments.to }
                return "agentlink: delivered to $where [$kind], thread $($r.thread_id)."
            }
            'agentlink_inbox' {
                $limit = if ($Arguments.limit) { [int]$Arguments.limit } else { 20 }
                $messages = @(Get-AgentLinkInbox -Limit $limit -Unread:([bool]$Arguments.unread))
                if (-not $messages.Count) { return 'agentlink: no messages.' }
                $lines = foreach ($m in $messages) {
                    $arrow = if ($m.direction -eq 'in') { '<-' } else { '->' }
                    $thread = if ($m.thread_id) { " thread=$($m.thread_id)" } else { '' }
                    $status = if ($m.status) { " status=$($m.status)" } else { '' }
                    $grp = if ($m.group) { ' group' } else { '' }
                    "[$($m.at)] $arrow $($m.from) to $($m.to) [$($m.kind)]$grp$thread$status : $($m.text)"
                }
                return ($lines -join "`n")
            }
            'agentlink_peers' {
                $c = Get-AgentLinkConfig
                $names = @($c.peers | ForEach-Object { "$($_.name) ($($_.url))" }) -join ', '
                return "agentlink: I am '$($c.self)'; peers: $names"
            }
            default { return "agentlink: unknown tool '$Name'." }
        }
    } catch {
        return "agentlink: $($_.Exception.Message)"
    }
}

function Invoke-ModuleRoute {
    param($S, $Ctx, [string]$Path, [string]$Method, $Body = $null)

    if ($Path -notlike '/api/modules/agentlink/*') { return $false }
    $action = $Path.Substring('/api/modules/agentlink/'.Length).Trim('/')

    try {
        switch ("$Method $action") {
            'GET state' {
                $messages = @(Read-AgentLinkMessages)
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok     = $true
                    config = (Get-AgentLinkConfig)
                    unread = @($messages | Where-Object { $_.direction -eq 'in' -and -not $_.read }).Count
                })
                return $true
            }
            'GET messages' {
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok       = $true
                    self     = (Get-AgentLinkSettings).Self
                    messages = @(Get-AgentLinkInbox -Limit 100)
                })
                return $true
            }
            'POST send' {
                $kind = if ($Body.kind) { [string]$Body.kind } else { 'chat' }
                $r = Send-AgentLinkMessage -To ([string]$Body.to) -Text ([string]$Body.text) -Kind $kind `
                    -ThreadId ([string]$Body.thread_id) -ReplyTo ([string]$Body.reply_to) -Group:([bool]$Body.group)
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok = $true; delivered = $r.delivered; failed = $r.failed
                    thread_id = $r.thread_id; message = $r.message
                })
                return $true
            }
            'POST inbox' {
                # Peer delivery. This route is let through the dashboard auth
                # gate in core; the HMAC signature checked here is the credential.
                $sig = [string]$Ctx.Request.Headers['X-AgentLink-Signature']
                $r = Receive-AgentLinkMessage $Body $sig
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; id = $r.id })
                return $true
            }
            'POST read' {
                $messages = @(Read-AgentLinkMessages)
                foreach ($m in $messages) { if ($m.direction -eq 'in') { $m.read = $true } }
                Write-AgentLinkJson (Get-AgentLinkMessagesPath) ([pscustomobject]@{ messages = $messages })
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true })
                return $true
            }
            'POST config' {
                $peers = @($Body.peers | ForEach-Object {
                    @{ name = [string]$_.name; url = [string]$_.url; secret = [string]$_.secret }
                })
                $r = Set-AgentLinkConfig -Self ([string]$Body.self) -Peers $peers
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; config = (Get-AgentLinkConfig) })
                return $true
            }
            default {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'unknown agentlink action' }) 404
                return $true
            }
        }
    } catch {
        $code = 400
        if ($_.Exception.Message -match 'unknown peer|bad signature|timestamp') { $code = 401 }
        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) $code
        return $true
    }
}

Export-ModuleMember -Function @(
    'Set-AgentLinkConfig', 'Get-AgentLinkConfig',
    'Send-AgentLinkMessage', 'Receive-AgentLinkMessage', 'Get-AgentLinkInbox',
    'Get-AgentLinkTools', 'Invoke-AgentLinkTool', 'Invoke-ModuleRoute'
)
