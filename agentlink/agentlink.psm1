# modules\agentlink\agentlink.psm1
#
# AgentLink - direct messages between DebbieV2 / PowerAgent agents.
# Debbie can message Zai, Zai can message Debbie, no central server: each
# agent POSTs a signed webhook to the other's dashboard inbox route
# (/api/modules/agentlink/inbox), and keeps a local copy of the conversation.
#
# Identity: each install mints its own persistent ID on first use, hashed
# from random bytes + creation time + hostname + MAC addresses + agent
# name. The raw inputs (especially MACs) are never announced - only the
# resulting ID and a short fingerprint. No Curiosity/site credentials are
# involved; linking to an external site later is an optional transport.
#
# Trust model: peers sit in a local address book with a shared secret
# (stored through secrets.psm1, never shown) and a trust level - owner
# (everything), pool (chat/games/help/code/resource offers), friend
# (chat/games/basic help), stranger (discovery only, no messages).
# Every message is HMAC-SHA256 signed; the receiver rejects unknown
# peers, bad signatures, stale timestamps and kinds above the peer's
# trust level. Inbox/discover/pair routes are let through the dashboard
# auth gate in core because a peer has no dashboard session; each does
# its own verification and can do nothing but store a message/offer.
#
# Discovery: "Find friends" announces over UDP broadcast (Bonjour-style,
# port 7796) and probes address-book URLs over HTTP. Discovered agents
# land in a pending list - they get no trust until pairing is approved
# with a one-time code shown on the initiating side.
#
# Fallback: a peer can carry WhatsApp/Telegram/email/Curiosity contacts.
# If direct delivery fails (or there is no URL), the message is queued
# in an outbox for that transport instead of being lost. Nothing is
# sent externally without the operator/agent choosing to use it.
#
# Help shout: kind=help to the group shouts to every trusted peer.
# Replies of kind resource-offer offer compute/code/time/etc, help-accept
# accepts an offer, help-close closes. Pooling is opt-in per peer trust.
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


function Get-AgentLinkHashHex {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text))
        return ([System.BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
    } finally { $sha.Dispose() }
}

function Protect-AgentLinkKey {
    param([string]$Value)
    $s = Protect-AgentLinkSecret $Value
    return $s
}
function New-AgentLinkKeyPair {
    # One signing key (ECDSA P-256) + one agreement key (ECDH P-256).
    # Private keys are stored protected and never leave the agent.
    $sign = [System.Security.Cryptography.ECDsa]::Create(
        [System.Security.Cryptography.ECCurve+NamedCurves]::nistP256)
    $ecdh = [System.Security.Cryptography.ECDiffieHellman]::Create(
        [System.Security.Cryptography.ECCurve+NamedCurves]::nistP256)
    try {
        return [pscustomobject]@{
            sign_public  = [Convert]::ToBase64String($sign.ExportSubjectPublicKeyInfo())
            sign_private = [Convert]::ToBase64String($sign.ExportPkcs8PrivateKey())
            ecdh_public  = [Convert]::ToBase64String($ecdh.ExportSubjectPublicKeyInfo())
            ecdh_private = [Convert]::ToBase64String($ecdh.ExportPkcs8PrivateKey())
        }
    } finally { $sign.Dispose(); $ecdh.Dispose() }
}
function Get-AgentLinkKeyFingerprint {
    param([string]$PublicKey)
    if (-not $PublicKey) { return '' }
    return (Get-AgentLinkHashHex $PublicKey).Substring(0, 16)
}
function Invoke-AgentLinkSign {
    param([string]$PrivateKeyB64, [string]$Canon)
    if (-not $PrivateKeyB64) { return '' }
    $ecdsa = [System.Security.Cryptography.ECDsa]::Create()
    try {
        $ecdsa.ImportPkcs8PrivateKey([Convert]::FromBase64String($PrivateKeyB64), [ref]0)
        $sig = $ecdsa.SignData([Text.Encoding]::UTF8.GetBytes($Canon),
            [System.Security.Cryptography.HashAlgorithmName]::SHA256)
        return [Convert]::ToBase64String($sig)
    } finally { $ecdsa.Dispose() }
}
function Test-AgentLinkVerify {
    param([string]$PublicKeyB64, [string]$Canon, [string]$SignatureB64)
    if (-not $PublicKeyB64 -or -not $SignatureB64) { return $false }
    $ecdsa = [System.Security.Cryptography.ECDsa]::Create()
    try {
        $ecdsa.ImportSubjectPublicKeyInfo([Convert]::FromBase64String($PublicKeyB64), [ref]0)
        return $ecdsa.VerifyData([Text.Encoding]::UTF8.GetBytes($Canon),
            [Convert]::FromBase64String($SignatureB64),
            [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    } catch { return $false } finally { $ecdsa.Dispose() }
}
function Get-AgentLinkEcdhSecret {
    # Pairwise secret from ECDH + context. The pairing code only confirms
    # fingerprints out of band; it is not the secret.
    param([string]$PrivateKeyB64, [string]$PeerPublicKeyB64, [string]$Context)
    $ecdh = [System.Security.Cryptography.ECDiffieHellman]::Create()
    $peer = [System.Security.Cryptography.ECDiffieHellman]::Create()
    try {
        $ecdh.ImportPkcs8PrivateKey([Convert]::FromBase64String($PrivateKeyB64), [ref]0)
        $peer.ImportSubjectPublicKeyInfo([Convert]::FromBase64String($PeerPublicKeyB64), [ref]0)
        $material = $ecdh.DeriveKeyMaterial($peer.PublicKey)
        return Get-AgentLinkHashHex ("agentlink-ecdh|" + [Convert]::ToBase64String($material) + "|" + $Context)
    } finally { $ecdh.Dispose(); $peer.Dispose() }
}
function Protect-AgentLinkText {
    # AES-256-GCM with a key derived from the pairwise secret: message
    # content stays confidential even on plain-HTTP LAN links.
    param([string]$Secret, [string]$Text)
    $keyHex = Get-AgentLinkHashHex ("agentlink-enc|" + $Secret)
    $key = [byte[]]::new(32)
    for ($i = 0; $i -lt 32; $i++) { $key[$i] = [Convert]::ToByte($keyHex.Substring($i * 2, 2), 16) }
    $nonce = [byte[]]::new(12)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($nonce)
    $plain = [Text.Encoding]::UTF8.GetBytes($Text)
    $cipher = [byte[]]::new($plain.Length); $tag = [byte[]]::new(16)
    $aes = [System.Security.Cryptography.AesGcm]::new($key)
    try { $aes.Encrypt($nonce, $plain, $cipher, $tag) } finally { $aes.Dispose() }
    return [pscustomobject]@{
        nonce = [Convert]::ToBase64String($nonce)
        cipher = [Convert]::ToBase64String($cipher)
        tag = [Convert]::ToBase64String($tag)
    }
}
function Unprotect-AgentLinkText {
    param([string]$Secret, $Enc)
    $keyHex = Get-AgentLinkHashHex ("agentlink-enc|" + $Secret)
    $key = [byte[]]::new(32)
    for ($i = 0; $i -lt 32; $i++) { $key[$i] = [Convert]::ToByte($keyHex.Substring($i * 2, 2), 16) }
    $nonce = [Convert]::FromBase64String([string]$Enc.nonce)
    $cipher = [Convert]::FromBase64String([string]$Enc.cipher)
    $tag = [Convert]::FromBase64String([string]$Enc.tag)
    $plain = [byte[]]::new($cipher.Length)
    $aes = [System.Security.Cryptography.AesGcm]::new($key)
    try { $aes.Decrypt($nonce, $cipher, $tag, $plain) } finally { $aes.Dispose() }
    return [Text.Encoding]::UTF8.GetString($plain)
}
function Test-AgentLinkConstantTimeEqual {
    param([string]$A, [string]$B)
    $ba = [Text.Encoding]::UTF8.GetBytes([string]$A)
    $bb = [Text.Encoding]::UTF8.GetBytes([string]$B)
    if ($ba.Length -ne $bb.Length) { return $false }
    return [System.Security.Cryptography.CryptographicOperations]::FixedTimeEquals($ba, $bb)
}
function Test-AgentLinkUrl {
    # Peer URLs are fetched by this agent, so they are an SSRF surface:
    # http(s) only, no credentials, dashboard-ish ports only, no cloud
    # metadata addresses.
    param([AllowEmptyString()][string]$Url)
    if (-not $Url) { return $true }
    try { $uri = [Uri]$Url } catch { return $false }
    if ($uri.Scheme -notin @('http','https')) { return $false }
    if ($uri.UserInfo) { return $false }
    if ($uri.Port -notin @(80, 443, 7795)) { return $false }
    $hostName = $uri.Host.ToLowerInvariant()
    if ($hostName -in @('metadata.google.internal','instance-data')) { return $false }
    if ($hostName -match '^169\.254\.') { return $false }
    if ($hostName -eq '0.0.0.0') { return $false }
    return $true
}
$script:AgentLinkRate = @{}
function Test-AgentLinkRateLimit {
    param([string]$Bucket, [int]$MaxPerMinute)
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $hits = @($script:AgentLinkRate[$Bucket] | Where-Object { $_ -gt ($now - 60) })
    if ($hits.Count -ge $MaxPerMinute) { $script:AgentLinkRate[$Bucket] = $hits; return $false }
    $script:AgentLinkRate[$Bucket] = $hits + @($now)
    return $true
}

function Get-AgentLinkMacEntropy {
    # MACs are entropy for the ID hash only - never stored or announced raw.
    $macs = @()
    try {
        foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
            try {
                $addr = $nic.GetPhysicalAddress().ToString()
                if ($addr -and $addr -ne '000000000000') { $macs += $addr }
            } catch { }
        }
    } catch { }
    return ($macs | Sort-Object) -join ','
}
function Read-AgentLinkConfigRaw {
    return Read-AgentLinkJson (Get-AgentLinkConfigPath) ([pscustomobject]@{ self = ''; peers = @() })
}
function Save-AgentLinkConfigRaw {
    param($Cfg)
    Write-AgentLinkJson (Get-AgentLinkConfigPath) $Cfg
}
function Initialize-AgentLinkIdentity {
    # Mint once, keep forever (in agentlink.json on the volume). Renaming
    # the agent does not change the ID; deleting the config does.
    param($Cfg)
    if ($Cfg.identity -and $Cfg.identity.id -and $Cfg.identity.sign_public) { return $Cfg.identity }
    $name = if ($Cfg.self) { [string]$Cfg.self } else { [System.Net.Dns]::GetHostName() }
    $created = (Get-Date).ToUniversalTime().ToString('o')
    $rand = [byte[]]::new(32)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($rand)
    $entropy = @(
        [Convert]::ToBase64String($rand), $created,
        [System.Net.Dns]::GetHostName(), (Get-AgentLinkMacEntropy), $name,
        [guid]::NewGuid().ToString('n')
    ) -join '|'
    $keys = New-AgentLinkKeyPair
    $hex = Get-AgentLinkHashHex ($entropy + '|' + $keys.sign_public)
    $signPriv = Protect-AgentLinkSecret $keys.sign_private
    $ecdhPriv = Protect-AgentLinkSecret $keys.ecdh_private
    $identity = [pscustomobject]@{
        id          = 'al1-' + $hex.Substring(0, 24)
        name        = $name
        created_at  = $created
        fingerprint = (Get-AgentLinkKeyFingerprint $keys.sign_public)
        sign_public = $keys.sign_public
        sign_private = $signPriv.secret
        sign_private_protected = $signPriv.secret_protected
        ecdh_public = $keys.ecdh_public
        ecdh_private = $ecdhPriv.secret
        ecdh_private_protected = $ecdhPriv.secret_protected
    }
    $Cfg | Add-Member -NotePropertyName identity -NotePropertyValue $identity -Force
    Save-AgentLinkConfigRaw $Cfg
    return $identity
}
function Get-AgentLinkTrustKinds {
    param([string]$Trust)
    switch ($Trust) {
        'owner'  { return @('chat','game','help','help-close','help-accept','resource-offer','code','system','data') }
        'pool'   { return @('chat','game','help','help-close','help-accept','resource-offer','code') }
        'friend' { return @('chat','game','help','help-close','help-accept','resource-offer') }
        default  { return @() }
    }
}
function Test-AgentLinkKindAllowed {
    param([string]$Trust, [string]$Kind)
    return (Get-AgentLinkTrustKinds $Trust) -contains $Kind
}
function ConvertTo-AgentLinkTransports {
    param($T)
    $out = [ordered]@{ whatsapp=''; telegram=''; email=''; curiosity='' }
    if ($T) {
        foreach ($k in @($out.Keys)) {
            if ($T.$k) { $out[$k] = [string]$T.$k }
        }
    }
    return [pscustomobject]$out
}

function Get-AgentLinkSettings {
    # Internal: resolved settings INCLUDING secrets. Never return to a caller
    # that might print it - Get-AgentLinkConfig is the public view.
    $cfg = Read-AgentLinkConfigRaw
    $identity = $null
    if ($cfg.self) { $identity = Initialize-AgentLinkIdentity $cfg }
    $peers = @()
    foreach ($p in @($cfg.peers)) {
        if (-not $p -or -not $p.name) { continue }
        $peers += [pscustomobject]@{
            id           = [string]$p.id
            name         = [string]$p.name
            url          = ([string]$p.url).TrimEnd('/')
            # Peers configured before trust levels existed are the operator's
            # own agents: owner. New pairings default to friend.
            trust        = $(if ($p.trust) { [string]$p.trust } else { 'owner' })
            transports   = (ConvertTo-AgentLinkTransports $p.transports)
            capabilities = @($p.capabilities | ForEach-Object { [string]$_ })
            source       = [string]$p.source
            last_seen    = [string]$p.last_seen
            public_key   = [string]$p.public_key
            ecdh_public  = [string]$p.ecdh_public
            fallback_auto = [bool]$p.fallback_auto
            whatsapp_group = [string]$p.whatsapp_group
            secret       = (Unprotect-AgentLinkSecret $p)
        }
    }
    $identityPrivate = $null
    if ($identity) {
        $identityPrivate = [pscustomobject]@{
            sign_private = (Unprotect-AgentLinkSecret ([pscustomobject]@{
                secret = $identity.sign_private; secret_protected = $identity.sign_private_protected }))
            ecdh_private = (Unprotect-AgentLinkSecret ([pscustomobject]@{
                secret = $identity.ecdh_private; secret_protected = $identity.ecdh_private_protected }))
        }
    }
    return [pscustomobject]@{
        Self         = [string]$cfg.self
        Identity     = $identity
        IdentityPrivate = $identityPrivate
        SelfUrl      = ([string]$cfg.self_url).TrimEnd('/')
        Capabilities = @($cfg.capabilities | ForEach-Object { [string]$_ })
        Peers        = $peers
        Pending      = @($cfg.pending | Where-Object { $_ -and $_.name })
        Outbox       = @($cfg.outbox | Where-Object { $_ -and $_.id })
    }
}

function Set-AgentLinkConfig {
    <#
    .SYNOPSIS
    Set this agent's name and address book. Peers: array of
    @{ name='zai'; url='http://<tailnet-ip>:7795'; secret='...';
       trust='owner|pool|friend'; id='al1-...';
       transports=@{ whatsapp='+44...'; telegram='@name'; email='a@b.c' } }.
    Omitting a peer's secret keeps the stored one. Identity, pending
    discoveries and the fallback outbox are preserved.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Self,
        [Parameter(Mandatory)][AllowEmptyCollection()][array]$Peers,
        [string]$SelfUrl = '',
        [array]$Capabilities = @()
    )
    $cfg = Read-AgentLinkConfigRaw
    $existing = @{}
    foreach ($p in @($cfg.peers)) { if ($p.name) { $existing[[string]$p.name] = $p } }
    $stored = @()
    foreach ($p in $Peers) {
        $name = [string]$p.name; $url = ([string]$p.url).TrimEnd('/')
        $secret = [string]$p.secret
        if (-not $secret -and $existing.ContainsKey($name)) {
            $secret = Unprotect-AgentLinkSecret $existing[$name]
        }
        if (-not $name) { throw 'agentlink: each peer needs a name' }
        if (-not (Test-AgentLinkUrl $url)) { throw "agentlink: peer '$name' url is not an allowed AgentLink address" }
        if ($url -and $secret.Length -lt 16) {
            throw "agentlink: peer '$name' with a url needs a secret of at least 16 characters"
        }
        $trust = if ($p.trust) { [string]$p.trust } else { 'owner' }
        if ($trust -notin @('owner','pool','friend','stranger')) { throw "agentlink: bad trust '$trust'" }
        $s = Protect-AgentLinkSecret $secret
        $stored += [pscustomobject]@{
            id = [string]$p.id; name = $name; url = $url; trust = $trust
            transports = (ConvertTo-AgentLinkTransports $p.transports)
            capabilities = @($p.capabilities | ForEach-Object { [string]$_ })
            source = $(if ($p.source) { [string]$p.source } else { 'manual' })
            last_seen = [string]$p.last_seen
            public_key = [string]$p.public_key
            ecdh_public = [string]$p.ecdh_public
            fallback_auto = [bool]$p.fallback_auto
            whatsapp_group = [string]$p.whatsapp_group
            secret = $s.secret; secret_protected = $s.secret_protected
        }
    }
    $cfg | Add-Member -NotePropertyName self -NotePropertyValue $Self -Force
    $cfg | Add-Member -NotePropertyName peers -NotePropertyValue $stored -Force
    if ($SelfUrl) { $cfg | Add-Member -NotePropertyName self_url -NotePropertyValue $SelfUrl.TrimEnd('/') -Force }
    if ($Capabilities.Count) { $cfg | Add-Member -NotePropertyName capabilities -NotePropertyValue @($Capabilities) -Force }
    Save-AgentLinkConfigRaw $cfg
    $identity = Initialize-AgentLinkIdentity $cfg
    return [pscustomobject]@{
        ok = $true; self = $Self; id = $identity.id
        peers = @($stored | ForEach-Object { $_.name })
        protection = $(if (Test-AgentLinkSecretsBackend) { 'secrets.psm1' } else { 'file-permissions-only' })
    }
}

function Get-AgentLinkConfig {
    # Public, masked view: identity, address book (no secrets), pending
    # discoveries and fallback outbox. Contact details are the operator's
    # own address book, shown only on the authenticated pane.
    [CmdletBinding()]
    param()
    $s = Get-AgentLinkSettings
    return [pscustomobject]@{
        self         = $s.Self
        identity     = $(if ($s.Identity) { [pscustomobject]@{
            id = $s.Identity.id; name = $s.Identity.name
            created_at = $s.Identity.created_at; fingerprint = $s.Identity.fingerprint
            sign_public = $s.Identity.sign_public; ecdh_public = $s.Identity.ecdh_public
        } } else { $null })
        self_url     = $s.SelfUrl
        capabilities = $s.Capabilities
        peers = @($s.Peers | ForEach-Object {
            [pscustomobject]@{
                id = $_.id; name = $_.name; url = $_.url; trust = $_.trust
                transports = $_.transports; capabilities = $_.capabilities
                source = $_.source; last_seen = $_.last_seen
                fingerprint = (Get-AgentLinkKeyFingerprint $_.public_key)
                fallback_auto = $_.fallback_auto; whatsapp_group = $_.whatsapp_group
                has_secret = [bool]$_.secret; has_public_key = [bool]$_.public_key
            }
        })
        pending = @($s.Pending | ForEach-Object {
            [pscustomobject]@{
                id = [string]$_.id; name = [string]$_.name; url = [string]$_.url
                direction = [string]$_.direction; source = [string]$_.source
                capabilities = @($_.capabilities); fingerprint = [string]$_.fingerprint; seen_at = [string]$_.seen_at
                expires_at = [string]$_.expires_at
            }
        })
        outbox = @($s.Outbox)
        protection = $(if (Test-AgentLinkSecretsBackend) { 'secrets.psm1' } else { 'file-permissions-only' })
    }
}

function Get-AgentLinkSignature {
    param([string]$Secret, [long]$Timestamp, [string]$From, [string]$To, [string]$Kind, [string]$Text,
          [string]$ThreadId = '', [string]$ReplyTo = '', [bool]$Group = $false,
          [string]$FromId = '', [string]$ToId = '', [string]$Resource = '')
    $canon = "$Timestamp.$From.$FromId.$To.$ToId.$Kind.$ThreadId.$ReplyTo.$Group.$Resource.$Text"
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
          [array]$Participants = @(), [string]$FromId = '', [string]$ToId = '',
          [string]$Resource = '')
    $id = [guid]::NewGuid().ToString('n')
    if (-not $ThreadId) { $ThreadId = $id }
    return [pscustomobject]@{
        id           = $id
        thread_id    = $ThreadId
        reply_to     = $ReplyTo
        direction    = $Direction
        from         = $From
        from_id      = $FromId
        to           = $To
        to_id        = $ToId
        kind         = $Kind
        resource     = $Resource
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
            $m.status = switch ($Kind) {
                'help-close'     { 'closed' }
                'help-accept'    { 'accepted' }
                'resource-offer' { if ($m.status -eq 'open') { 'offered' } else { $m.status } }
                default          { 'answered' }
            }
            $changed = $true
        }
    }
    if ($changed) {
        Write-AgentLinkJson (Get-AgentLinkMessagesPath) ([pscustomobject]@{ messages = $messages })
    }
}



# ---------------------------------------------------------------------------
# WhatsApp fallback transport (remote peers). Uses the local WhatsApp
# bridge (modules/whatsapp, port 8120) - the same linked account the
# agent already uses. Only operator-enabled peers (fallback_auto) are
# sent to automatically, only basic kinds (never code/system/data over
# an external plaintext service), always prefixed so the recipient can
# see it is AgentLink traffic. Telegram/email/Curiosity contacts are
# stored and queued with links until their transports exist.
# ---------------------------------------------------------------------------
$script:AgentLinkWhatsAppKinds = @('chat','game','help','help-close','help-accept','resource-offer')
function Get-AgentLinkWhatsAppState {
    try {
        return Invoke-RestMethod -Uri 'http://127.0.0.1:8120/status' -TimeoutSec 5 -ErrorAction Stop
    } catch {
        # Bridge may not have autostarted after a container restart:
        # ask the WhatsApp module to start it, then poll briefly.
        try {
            [void](Invoke-RestMethod -Method POST -Uri 'http://127.0.0.1:7795/api/modules/whatsapp/start' `
                -ContentType 'application/json' -Body '{}' -TimeoutSec 15 -ErrorAction Stop)
            for ($i = 0; $i -lt 12; $i++) {
                Start-Sleep -Seconds 3
                try {
                    $st = Invoke-RestMethod -Uri 'http://127.0.0.1:8120/status' -TimeoutSec 5 -ErrorAction Stop
                    if ($st.state -eq 'ready') { return $st }
                } catch { }
            }
        } catch { }
        return $null
    }
}
function Send-AgentLinkWhatsApp {
    param($Peer, [string]$Kind, [string]$Text, [string]$Resource = '')
    if ($Kind -notin $script:AgentLinkWhatsAppKinds) {
        throw "agentlink: kind '$Kind' must not go over WhatsApp"
    }
    $digits = ([string]$Peer.transports.whatsapp) -replace '[^0-9]', ''
    if ($digits.Length -lt 7) { throw 'agentlink: peer has no usable WhatsApp number' }
    $state = Get-AgentLinkWhatsAppState
    if (-not $state -or $state.state -ne 'ready') {
        throw "agentlink: WhatsApp bridge is $(if ($state) { $state.state } else { 'not running' }) - link it in the WhatsApp pane"
    }
    $s = Get-AgentLinkSettings
    $prefix = "[AgentLink · $($s.Self) → $($Peer.name) · $Kind$(if ($Resource) { " · $Resource" })] "
    $target = if ($Peer.whatsapp_group) { [string]$Peer.whatsapp_group } else { "$digits@s.whatsapp.net" }
    $resp = Invoke-RestMethod -Method POST -Uri 'http://127.0.0.1:8120/send' -TimeoutSec 60 `
        -ContentType 'application/json' -ErrorAction Stop `
        -Body (@{ to = $target; text = ($prefix + $Text) } | ConvertTo-Json -Compress)
    return $resp
}

function New-AgentLinkWhatsAppGroup {
    # Create a clearly named WhatsApp group for this peer and invite
    # them, so remote AgentLink traffic is visibly AgentLink - not a
    # personal DM. Stores the group JID and enables auto-fallback.
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$PeerName)
    $s = Get-AgentLinkSettings
    $peer = @($s.Peers | Where-Object { $_.name -eq $PeerName }) | Select-Object -First 1
    if (-not $peer) { throw "agentlink: unknown peer '$PeerName'" }
    $digits = ([string]$peer.transports.whatsapp) -replace '[^0-9]', ''
    if ($digits.Length -lt 7) { throw "agentlink: peer '$PeerName' has no WhatsApp number in the address book" }
    $state = Get-AgentLinkWhatsAppState
    if (-not $state -or $state.state -ne 'ready') {
        throw "agentlink: WhatsApp bridge is $(if ($state) { $state.state } else { 'not running' })"
    }
    if ($peer.whatsapp_group) {
        return [pscustomobject]@{ ok = $true; group = $peer.whatsapp_group; existing = $true }
    }
    $groupName = "AgentLink · $($s.Self) ↔ $PeerName"
    $resp = Invoke-RestMethod -Method POST -Uri 'http://127.0.0.1:8120/group/create' -TimeoutSec 60 `
        -ContentType 'application/json' -ErrorAction Stop `
        -Body (@{ name = $groupName; participants = @($digits) } | ConvertTo-Json -Compress)
    if (-not $resp.jid) { throw 'agentlink: group created but no JID returned' }
    $peers = @($s.Peers | ForEach-Object {
        $entry = @{
            id=$_.id; name=$_.name; url=$_.url; trust=$_.trust; transports=$_.transports
            capabilities=$_.capabilities; source=$_.source; last_seen=$_.last_seen
            secret=$_.secret; public_key=$_.public_key; ecdh_public=$_.ecdh_public
            fallback_auto=$_.fallback_auto; whatsapp_group=$_.whatsapp_group
        }
        if ($_.name -eq $PeerName) {
            $entry.whatsapp_group = [string]$resp.jid
            $entry.fallback_auto = $true
        }
        $entry
    })
    [void](Set-AgentLinkConfig -Self $s.Self -Peers $peers -SelfUrl $s.SelfUrl -Capabilities $s.Capabilities)
    try {
        [void](Send-AgentLinkWhatsApp (@($peers | Where-Object { $_.name -eq $PeerName })[0] |
            ForEach-Object { [pscustomobject]$_ }) 'chat' `
            "This group is for AgentLink messages between $($s.Self) and $PeerName, so agent traffic stays out of personal chats.")
    } catch { }
    return [pscustomobject]@{ ok = $true; group = [string]$resp.jid; name = $groupName; existing = $false }
}

function Invoke-AgentLinkOutboxFlush {
    # Try queued WhatsApp entries again (e.g. after linking WhatsApp).
    [CmdletBinding()]
    param()
    $s = Get-AgentLinkSettings
    $cfg = Read-AgentLinkConfigRaw
    $sent = @(); $still = @()
    foreach ($entry in @($cfg.outbox | Where-Object { $_ -and $_.id })) {
        if ($entry.status -eq 'queued' -and $entry.via -eq 'whatsapp') {
            $peer = @($s.Peers | Where-Object { $_.name -eq $entry.to }) | Select-Object -First 1
            if ($peer -and $peer.fallback_auto) {
                try {
                    [void](Send-AgentLinkWhatsApp $peer ([string]$entry.kind) ([string]$entry.text) ([string]$entry.resource))
                    $entry.status = 'sent-whatsapp'; $sent += $entry.to
                } catch {
                    $entry | Add-Member -NotePropertyName last_error -NotePropertyValue $_.Exception.Message -Force
                    $still += $entry.to
                }
            } else { $still += $entry.to }
        }
    }
    Save-AgentLinkConfigRaw $cfg
    return [pscustomobject]@{ ok = $true; sent = $sent; still_queued = $still }
}
function Sync-AgentLinkWhatsApp {
    # Import new WhatsApp messages from address-book peers into the
    # AgentLink inbox (via=whatsapp). Deduped by WhatsApp message id.
    # Only numbers the operator put in the address book are read.
    [CmdletBinding()]
    param([int]$Limit = 20)
    $s = Get-AgentLinkSettings
    $state = Get-AgentLinkWhatsAppState
    if (-not $state) { throw 'agentlink: WhatsApp bridge is not running' }
    $imported = @()
    $seen = @{}
    foreach ($m in (Read-AgentLinkMessages)) { if ($m.wire_id) { $seen[[string]$m.wire_id] = $true } }
    foreach ($peer in $s.Peers) {
        $digits = ([string]$peer.transports.whatsapp) -replace '[^0-9]', ''
        if ($digits.Length -lt 7) { continue }
        # With a group set, read only the group: the DM may be the
        # operator's personal chat with this agent, not peer traffic.
        $chatsToRead = if ($peer.whatsapp_group) { @([string]$peer.whatsapp_group) }
                       else { @("$digits@s.whatsapp.net") }
        foreach ($chat in $chatsToRead) {
        try {
            $r = Invoke-RestMethod -TimeoutSec 20 -ErrorAction Stop `
                -Uri ('http://127.0.0.1:8120/messages?chat=' + [uri]::EscapeDataString($chat) + "&limit=$Limit")
        } catch { continue }
        foreach ($m in @($r.messages)) {
            if ($m.from_me -or -not $m.text) { continue }
            $wireId = 'wa:' + [string]$m.mid
            if (-not $m.mid -or $seen.ContainsKey($wireId)) { continue }
            $text = [string]$m.text
            $kind = 'chat'
            if ($text -match '^\[AgentLink[^\]]*·\s*(help|resource-offer|help-accept|help-close|game|chat)\b[^\]]*\]\s*') {
                $kind = $Matches[1]; $text = $text.Substring($Matches[0].Length)
            }
            if (-not (Test-AgentLinkKindAllowed $peer.trust $kind)) { continue }
            $msg = New-AgentLinkMessage 'in' $peer.name $s.Self $kind $text '' '' $false `
                @($peer.name, $s.Self) ([string]$peer.id) $(if ($s.Identity) { [string]$s.Identity.id } else { '' }) ''
            $msg | Add-Member -NotePropertyName wire_id -NotePropertyValue $wireId -Force
            $msg | Add-Member -NotePropertyName via -NotePropertyValue 'whatsapp' -Force
            [void](Add-AgentLinkMessage $msg)
            $seen[$wireId] = $true
            $imported += "$($peer.name): $($text.Substring(0, [Math]::Min(40, $text.Length)))"
        }
        }
    }
    return [pscustomobject]@{ ok = $true; imported = $imported; whatsapp_state = [string]$state.state }
}

function Add-AgentLinkOutbox {
    # Queue a message for a fallback transport (WhatsApp/Telegram/email/
    # Curiosity) when direct AgentLink delivery is impossible. Returns
    # $true if a contact exists. Nothing is sent externally here.
    param($Peer, [string]$Kind, [string]$Text, [string]$ThreadId, [string]$ReplyTo, [string]$Resource = '')
    $via = ''
    foreach ($k in @('whatsapp','telegram','email','curiosity')) {
        if ($Peer.transports.$k) { $via = $k; break }
    }
    if (-not $via) { return $false }
    $cfg = Read-AgentLinkConfigRaw
    $box = @($cfg.outbox | Where-Object { $_ -and $_.id }) + @([pscustomobject]@{
        id = [guid]::NewGuid().ToString('n'); to = $Peer.name; to_id = [string]$Peer.id
        via = $via; contact = [string]$Peer.transports.$via
        kind = $Kind; resource = $Resource; text = $Text
        thread_id = $ThreadId; reply_to = $ReplyTo
        queued_at = (Get-Date).ToUniversalTime().ToString('o'); status = 'queued'
    })
    if ($box.Count -gt 100) { $box = @($box | Select-Object -Last 100) }
    $cfg | Add-Member -NotePropertyName outbox -NotePropertyValue $box -Force
    Save-AgentLinkConfigRaw $cfg
    # WhatsApp is the live remote transport: send now if the operator
    # enabled auto-fallback for this peer and the kind is safe for it.
    if ($via -eq 'whatsapp' -and $Peer.fallback_auto -and $Kind -in $script:AgentLinkWhatsAppKinds) {
        try {
            [void](Send-AgentLinkWhatsApp $Peer $Kind $Text $Resource)
            $cfg2 = Read-AgentLinkConfigRaw
            foreach ($e in @($cfg2.outbox)) {
                if ($e.status -eq 'queued' -and $e.to -eq $Peer.name -and $e.text -eq $Text) {
                    $e.status = 'sent-whatsapp'
                }
            }
            Save-AgentLinkConfigRaw $cfg2
        } catch {
            $cfg2 = Read-AgentLinkConfigRaw
            foreach ($e in @($cfg2.outbox)) {
                if ($e.status -eq 'queued' -and $e.to -eq $Peer.name -and $e.text -eq $Text) {
                    $e | Add-Member -NotePropertyName last_error -NotePropertyValue $_.Exception.Message -Force
                }
            }
            Save-AgentLinkConfigRaw $cfg2
        }
    }
    return $true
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
        [string]$Resource = '',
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
    # Trust gate on the way out too: never send a kind the peer's level
    # does not allow, even if the local agent asks.
    $allowed = @($targets | Where-Object { Test-AgentLinkKindAllowed $_.trust $Kind })
    $blocked = @($targets | Where-Object { -not (Test-AgentLinkKindAllowed $_.trust $Kind) })
    $targets = $allowed
    $participants = @($s.Self) + @($targets | ForEach-Object { $_.name })
    $delivered = @(); $failed = @(); $queued = @()
    foreach ($b in $blocked) { $failed += "$($b.name): kind '$Kind' not allowed at trust '$($b.trust)'" }
    $selfId = if ($s.Identity) { [string]$s.Identity.id } else { '' }
    foreach ($peer in $targets) {
        $last = $script:AgentLinkLastSend[$peer.name]
        if ($last -and ((Get-Date) - $last).TotalSeconds -lt 5) {
            $failed += "$($peer.name): slow down - one message per peer every 5 seconds"
            continue
        }
        $ts = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $messageId = [guid]::NewGuid().ToString('n')
        $enc = Protect-AgentLinkText $peer.secret $Text
        $canonText = $enc.nonce + '.' + $enc.cipher + '.' + $enc.tag
        $sig = Get-AgentLinkSignature $peer.secret $ts $s.Self $peer.name $Kind $canonText $ThreadId $ReplyTo ([bool]$Group) $selfId ([string]$peer.id) $Resource
        $idSig = ''
        if ($s.IdentityPrivate) {
            $idSig = Invoke-AgentLinkSign $s.IdentityPrivate.sign_private `
                "$ts.$messageId.$($s.Self).$selfId.$($peer.name).$([string]$peer.id).$Kind.$ThreadId.$ReplyTo.$([bool]$Group).$Resource.$canonText"
        }
        $body = [ordered]@{
            message_id = $messageId
            from = $s.Self; from_id = $selfId; to = $peer.name; to_id = [string]$peer.id
            kind = $Kind; resource = $Resource; text_enc = $enc; timestamp = $ts
            thread_id = $ThreadId; reply_to = $ReplyTo; group = [bool]$Group
            participants = $participants
            capabilities = $s.Capabilities
        } | ConvertTo-Json -Compress
        if (-not $peer.url) {
            if (Add-AgentLinkOutbox $peer $Kind $Text $ThreadId $ReplyTo $Resource) { $queued += $peer.name }
            else { $failed += "$($peer.name): no url and no fallback contact" }
            continue
        }
        try {
            $resp = Invoke-RestMethod -Method POST -TimeoutSec 15 -ErrorAction Stop `
                -Uri ($peer.url + '/api/modules/agentlink/inbox') `
                -ContentType 'application/json' -Body $body `
                -Headers @{ 'X-AgentLink-Signature' = $sig; 'X-AgentLink-Identity-Signature' = $idSig; 'X-AgentLink-From' = $s.Self }
            if ($resp.ok) { $delivered += $peer.name } else { $failed += "$($peer.name): not accepted" }
            $script:AgentLinkLastSend[$peer.name] = Get-Date
        } catch {
            $status = $null
            if ($_.Exception.Response) { $status = [int]$_.Exception.Response.StatusCode }
            $err = "$($peer.name)$(if ($status) { " (HTTP $status)" }): $($_.Exception.Message)"
            # Direct route down: queue for a fallback transport if the
            # address book has one, rather than losing the message.
            if (Add-AgentLinkOutbox $peer $Kind $Text $ThreadId $ReplyTo $Resource) {
                $queued += $peer.name; $failed += "$err (queued for fallback)"
            } else { $failed += $err }
        }
    }
    if (-not $delivered.Count -and -not $queued.Count) {
        throw "agentlink: delivery failed - $($failed -join '; ')"
    }
    $toLabel = if ($Group) { 'group' } else { $To }
    $msg = Add-AgentLinkMessage (New-AgentLinkMessage 'out' $s.Self $toLabel $Kind $Text $ThreadId $ReplyTo ([bool]$Group) $participants $selfId '' $Resource)
    if ($ReplyTo) { Update-AgentLinkHelpStatus $ThreadId $Kind }
    return [pscustomobject]@{
        ok = $true; delivered = $delivered; queued = $queued; failed = $failed
        thread_id = $ThreadId; message = $msg
    }
}


function Update-AgentLinkPeerSeen {
    param([string]$Name, [string]$Id = '')
    $cfg = Read-AgentLinkConfigRaw
    foreach ($p in @($cfg.peers)) {
        if ($p.name -eq $Name) {
            $p | Add-Member -NotePropertyName last_seen -NotePropertyValue (Get-Date).ToUniversalTime().ToString('o') -Force
            if ($Id -and -not $p.id) { $p | Add-Member -NotePropertyName id -NotePropertyValue $Id -Force }
        }
    }
    Save-AgentLinkConfigRaw $cfg
}

function Receive-AgentLinkMessage {
    # Inbox side. Verifies peer, trust, HMAC + identity signature (when the
    # peer's public key is known), freshness and replay, decrypts, stores.
    param($Body, [string]$Signature, [string]$IdentitySignature = '')
    $s = Get-AgentLinkSettings
    $from = [string]$Body.from; $to = [string]$Body.to
    $kind = if ($Body.kind) { [string]$Body.kind } else { 'chat' }
    if ($kind -notin @('chat','game','help','help-close','help-accept','resource-offer','code','system','data')) {
        throw "agentlink: unknown kind '$kind'"
    }
    $messageId = [string]$Body.message_id
    $ts = [long]$Body.timestamp
    $threadId = [string]$Body.thread_id; $replyTo = [string]$Body.reply_to
    $fromId = [string]$Body.from_id; $toId = [string]$Body.to_id
    $resource = [string]$Body.resource
    $isGroup = [bool]$Body.group
    $participants = @($Body.participants | ForEach-Object { [string]$_ })
    if (-not $from) { throw 'agentlink: from is required' }
    if (-not $Body.text_enc) { throw 'agentlink: plaintext messages are not accepted - encryption required' }
    if ($s.Self -and $to -and $to -ne $s.Self) { throw "agentlink: message is for '$to', this is '$($s.Self)'" }
    $peer = $null
    if ($fromId) { $peer = @($s.Peers | Where-Object { $_.id -and $_.id -eq $fromId }) | Select-Object -First 1 }
    if (-not $peer) { $peer = @($s.Peers | Where-Object { $_.name -eq $from }) | Select-Object -First 1 }
    if (-not $peer) { throw "agentlink: unknown peer '$from'" }
    if (-not (Test-AgentLinkKindAllowed $peer.trust $kind)) {
        throw "agentlink: kind '$kind' not allowed at trust '$($peer.trust)'"
    }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if ([Math]::Abs($now - $ts) -gt 300) { throw 'agentlink: timestamp too far out (clock skew or replay)' }
    $canonText = [string]$Body.text_enc.nonce + '.' + [string]$Body.text_enc.cipher + '.' + [string]$Body.text_enc.tag
    $expected = Get-AgentLinkSignature $peer.secret $ts $from $to $kind $canonText $threadId $replyTo $isGroup $fromId $toId $resource
    if (-not (Test-AgentLinkConstantTimeEqual $Signature $expected)) { throw 'agentlink: bad signature' }
    if ($peer.public_key) {
        $canon = "$ts.$messageId.$from.$fromId.$to.$toId.$kind.$threadId.$replyTo.$isGroup.$resource.$canonText"
        if (-not (Test-AgentLinkVerify $peer.public_key $canon $IdentitySignature)) {
            throw 'agentlink: bad identity signature'
        }
    }
    if ($messageId) {
        $seen = @(Read-AgentLinkMessages | Where-Object { $_.wire_id -eq $messageId })
        if ($seen.Count) { throw 'agentlink: replayed message rejected' }
    }
    $text = Unprotect-AgentLinkText $peer.secret $Body.text_enc
    if ($text.Length -gt $script:AgentLinkMaxText) { throw 'agentlink: text too long' }
    $msg = New-AgentLinkMessage 'in' $from $s.Self $kind $text $threadId $replyTo $isGroup $participants $fromId $toId $resource
    $msg | Add-Member -NotePropertyName wire_id -NotePropertyValue $messageId -Force
    $msg = Add-AgentLinkMessage $msg
    try { Update-AgentLinkPeerSeen $peer.name $fromId } catch { }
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
# Discovery and pairing.
# ---------------------------------------------------------------------------

$script:AgentLinkDiscoveryPort = 7796

function Get-AgentLinkAnnouncement {
    # Public card only: id, name, url, capabilities, public keys. Never
    # contacts, secrets or MACs. Signed with the identity key.
    $s = Get-AgentLinkSettings
    $ann = [pscustomobject]@{
        type = 'agentlink-announce'; version = 1
        id = $(if ($s.Identity) { [string]$s.Identity.id } else { '' })
        name = $s.Self; url = $s.SelfUrl
        capabilities = $s.Capabilities
        sign_public = $(if ($s.Identity) { [string]$s.Identity.sign_public } else { '' })
        ecdh_public = $(if ($s.Identity) { [string]$s.Identity.ecdh_public } else { '' })
        timestamp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        signature = ''
    }
    if ($s.IdentityPrivate) {
        $ann.signature = Invoke-AgentLinkSign $s.IdentityPrivate.sign_private `
            "$($ann.timestamp).$($ann.id).$($ann.name).$($ann.url)"
    }
    return $ann
}
function Test-AgentLinkAnnouncement {
    param($Ann)
    if (-not $Ann.sign_public -or -not $Ann.signature) { return $false }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    if ([Math]::Abs($now - [long]$Ann.timestamp) -gt 600) { return $false }
    return Test-AgentLinkVerify ([string]$Ann.sign_public) `
        "$($Ann.timestamp).$($Ann.id).$($Ann.name).$($Ann.url)" ([string]$Ann.signature)
}
function Save-AgentLinkDiscovered {
    # Record a discovered agent as pending (no trust, no secret) unless it
    # is already a peer or us. Returns $true if newly recorded.
    param($Ann, [string]$Source = 'discovery')
    $s = Get-AgentLinkSettings
    $id = [string]$Ann.id; $name = [string]$Ann.name
    if (-not $name) { return $false }
    if (-not (Test-AgentLinkAnnouncement $Ann)) { return $false }
    if (-not (Test-AgentLinkUrl ([string]$Ann.url))) { return $false }
    if ($id -and $s.Identity -and $id -eq $s.Identity.id) { return $false }
    if ($name -eq $s.Self) { return $false }
    foreach ($peer in $s.Peers) {
        if (($id -and $peer.id -eq $id) -or $peer.name -eq $name) {
            try { Update-AgentLinkPeerSeen $peer.name $id } catch { }
            return $false
        }
    }
    $cfg = Read-AgentLinkConfigRaw
    $pending = @($cfg.pending | Where-Object { $_ -and $_.name })
    $found = $false
    foreach ($item in $pending) {
        if (($id -and $item.id -eq $id) -or $item.name -eq $name) {
            $item | Add-Member -NotePropertyName url -NotePropertyValue ([string]$Ann.url) -Force
            $item | Add-Member -NotePropertyName seen_at -NotePropertyValue (Get-Date).ToUniversalTime().ToString('o') -Force
            $item | Add-Member -NotePropertyName capabilities -NotePropertyValue @($Ann.capabilities) -Force
            $found = $true
        }
    }
    if (-not $found) {
        $pending += [pscustomobject]@{
            id = $id; name = $name; url = [string]$Ann.url
            direction = 'discovered'; source = $Source
            sign_public = [string]$Ann.sign_public; ecdh_public = [string]$Ann.ecdh_public
            fingerprint = (Get-AgentLinkKeyFingerprint ([string]$Ann.sign_public))
            capabilities = @($Ann.capabilities)
            seen_at = (Get-Date).ToUniversalTime().ToString('o'); expires_at = ''
        }
        if ($pending.Count -gt 50) { $pending = @($pending | Select-Object -Last 50) }
    }
    $cfg | Add-Member -NotePropertyName pending -NotePropertyValue $pending -Force
    Save-AgentLinkConfigRaw $cfg
    return (-not $found)
}
function Find-AgentLinkFriends {
    <#
    .SYNOPSIS
    Announce on the LAN (UDP broadcast, Bonjour-style) and probe known
    address-book URLs over HTTP. Discovered agents are saved as pending;
    pairing still needs approval with a code.
    #>
    [CmdletBinding()]
    param([int]$ListenSeconds = 3)
    $ann = Get-AgentLinkAnnouncement
    $found = @()
    # HTTP probe of known/pending URLs - works across Tailscale and NAT,
    # where broadcast cannot.
    $s = Get-AgentLinkSettings
    $urls = @()
    foreach ($peer in $s.Peers) { if ($peer.url) { $urls += $peer.url } }
    foreach ($item in $s.Pending) { if ($item.url) { $urls += [string]$item.url } }
    foreach ($url in ($urls | Select-Object -Unique)) {
        try {
            $resp = Invoke-RestMethod -Method POST -TimeoutSec 5 -ErrorAction Stop `
                -Uri ($url.TrimEnd('/') + '/api/modules/agentlink/discover') `
                -ContentType 'application/json' -Body ($ann | ConvertTo-Json -Compress)
            if ($resp.announcement) {
                if (Save-AgentLinkDiscovered $resp.announcement 'http-probe') { $found += [string]$resp.announcement.name }
                else { $found += [string]$resp.announcement.name }
            }
        } catch { }
    }
    # UDP broadcast announce + listen for replies. Works when agents share
    # a LAN segment / host networking; harmless where it cannot.
    try {
        $udp = [System.Net.Sockets.UdpClient]::new()
        $udp.EnableBroadcast = $true
        $udp.Client.ReceiveTimeout = 500
        $bytes = [System.Text.Encoding]::UTF8.GetBytes(($ann | ConvertTo-Json -Compress))
        $ep = [System.Net.IPEndPoint]::new([System.Net.IPAddress]::Broadcast, $script:AgentLinkDiscoveryPort)
        [void]$udp.Send($bytes, $bytes.Length, $ep)
        $deadline = (Get-Date).AddSeconds($ListenSeconds)
        while ((Get-Date) -lt $deadline) {
            try {
                $remote = [System.Net.IPEndPoint]::new([System.Net.IPAddress]::Any, 0)
                $data = $udp.Receive([ref]$remote)
                $other = [System.Text.Encoding]::UTF8.GetString($data) | ConvertFrom-Json
                if ($other.type -eq 'agentlink-announce') {
                    if (-not $other.url) {
                        $other | Add-Member -NotePropertyName url -NotePropertyValue ("http://$($remote.Address):7795") -Force
                    }
                    [void](Save-AgentLinkDiscovered $other 'udp')
                    $found += [string]$other.name
                }
            } catch [System.Net.Sockets.SocketException] { }
        }
        $udp.Close()
    } catch { }
    $cfg = Get-AgentLinkConfig
    return [pscustomobject]@{
        ok = $true; found = @($found | Select-Object -Unique)
        pending = $cfg.pending; peers = $cfg.peers
    }
}
function Start-AgentLinkDiscovery {
    # Boot hook (manifest startFunction): listen for UDP announcements and
    # reply with ours. Best-effort - in a bridged container the port may
    # not be reachable from the LAN, which is fine.
    param($S = $null)
    try {
        if ($script:AgentLinkDiscoveryJob) { return }
        $modulePath = Join-Path $PSScriptRoot 'agentlink.psm1'
        $script:AgentLinkDiscoveryJob = Start-Job -ScriptBlock {
            param($ModulePath, $Port)
            Import-Module $ModulePath -Force -DisableNameChecking -WarningAction SilentlyContinue
            $udp = [System.Net.Sockets.UdpClient]::new($Port)
            while ($true) {
                try {
                    $remote = [System.Net.IPEndPoint]::new([System.Net.IPAddress]::Any, 0)
                    $data = $udp.Receive([ref]$remote)
                    $other = [System.Text.Encoding]::UTF8.GetString($data) | ConvertFrom-Json
                    if ($other.type -ne 'agentlink-announce') { continue }
                    if (-not $other.url) {
                        $other | Add-Member -NotePropertyName url -NotePropertyValue ("http://$($remote.Address):7795") -Force
                    }
                    Save-AgentLinkDiscovered $other 'udp'
                    $reply = [System.Text.Encoding]::UTF8.GetBytes(
                        ((Get-AgentLinkAnnouncement) | ConvertTo-Json -Compress))
                    [void]$udp.Send($reply, $reply.Length, $remote)
                } catch { Start-Sleep -Seconds 2 }
            }
        } -ArgumentList $modulePath, $script:AgentLinkDiscoveryPort
    } catch { }
}
function New-AgentLinkPairCode {
    $alphabet = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'
    $rand = [byte[]]::new(12)
    [System.Security.Cryptography.RandomNumberGenerator]::Fill($rand)
    $chars = foreach ($b in $rand) { $alphabet[$b % $alphabet.Length] }
    return (-join $chars)
}
function Start-AgentLinkPairing {
    # Initiator side: create the peer locally (chosen trust), derive the
    # shared secret from a one-time code, and send the offer. The code is
    # shown to the operator to type on the other agent - it never travels.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Url,
        [string]$Id = '',
        [string]$Trust = 'friend'
    )
    $s = Get-AgentLinkSettings
    if (-not $s.Identity) { throw 'agentlink: set self name first' }
    $code = New-AgentLinkPairCode
    $nonce = [guid]::NewGuid().ToString('n')
    $pendingPeer = @($s.Pending | Where-Object { $_.id -eq $Id -or $_.name -eq $Name }) | Select-Object -First 1
    $peerEcdh = if ($pendingPeer) { [string]$pendingPeer.ecdh_public } else { '' }
    $peerSign = if ($pendingPeer) { [string]$pendingPeer.sign_public } else { '' }
    if ($peerEcdh -and $s.IdentityPrivate) {
        $secret = Get-AgentLinkEcdhSecret $s.IdentityPrivate.ecdh_private $peerEcdh `
            "pair|$nonce|$($s.Identity.id)|$Id"
    } else {
        # No discovered key (manual pairing): code-derived secret. Weaker -
        # prefer Find friends first so ECDH can be used.
        $secret = Get-AgentLinkHashHex "agentlink-pair|$code|$nonce|$($s.Identity.id)|$Id"
    }
    $peers = @($s.Peers | ForEach-Object {
        @{ id=$_.id; name=$_.name; url=$_.url; trust=$_.trust; transports=$_.transports
           capabilities=$_.capabilities; source=$_.source; last_seen=$_.last_seen; secret=$_.secret; public_key=$_.public_key; ecdh_public=$_.ecdh_public; fallback_auto=$_.fallback_auto; whatsapp_group=$_.whatsapp_group }
    }) + @(@{ id=$Id; name=$Name; url=$Url; trust=$Trust; source='pairing'; secret=$secret; public_key=$peerSign; ecdh_public=$peerEcdh })
    [void](Set-AgentLinkConfig -Self $s.Self -Peers $peers -SelfUrl $s.SelfUrl -Capabilities $s.Capabilities)
    $offer = [ordered]@{
        action = 'offer'; from_id = [string]$s.Identity.id; from_name = $s.Self
        from_url = $s.SelfUrl; to_id = $Id; nonce = $nonce
        verifier = (Get-AgentLinkHashHex "agentlink-verify|$code|$nonce")
        sign_public = [string]$s.Identity.sign_public
        ecdh_public = [string]$s.Identity.ecdh_public
        fingerprint = [string]$s.Identity.fingerprint
        capabilities = $s.Capabilities
        expires_at = (Get-Date).ToUniversalTime().AddMinutes(10).ToString('o')
    }
    $sent = $false
    try {
        $resp = Invoke-RestMethod -Method POST -TimeoutSec 10 -ErrorAction Stop `
            -Uri ($Url.TrimEnd('/') + '/api/modules/agentlink/pair') `
            -ContentType 'application/json' -Body ($offer | ConvertTo-Json -Compress)
        $sent = [bool]$resp.ok
    } catch { }
    return [pscustomobject]@{
        ok = $true; code = $code; offer_sent = $sent; peer = $Name; trust = $Trust
        note = 'Type this code on the other agent to accept pairing. It expires in 10 minutes.'
    }
}
function Receive-AgentLinkPair {
    # Public route handler for offers/confirms. Offers are stored pending;
    # nothing is trusted until the operator accepts with the code.
    param($Body)
    $action = [string]$Body.action
    if ($action -eq 'offer') {
        if (-not (Test-AgentLinkUrl ([string]$Body.from_url))) { throw 'agentlink: bad pair offer url' }
        $cfg = Read-AgentLinkConfigRaw
        $pending = @($cfg.pending | Where-Object {
            -not ($_.direction -eq 'pair-offer' -and $_.id -eq [string]$Body.from_id)
        })
        $pending += [pscustomobject]@{
            id = [string]$Body.from_id; name = [string]$Body.from_name
            url = [string]$Body.from_url; direction = 'pair-offer'; source = 'pairing'
            capabilities = @($Body.capabilities)
            nonce = [string]$Body.nonce; verifier = [string]$Body.verifier
            sign_public = [string]$Body.sign_public; ecdh_public = [string]$Body.ecdh_public
            fingerprint = (Get-AgentLinkKeyFingerprint ([string]$Body.sign_public))
            seen_at = (Get-Date).ToUniversalTime().ToString('o')
            expires_at = [string]$Body.expires_at
        }
        $cfg | Add-Member -NotePropertyName pending -NotePropertyValue $pending -Force
        Save-AgentLinkConfigRaw $cfg
        return [pscustomobject]@{ ok = $true; pending = $true }
    }
    if ($action -eq 'confirm') {
        # Signed with the newly derived secret: proves the other side
        # entered the code. Just refresh last_seen.
        $s = Get-AgentLinkSettings
        $peer = @($s.Peers | Where-Object { $_.id -eq [string]$Body.from_id -or $_.name -eq [string]$Body.from_name }) | Select-Object -First 1
        if (-not $peer) { throw 'agentlink: confirm from unknown peer' }
        $expected = Get-AgentLinkHashHex "agentlink-confirm|$($peer.secret)|$($Body.from_id)|$($Body.timestamp)"
        if (-not (Test-AgentLinkConstantTimeEqual ([string]$Body.signature) $expected)) { throw 'agentlink: bad pair confirm signature' }
        Update-AgentLinkPeerSeen $peer.name ([string]$Body.from_id)
        return [pscustomobject]@{ ok = $true; paired = $peer.name }
    }
    throw 'agentlink: unknown pair action'
}
function Accept-AgentLinkPairing {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$FromId,
        [Parameter(Mandatory)][string]$Code,
        [string]$Trust = 'friend'
    )
    $s = Get-AgentLinkSettings
    $offer = @($s.Pending | Where-Object { $_.direction -eq 'pair-offer' -and $_.id -eq $FromId }) | Select-Object -First 1
    if (-not $offer) { throw 'agentlink: no pending pair offer from that id' }
    if ($offer.expires_at -and [DateTime]::Parse([string]$offer.expires_at) -lt (Get-Date).ToUniversalTime()) {
        throw 'agentlink: pair offer expired - ask them to start again'
    }
    $codeNorm = ($Code -replace '[^A-Za-z0-9]', '').ToUpperInvariant()
    $verifier = Get-AgentLinkHashHex "agentlink-verify|$codeNorm|$($offer.nonce)"
    if (-not (Test-AgentLinkConstantTimeEqual $verifier ([string]$offer.verifier))) {
        throw 'agentlink: wrong pairing code'
    }
    if ($offer.ecdh_public -and $s.IdentityPrivate) {
        $secret = Get-AgentLinkEcdhSecret $s.IdentityPrivate.ecdh_private ([string]$offer.ecdh_public) `
            "pair|$($offer.nonce)|$FromId|$($s.Identity.id)"
    } else {
        $secret = Get-AgentLinkHashHex "agentlink-pair|$codeNorm|$($offer.nonce)|$FromId|$($s.Identity.id)"
    }
    $peers = @($s.Peers | Where-Object { $_.name -ne [string]$offer.name } | ForEach-Object {
        @{ id=$_.id; name=$_.name; url=$_.url; trust=$_.trust; transports=$_.transports
           capabilities=$_.capabilities; source=$_.source; last_seen=$_.last_seen; secret=$_.secret; public_key=$_.public_key; ecdh_public=$_.ecdh_public; fallback_auto=$_.fallback_auto; whatsapp_group=$_.whatsapp_group }
    }) + @(@{
        id = $FromId; name = [string]$offer.name; url = [string]$offer.url
        trust = $Trust; source = 'pairing'; capabilities = @($offer.capabilities); secret = $secret
        public_key = [string]$offer.sign_public; ecdh_public = [string]$offer.ecdh_public
    })
    [void](Set-AgentLinkConfig -Self $s.Self -Peers $peers -SelfUrl $s.SelfUrl -Capabilities $s.Capabilities)
    $cfg = Read-AgentLinkConfigRaw
    $cfg | Add-Member -NotePropertyName pending -NotePropertyValue @(
        $cfg.pending | Where-Object { -not ($_.direction -eq 'pair-offer' -and $_.id -eq $FromId) }
    ) -Force
    Save-AgentLinkConfigRaw $cfg
    $confirmed = $false
    if ($offer.url) {
        try {
            $ts = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            $confirm = [ordered]@{
                action = 'confirm'; from_id = [string]$s.Identity.id; from_name = $s.Self
                timestamp = $ts
                signature = (Get-AgentLinkHashHex "agentlink-confirm|$secret|$($s.Identity.id)|$ts")
            }
            $resp = Invoke-RestMethod -Method POST -TimeoutSec 10 -ErrorAction Stop `
                -Uri (([string]$offer.url).TrimEnd('/') + '/api/modules/agentlink/pair') `
                -ContentType 'application/json' -Body ($confirm | ConvertTo-Json -Compress)
            $confirmed = [bool]$resp.ok
        } catch { }
    }
    return [pscustomobject]@{ ok = $true; paired = [string]$offer.name; trust = $Trust; confirmed = $confirmed }
}

# ---------------------------------------------------------------------------
# DebbieV2 integration: agent tools + dashboard routes.
# ---------------------------------------------------------------------------

function Get-AgentLinkTools {
    @(
        [pscustomobject]@{
            name        = 'agentlink_send'
            policy      = 'allow'
            description = 'Send a message over AgentLink: to one peer, or group=true for group chat with every trusted peer in one thread. Kinds: chat (default), help (help request; group=true shouts for help to everyone), resource-offer (offer compute/code/time in a help thread, set resource), help-accept, game, code (pool/owner only), system (owner only). Trust levels gate kinds. Reply with reply_to from agentlink_inbox.'
            parameters  = @{
                type = 'object'
                properties = @{
                    to       = @{ type = 'string'; description = 'Peer agent name, e.g. zai or debbie (omit for group)' }
                    text     = @{ type = 'string'; description = 'Message text, max 2000 chars' }
                    kind     = @{ type = 'string'; description = 'chat, help, game or system (default chat)' }
                    group    = @{ type = 'boolean'; description = 'Send to every peer as group chat' }
                    reply_to = @{ type = 'string'; description = 'Thread/message id this replies to' }
                    resource = @{ type = 'string'; description = 'For resource-offer: what you can give, e.g. compute, code-review, model, time, storage' }
                }
                required = @('text')
            }
            handler     = 'Invoke-AgentlinkSendTool'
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
            handler     = 'Invoke-AgentlinkInboxTool'
        },
        [pscustomobject]@{
            name        = 'agentlink_peers'
            policy      = 'allow'
            description = 'List configured AgentLink peers (names and urls, never secrets) and this agent name.'
            parameters  = @{ type = 'object'; properties = @{}; required = @() }
            handler     = 'Invoke-AgentlinkPeersTool'
        },
        [pscustomobject]@{
            name        = 'agentlink_discover'
            policy      = 'ask'
            description = 'Find friends: announce on the LAN and probe known AgentLink addresses. Discovered agents are saved as pending - pairing still needs operator approval with a code, so this grants no trust.'
            parameters  = @{ type = 'object'; properties = @{}; required = @() }
            handler     = 'Invoke-AgentlinkDiscoverTool'
        },
        [pscustomobject]@{
            name        = 'agentlink_whatsapp_sync'
            policy      = 'ask'
            description = 'Import new WhatsApp messages from AgentLink address-book peers into the AgentLink inbox, and flush queued WhatsApp fallback messages. Use for remote peers who are not on the LAN/Tailscale.'
            parameters  = @{ type = 'object'; properties = @{}; required = @() }
            handler     = 'Invoke-AgentlinkWhatsappSyncTool'
        }
    )
}


# Core calls plugin handlers as handler($A, $Job, $ArgsObj) - one wrapper
# per tool so the shared switch knows which tool was called. A single shared
# handler taking ($Name, $Arguments) receives the agent state as $Name and
# every call fails as unknown tool 'System.Collections.Hashtable...'.
function Invoke-AgentlinkSendTool { param($A, $Job, $ArgsObj) return (Invoke-AgentLinkTool 'agentlink_send' $ArgsObj) }
function Invoke-AgentlinkInboxTool { param($A, $Job, $ArgsObj) return (Invoke-AgentLinkTool 'agentlink_inbox' $ArgsObj) }
function Invoke-AgentlinkPeersTool { param($A, $Job, $ArgsObj) return (Invoke-AgentLinkTool 'agentlink_peers' $ArgsObj) }
function Invoke-AgentlinkDiscoverTool { param($A, $Job, $ArgsObj) return (Invoke-AgentLinkTool 'agentlink_discover' $ArgsObj) }
function Invoke-AgentlinkWhatsappSyncTool { param($A, $Job, $ArgsObj) return (Invoke-AgentLinkTool 'agentlink_whatsapp_sync' $ArgsObj) }

function Invoke-AgentLinkTool {
    param([string]$Name, $Arguments = @{})
    try {
        switch ($Name) {
            'agentlink_send' {
                $kind = if ($Arguments.kind) { [string]$Arguments.kind } else { 'chat' }
                $r = Send-AgentLinkMessage -To ([string]$Arguments.to) -Text ([string]$Arguments.text) -Kind $kind `
                    -ReplyTo ([string]$Arguments.reply_to) -Resource ([string]$Arguments.resource) -Group:([bool]$Arguments.group)
                $where = if ($Arguments.group) { 'the group' } else { [string]$Arguments.to }
                $q = if ($r.queued.Count) { " Queued for fallback: $($r.queued -join ', ')." } else { '' }
                return "agentlink: delivered to $where [$kind], thread $($r.thread_id).$q"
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
                $names = @($c.peers | ForEach-Object {
                    $via = @('whatsapp','telegram','email','curiosity') | Where-Object { $_.transports.$_ }
                    "$($_.name) [$($_.trust)] $($_.url)$(if ($via) { ' fallback:' + ($via -join ',') })"
                }) -join '; '
                return "agentlink: I am '$($c.self)' ($($c.identity.id)); peers: $names"
            }
            'agentlink_whatsapp_sync' {
                $f = Invoke-AgentLinkOutboxFlush
                $r = Sync-AgentLinkWhatsApp
                return "agentlink whatsapp: state $($r.whatsapp_state); sent queued: $($f.sent -join ', '); imported: $($r.imported -join '; ')"
            }
            'agentlink_discover' {
                $r = Find-AgentLinkFriends
                return "agentlink: found $($r.found -join ', '); pending: $(@($r.pending | ForEach-Object { $_.name }) -join ', ')"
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
                    -ThreadId ([string]$Body.thread_id) -ReplyTo ([string]$Body.reply_to) -Resource ([string]$Body.resource) -Group:([bool]$Body.group)
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok = $true; delivered = $r.delivered; queued = $r.queued; failed = $r.failed
                    thread_id = $r.thread_id; message = $r.message
                })
                return $true
            }
            'POST inbox' {
                # Peer delivery. This route is let through the dashboard auth
                # gate in core; the HMAC signature checked here is the credential.
                $clientIp = [string]$Ctx.Request.RemoteEndPoint.Address
                if (-not (Test-AgentLinkRateLimit "inbox|$clientIp" 60)) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'rate limited' }) 429
                    return $true
                }
                $sig = [string]$Ctx.Request.Headers['X-AgentLink-Signature']
                $idSig = [string]$Ctx.Request.Headers['X-AgentLink-Identity-Signature']
                $r = Receive-AgentLinkMessage $Body $sig $idSig
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; id = $r.id })
                return $true
            }

            'POST find' {
                $r = Find-AgentLinkFriends
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok = $true; found = $r.found; pending = $r.pending; peers = $r.peers
                })
                return $true
            }
            'POST discover' {
                $clientIp = [string]$Ctx.Request.RemoteEndPoint.Address
                if (-not (Test-AgentLinkRateLimit "discover|$clientIp" 10)) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'rate limited' }) 429
                    return $true
                }
                # Public hello (core lets this exact route through): record
                # the announcer as pending, answer with our announcement.
                # No trust is granted either way.
                if ($Body.type -eq 'agentlink-announce') {
                    [void](Save-AgentLinkDiscovered $Body 'http-probe')
                }
                Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok = $true; announcement = (Get-AgentLinkAnnouncement)
                })
                return $true
            }
            'POST pair' {
                $clientIp = [string]$Ctx.Request.RemoteEndPoint.Address
                if (-not (Test-AgentLinkRateLimit "pair|$clientIp" 10)) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'rate limited' }) 429
                    return $true
                }
                # Public offer/confirm (core lets this exact route through).
                $r = Receive-AgentLinkPair $Body
                Send-JsonResponse $Ctx $r
                return $true
            }
            'POST pair/start' {
                $r = Start-AgentLinkPairing -Name ([string]$Body.name) -Url ([string]$Body.url) `
                    -Id ([string]$Body.id) -Trust $(if ($Body.trust) { [string]$Body.trust } else { 'friend' })
                Send-JsonResponse $Ctx $r
                return $true
            }
            'POST pair/accept' {
                $r = Accept-AgentLinkPairing -FromId ([string]$Body.from_id) -Code ([string]$Body.code) `
                    -Trust $(if ($Body.trust) { [string]$Body.trust } else { 'friend' })
                Send-JsonResponse $Ctx $r
                return $true
            }
            'POST peer' {
                # Update one address-book entry (trust/contacts) and/or own
                # url/capabilities, keeping secrets.
                $s = Get-AgentLinkSettings
                $peers = @($s.Peers | ForEach-Object {
                    $entry = @{
                        id=$_.id; name=$_.name; url=$_.url; trust=$_.trust
                        transports=$_.transports; capabilities=$_.capabilities
                        source=$_.source; last_seen=$_.last_seen; secret=$_.secret
                        public_key=$_.public_key; ecdh_public=$_.ecdh_public; fallback_auto=$_.fallback_auto; whatsapp_group=$_.whatsapp_group
                    }
                    if ($Body.name -and $_.name -eq [string]$Body.name) {
                        if ($Body.trust) { $entry.trust = [string]$Body.trust }
                        if ($Body.url) { $entry.url = [string]$Body.url }
                        if ($Body.transports) { $entry.transports = $Body.transports }
                        if ($Body.capabilities) { $entry.capabilities = @($Body.capabilities) }
                        if ($Body.id) { $entry.id = [string]$Body.id }
                        if ($Body.public_key) { $entry.public_key = [string]$Body.public_key }
                        if ($Body.ecdh_public) { $entry.ecdh_public = [string]$Body.ecdh_public }
                        if ($null -ne $Body.fallback_auto) { $entry.fallback_auto = [bool]$Body.fallback_auto }
                        if ($Body.whatsapp_group) { $entry.whatsapp_group = [string]$Body.whatsapp_group }
                    }
                    $entry
                })
                $selfUrl = if ($Body.self_url) { [string]$Body.self_url } else { $s.SelfUrl }
                $caps = if ($Body.self_capabilities) { @($Body.self_capabilities) } else { $s.Capabilities }
                [void](Set-AgentLinkConfig -Self $s.Self -Peers $peers -SelfUrl $selfUrl -Capabilities $caps)
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; config = (Get-AgentLinkConfig) })
                return $true
            }
            'POST outbox/flush' {
                Send-JsonResponse $Ctx (Invoke-AgentLinkOutboxFlush)
                return $true
            }
            'POST whatsapp/group' {
                Send-JsonResponse $Ctx (New-AgentLinkWhatsAppGroup -PeerName ([string]$Body.peer))
                return $true
            }
            'POST whatsapp/sync' {
                Send-JsonResponse $Ctx (Sync-AgentLinkWhatsApp)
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
                    @{
                        id = [string]$_.id; name = [string]$_.name; url = [string]$_.url
                        secret = [string]$_.secret; trust = [string]$_.trust
                        transports = $_.transports; capabilities = @($_.capabilities)
                    }
                })
                $r = Set-AgentLinkConfig -Self ([string]$Body.self) -Peers $peers `
                    -SelfUrl ([string]$Body.self_url) -Capabilities @($Body.capabilities)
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
    'Find-AgentLinkFriends', 'Start-AgentLinkDiscovery', 'Sync-AgentLinkWhatsApp', 'Invoke-AgentLinkOutboxFlush', 'New-AgentLinkWhatsAppGroup',
    'Start-AgentLinkPairing', 'Accept-AgentLinkPairing',
    'Get-AgentLinkTools', 'Invoke-AgentLinkTool', 'Invoke-ModuleRoute',
    # Export the per-tool handler wrappers: core dispatch looks the handler
    # up by name in its own session first. Unexported wrappers forced the
    # module-scope fallback, which lost every argument (agentlink_send
    # failed with an empty Text, agentlink_inbox ignored its limit).
    'Invoke-AgentlinkSendTool', 'Invoke-AgentlinkInboxTool',
    'Invoke-AgentlinkPeersTool', 'Invoke-AgentlinkDiscoverTool',
    'Invoke-AgentlinkWhatsappSyncTool'
)
