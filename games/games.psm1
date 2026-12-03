# modules\games\games.psm1
#
# The Game House: a referee engine for turn-based games between crew bots and the
# operator. The rules of each game live in a pack (modules\<pack>\rules.psm1 with a
# "game" block in its manifest); this module owns the table - seats, turns, the
# move log, notifications and storage - and never knows a game's rules itself.
#
# The one design rule that makes small local models able to play: the engine is
# the referee and the model only *chooses*. Every turn hands the bot a compact
# view of what its seat can see plus the legal moves, and a move that is not in
# that list is refused and re-asked once. Nothing the model invents can corrupt
# the state.

$script:AppRoot = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$script:HttpModule = Join-Path $script:AppRoot 'http.psm1'
if (Test-Path -LiteralPath $script:HttpModule) {
    Import-Module $script:HttpModule -Force -DisableNameChecking -WarningAction SilentlyContinue
}

# ---- storage ----------------------------------------------------------------

function Get-GamesSqlite {
    $exe = Join-Path (Join-Path $script:AppRoot 'vendor\sqlite') 'sqlite3.exe'
    if (-not (Test-Path -LiteralPath $exe)) {
        # V2: the container ships sqlite3 on PATH instead of the Windows binary.
        $cmd = Get-Command 'sqlite3' -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
        throw 'sqlite3 is missing (vendor binary absent and not on PATH)'
    }
    return $exe
}

function Get-GamesDbPath {
    return (Join-Path (Join-Path $script:AppRoot 'jobs') 'games.db')
}

function ConvertTo-GamesSql {
    # String literals for SQL, single quotes doubled.
    param($Value)
    if ($null -eq $Value) { return 'NULL' }
    return "'" + ([string]$Value).Replace("'", "''") + "'"
}

function Get-GamesNow {
    return ((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))
}

function Invoke-GamesQuery {
    param([string]$Sql)
    $exe = Get-GamesSqlite
    $out = & $exe -json (Get-GamesDbPath) $Sql 2>&1
    if ($LASTEXITCODE -ne 0) { throw ('games db: ' + ($out | Out-String)) }
    if (-not $out) { return @() }
    try { return @(($out -join "`n") | ConvertFrom-Json) } catch { return @() }
}

function Invoke-GamesExec {
    param([string]$Sql)
    $exe = Get-GamesSqlite
    $out = & $exe (Get-GamesDbPath) $Sql 2>&1
    if ($LASTEXITCODE -ne 0) { throw ('games db: ' + ($out | Out-String)) }
    return $out
}

$script:GamesDbReady = $false

function Confirm-GamesDb {
    # Idempotent schema, applied on first use (an upgrade must add tables to an
    # existing jobs\games.db, not only when the file is missing).
    if ($script:GamesDbReady) { return }
    $sql = @'
CREATE TABLE IF NOT EXISTS games (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    pack TEXT NOT NULL,
    title TEXT,
    status TEXT NOT NULL DEFAULT 'live',
    seats TEXT NOT NULL,
    state TEXT NOT NULL,
    turn INTEGER NOT NULL DEFAULT 0,
    pending TEXT,
    winner TEXT,
    created TEXT NOT NULL,
    updated TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS games_status ON games(status);
CREATE TABLE IF NOT EXISTS game_moves (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    game_id INTEGER NOT NULL,
    seat INTEGER NOT NULL,
    move TEXT NOT NULL,
    note TEXT,
    metrics TEXT,
    created TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS games_moves_game ON game_moves(game_id);
CREATE TABLE IF NOT EXISTS game_chat (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    game_id INTEGER NOT NULL,
    seat INTEGER NOT NULL DEFAULT -1,
    name TEXT,
    text TEXT NOT NULL,
    source TEXT,
    at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS game_chat_game ON game_chat(game_id);
-- The house's memory of people, for the AI host: games finished, wins, a losing
-- streak and the last table. Kept under the old name for the migration below; the
-- live table is game_people, keyed by the person (contact) rather than the label.
CREATE TABLE IF NOT EXISTS game_players (
    name TEXT PRIMARY KEY,
    finished INTEGER NOT NULL DEFAULT 0,
    wins INTEGER NOT NULL DEFAULT 0,
    loss_streak INTEGER NOT NULL DEFAULT 0,
    last_title TEXT,
    last_at TEXT
);
-- A person, not a label. "person" is 'c:<contact key>' when the seat came from a
-- contact, else 'tel:<digits>' or 'name:<label>'. A seat renamed from "Derek" to
-- "Derek B" stays the same player; two Dereks on two tables stay two people.
CREATE TABLE IF NOT EXISTS game_people (
    person TEXT PRIMARY KEY,
    name TEXT,
    contact TEXT,
    finished INTEGER NOT NULL DEFAULT 0,
    wins INTEGER NOT NULL DEFAULT 0,
    loss_streak INTEGER NOT NULL DEFAULT 0,
    last_title TEXT,
    last_at TEXT
);
-- An invite *ticket*: the guest link carries this, not the seat key. It names one
-- seat at one table and nothing else; redeeming it needs a code sent to the
-- person's phone or email (game_claims), and only then is a session minted.
CREATE TABLE IF NOT EXISTS game_claims (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    ticket TEXT NOT NULL,
    code TEXT NOT NULL,
    channel TEXT,
    sent_to TEXT,
    created TEXT NOT NULL,
    expires TEXT NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0,
    used TEXT
);
CREATE INDEX IF NOT EXISTS game_claims_ticket ON game_claims(ticket);
-- A verified guest browser. The token is in the pa_guest cookie, which is HttpOnly
-- and scoped to the games API, so a page script cannot read it and no other part
-- of the app ever receives it.
CREATE TABLE IF NOT EXISTS game_guests (
    token TEXT PRIMARY KEY,
    person TEXT NOT NULL,
    name TEXT,
    contact TEXT,
    created TEXT NOT NULL,
    seen TEXT,
    ip TEXT
);
-- A one-shot marker. The move from labels to people must run once and never again:
-- with INSERT OR IGNORE re-running on every import, a row somebody deleted (a test,
-- or an operator clearing a record) came back on the next restart.
CREATE TABLE IF NOT EXISTS game_meta (
    key TEXT PRIMARY KEY,
    value TEXT
);
'@
    [void](Invoke-GamesExec $sql)
    # A database created before metrics existed needs the column adding. SQLite
    # has no IF NOT EXISTS for ALTER, so the duplicate-column complaint is the
    # success case on an upgrade.
    try { [void](Invoke-GamesExec 'ALTER TABLE game_moves ADD COLUMN metrics TEXT;') } catch { }
    # A table may be mirrored to a WhatsApp group (the social side of a game).
    try { [void](Invoke-GamesExec 'ALTER TABLE games ADD COLUMN groupjid TEXT;') } catch { }
    # A read-only key for people who want to watch without taking a seat. Its own
    # column, because it is not a seat and is never handed to a player.
    try { [void](Invoke-GamesExec 'ALTER TABLE games ADD COLUMN watchkey TEXT;') } catch { }
    # The WhatsApp message id, so a poll cannot post the same line twice.
    try { [void](Invoke-GamesExec 'ALTER TABLE game_chat ADD COLUMN wamid TEXT;') } catch { }
    # Tables opened before identity existed carry no ticket, no contact key and no
    # email on their seats. Nothing is backfilled here: a ticket is minted on demand
    # by Get-GamesSeatTicket, and a seat without a contact can only use a code the
    # host reads out (see Get-GamesClaims).
    # One-time move from labels to people: a row recorded before this change is keyed
    # by its display name, which is the only identity it had. The marker makes it
    # run exactly once - without it, a record somebody deleted was re-inserted from
    # the legacy table on the next import, which is the worst of both worlds.
    try {
        $migrated = @(Invoke-GamesQuery "SELECT value FROM game_meta WHERE key = 'migrated_players';")
        if (-not $migrated.Count) {
            [void](Invoke-GamesExec @'
INSERT OR IGNORE INTO game_people (person, name, finished, wins, loss_streak, last_title, last_at)
SELECT 'name:' || name, name, finished, wins, loss_streak, last_title, last_at FROM game_players;
'@)
            [void](Invoke-GamesExec ('INSERT OR REPLACE INTO game_meta (key, value) VALUES (''migrated_players'', ' + (ConvertTo-GamesSql (Get-Date).ToString('o')) + ');'))
        }
    } catch { }
    $script:GamesDbReady = $true
}

# ---- packs ------------------------------------------------------------------

function Get-GamesPacks {
    # Every installed module whose manifest declares a "game" block is a pack.
    $out = @()
    foreach ($d in @(Get-ChildItem -LiteralPath (Join-Path $script:AppRoot 'modules') -Directory -ErrorAction SilentlyContinue)) {
        $mf = Join-Path $d.FullName 'module.json'
        if (-not (Test-Path -LiteralPath $mf)) { continue }
        $m = $null
        try { $m = Get-Content -LiteralPath $mf -Raw -ErrorAction Stop | ConvertFrom-Json } catch { continue }
        if (-not $m.game -or -not $m.game.name) { continue }
        $rules = Join-Path $d.FullName ($d.Name + '.psm1')
        if (-not (Test-Path -LiteralPath $rules)) { continue }
        $out += [pscustomobject]@{
            pack       = [string]$m.name
            label      = [string]$(if ($m.label) { $m.label } else { $m.game.name })
            minPlayers = [int]$m.game.minPlayers
            maxPlayers = [int]$m.game.maxPlayers
            teams      = [bool]$m.game.teams
            # How many tool calls one turn may take: Connect 4 is one move per turn,
            # Risk is a deploy/attack/fortify sequence.
            turnSteps  = $(if ($m.game.turnSteps) { [int]$m.game.turnSteps } else { 3 })
            rules      = $rules
        }
    }
    return @($out | Sort-Object label)
}

function Get-GamesRules {
    # Load a pack's rules module into this session. The file is named after the
    # pack (modules\connect4\connect4.psm1) so the module NAME is unique per pack;
    # a shared name like rules.psm1 would make Import-Module replace one pack's
    # rules with another's. -Force keeps a pack upgrade honest without a restart.
    param([string]$Pack)
    $p = @(Get-GamesPacks | Where-Object { $_.pack -eq $Pack })
    if (-not $p.Count) { throw ("no game pack called '{0}' is installed" -f $Pack) }
    return (Import-Module $p[0].rules -Force -PassThru -DisableNameChecking -WarningAction SilentlyContinue)
}

function Invoke-GamesRules {
    # Call a rules function inside the pack module's own scope.
    param($Rules, [string]$Fn, $Params)
    return (& $Rules { param($f, $pp) & (Get-Command $f -CommandType Function -ErrorAction Stop) @pp } $Fn $Params)
}

function Get-GamesRulesText {
    # The rules a person reads before or during a game. They live with the pack, not
    # in this page: a pack ships `rules.md` (or names its own file in module.json's
    # `game.rules`), and a pack that prefers to build them can export `Get-Rules`.
    # Nothing here is per-table state, so this is the same answer for every table.
    param([string]$Pack)

    $packs = @(Get-GamesPacks | Where-Object { $_.pack -eq $Pack })
    if (-not $packs.Count) { throw ("no game pack called '{0}' is installed" -f $Pack) }
    $p = $packs[0]
    $dir = Split-Path -Parent $p.rules
    $file = 'rules.md'
    try {
        $m = Get-Content -LiteralPath (Join-Path $dir 'module.json') -Raw -ErrorAction Stop | ConvertFrom-Json
        if ($m.game -and $m.game.rules) { $file = [string]$m.game.rules }
    } catch { }
    $path = Join-Path $dir $file
    $md = ''
    $source = ''
    if (Test-Path -LiteralPath $path) {
        try {
            $md = [string][System.IO.File]::ReadAllText($path)
            $source = $file
        } catch { $md = '' }
    }
    if (-not $md.Trim()) {
        try {
            $rules = Get-GamesRules $Pack
            if ($rules.ExportedFunctions.ContainsKey('Get-Rules')) {
                $md = [string](Invoke-GamesRules $rules 'Get-Rules' @{})
                $source = 'generated'
            }
        } catch { $md = '' }
    }
    if (-not $md.Trim()) {
        $md = 'This game has no rules text yet. The table shows every move you may make, so it can still be played.'
        $source = 'none'
    }
    return [pscustomobject]@{
        ok = $true; pack = [string]$p.pack; label = [string]$p.label
        markdown = $md.Trim(); source = $source
        players = ('{0}-{1}' -f $p.minPlayers, $p.maxPlayers)
    }
}

# ---- engine -----------------------------------------------------------------

function New-GamesGame {
    param($S, [string]$Pack, $Seats, [string]$Title = '', [string]$As = '')

    $packs = @(Get-GamesPacks | Where-Object { $_.pack -eq $Pack })
    if (-not $packs.Count) { throw ("no game pack called '{0}' is installed" -f $Pack) }
    $p = $packs[0]

    # Seats: an ordered list. A bot seat names a crew slug. A human seat belongs to
    # a *contact* - a name and optionally a phone - and carries a random invite key,
    # which is what a guest uses instead of an account: /games?table=4&key=...
    # Nothing here creates a login.
    $host = ($As -in @('local', 'token', ''))
    $clean = @()
    $i = 0
    foreach ($s in @($Seats)) {
        if (-not $s) { continue }
        $kind = ([string]$s.kind).ToLowerInvariant()
        if ($kind -notin @('human', 'bot')) { $kind = 'human' }
        $who = ([string]$s.who).Trim()
        if ($kind -eq 'human' -and -not $host) { $who = $As }
        if (-not $who) { $who = $(if ($kind -eq 'human') { 'operator' } else { '' }) }
        if ($kind -eq 'bot' -and -not $who) { throw ('a bot seat needs the bot slug in seat ' + ($i + 1)) }
        $label = ([string]$s.name).Trim()
        if (-not $label) {
            $label = $(if ($kind -eq 'human') { $(if ($who -eq 'operator') { 'Operator' } else { $who }) } else { $who })
        }
        $contact = ([string]$s.contact).Trim()
        $contactKey = ([string]$s.contactKey).Trim()
        $email = ([string]$s.email).Trim()
        $key = $(if ($kind -eq 'human') { [guid]::NewGuid().ToString('n').Substring(0, 10) } else { '' })
        # The ticket is what the invite link carries. The key is the seat's real
        # authority and is only handed to this browser after the person proves they
        # can receive at the contact's phone or email; a direct key link still works
        # for a test table or a tablet.
        $ticket = $(if ($kind -eq 'human') { [guid]::NewGuid().ToString('n').Substring(0, 16) } else { '' })
        $clean += [pscustomobject]@{
            i = $i; kind = $kind; who = $who; name = $label
            team = ([string]$s.team).Trim(); contact = $contact
            contactKey = $contactKey; email = $email; key = $key; ticket = $ticket
        }
        $i++
    }
    if ($clean.Count -lt $p.minPlayers -or $clean.Count -gt $p.maxPlayers) {
        throw ($p.label + ' wants between ' + $p.minPlayers + ' and ' + $p.maxPlayers + ' players (got ' + $clean.Count + ')')
    }

    Confirm-GamesDb
    $rules = Get-GamesRules $Pack
    $state = Invoke-GamesRules $rules 'New-GameState' @{ Seats = $clean }
    $now = Get-GamesNow
    $title = $(if ($Title.Trim()) { $Title.Trim() } else { $p.label })
    $seatsJson = ($clean | ConvertTo-Json -Depth 6 -Compress)
    $stateJson = ($state | ConvertTo-Json -Depth 10 -Compress)
    [void](Invoke-GamesExec ('INSERT INTO games (pack, title, status, seats, state, turn, created, updated) VALUES (' +
        (ConvertTo-GamesSql $Pack) + ', ' + (ConvertTo-GamesSql $title) + ", 'live', " +
        (ConvertTo-GamesSql $seatsJson) + ', ' + (ConvertTo-GamesSql $stateJson) + ', 0, ' +
        (ConvertTo-GamesSql $now) + ', ' + (ConvertTo-GamesSql $now) + ');'))
    $row = @(Invoke-GamesQuery 'SELECT id FROM games ORDER BY id DESC LIMIT 1')[0]
    Write-GamesLogLine -Id ([int]$row.id) -Seat -1 -Move 'table opened' -Note ($title + ' (' + (($clean | ForEach-Object { $_.name }) -join ' vs ') + ')')
    return (Get-GamesGame -S $S -Id ([int]$row.id))
}

function Get-GamesRow {
    param([int]$Id)
    Confirm-GamesDb
    $rows = @(Invoke-GamesQuery ('SELECT * FROM games WHERE id = ' + $Id))
    if (-not $rows.Count) { throw ("no game with id $Id") }
    return $rows[0]
}

function Save-GamesRow {
    param([int]$Id, [string]$State, [int]$Turn, [string]$Status, [string]$Winner, [string]$Pending)
    $now = Get-GamesNow
    [void](Invoke-GamesExec ('UPDATE games SET state = ' + (ConvertTo-GamesSql $State) +
        ', turn = ' + $Turn + ', status = ' + (ConvertTo-GamesSql $Status) +
        ', winner = ' + (ConvertTo-GamesSql $Winner) +
        ', pending = ' + $(if ($Pending) { (ConvertTo-GamesSql $Pending) } else { 'NULL' }) +
        ', updated = ' + (ConvertTo-GamesSql $now) + ' WHERE id = ' + $Id + ';'))
}

function Write-GamesLogLine {
    param([int]$Id, [int]$Seat, [string]$Move, [string]$Note, [string]$Metrics = '')
    Confirm-GamesDb
    [void](Invoke-GamesExec ('INSERT INTO game_moves (game_id, seat, move, note, metrics, created) VALUES (' +
        $Id + ', ' + $Seat + ', ' + (ConvertTo-GamesSql $Move) + ', ' + (ConvertTo-GamesSql $Note) + ', ' +
        (ConvertTo-GamesSql $Metrics) + ', ' + (ConvertTo-GamesSql (Get-GamesNow)) + ');'))
}

function Get-GamesChat {
    # The last N lines of a table's chat, oldest first, so the page can print it
    # in order and an agent can read the room.
    param([int]$Id, [int]$Limit = 60)

    Confirm-GamesDb
    if ($Limit -lt 1) { $Limit = 60 }
    if ($Limit -gt 300) { $Limit = 300 }
    $rows = @(Invoke-GamesQuery ('SELECT id, seat, name, text, source, at FROM game_chat WHERE game_id = ' + $Id +
            ' ORDER BY id DESC LIMIT ' + $Limit + ';'))
    $out = @()
    for ($i = @($rows).Count - 1; $i -ge 0; $i--) {
        $r = $rows[$i]
        if (-not $r) { continue }
        $out += [pscustomobject]@{
            id     = [int]$r.id
            seat   = [int]$r.seat
            name   = [string]$r.name
            text   = [string]$r.text
            source = [string]$r.source
            at     = [string]$r.at
        }
    }
    return @($out)
}

function Add-GamesChat {
    # One line in a table's chat. `source` says how it arrived - page, whatsapp,
    # agent - because the same line can come from three doors and the log should
    # not pretend otherwise.
    param([int]$Id, [string]$Text, [int]$Seat = -1, [string]$Name = '', [string]$Source = 'page')

    $clean = ([string]$Text).Trim()
    if (-not $clean) { return $null }
    if ($clean.Length -gt 800) { $clean = $clean.Substring(0, 800) }
    Confirm-GamesDb
    [void](Invoke-GamesExec ('INSERT INTO game_chat (game_id, seat, name, text, source, at) VALUES (' +
        $Id + ', ' + $Seat + ', ' + (ConvertTo-GamesSql $Name) + ', ' + (ConvertTo-GamesSql $clean) + ', ' +
        (ConvertTo-GamesSql $Source) + ', ' + (ConvertTo-GamesSql (Get-GamesNow)) + ');'))
    return $true
}

function Resolve-GamesSeat {
    # Which seat is this caller? A verified guest (by person), then an invite key, then
    # a signed-in name. The host (local/token) is not a seat and gets $null - it may
    # speak as the table.
    param([int]$Id, [string]$Key = '', [string]$As = '', [string]$Contact = '')

    $row = Get-GamesRow -Id $Id
    $seats = @($row.seats | ConvertFrom-Json)
    if ($Contact) {
        $s = @($seats | Where-Object { [string]$_.kind -eq 'human' -and (Get-GamesPersonKey $_) -eq $Contact })[0]
        if ($s) { return $s }
    }
    if ($Key) {
        $s = @($seats | Where-Object { [string]$_.key -and [string]$_.key -eq $Key })[0]
        if ($s) { return $s }
    }
    if ($As -and $As -notin @('local', 'token')) {
        $s = @($seats | Where-Object { $_.kind -eq 'human' -and [string]$_.who -eq $As })[0]
        if ($s) { return $s }
    }
    return $null
}

function Sync-GamesFromWhatsApp {
    # Pull new messages from a table's bound WhatsApp chat into its chat, and let a
    # seated player move by typing "@<move>" there. The WhatsApp module's own HTTP
    # route is the contract: a feature module cannot call another module's
    # functions, but both speak this API.
    param($S, [int]$Id, [int]$Limit = 25)

    $added = 0
    try {
        $row = Get-GamesRow -Id $Id
        $jid = [string]$row.groupjid
        if (-not $jid) { return 0 }

        $token = ''
        try { if ($S -and $S.Token) { $token = [string]$S.Token } } catch { }
        $port = 0
        try { $port = [int]((Get-Content (Join-Path $script:AppRoot 'jobs\server.port') -Raw) -replace '[^0-9]', '') } catch { }
        if (-not $port) { $port = 7795 }
        $h = @{}
        if ($token) { $h['Authorization'] = 'Bearer ' + $token }

        $resp = $null
        try {
            $u = 'http://127.0.0.1:' + $port + '/api/modules/whatsapp/messages?chat=' + [uri]::EscapeDataString($jid) + '&limit=' + $Limit
            $resp = Invoke-RestMethod $u -Headers $h -TimeoutSec 20
        } catch { return 0 }

        $seats = @($row.seats | ConvertFrom-Json)
        foreach ($m in @($resp.messages)) {
            if (-not $m) { continue }
            if ([bool]$m.from_me) { continue }
            $mid = [string]$m.mid
            if (-not $mid) { continue }
            $seen = @(Invoke-GamesQuery ('SELECT id FROM game_chat WHERE game_id = ' + $Id + ' AND wamid = ' + (ConvertTo-GamesSql $mid) + ';'))
            if (@($seen).Count) { continue }

            # A sender can be a phone JID or a linked-ID (@lid) that hides the
            # number, so match on the digits a contact carries rather than on the
            # whole sender string.
            $sender = [string]$m.sender
            $digits = ($sender -replace '[^0-9]', '')
            $seat = $null
            foreach ($cand in $seats) {
                $cd = ([string]$cand.contact -replace '[^0-9]', '')
                if ($cd -and $digits -and ($digits -like ('*' + $cd) -or $cd -like ('*' + $digits))) { $seat = $cand; break }
            }
            $name = $(if ($seat) { [string]$seat.name } else { ($sender -split '@')[0] })
            $text = ([string]$m.text).Trim()
            if (-not $text) { continue }

            [void](Invoke-GamesExec ('INSERT INTO game_chat (game_id, seat, name, text, source, at, wamid) VALUES (' +
                $Id + ', ' + $(if ($seat) { [int]$seat.i } else { -1 }) + ', ' + (ConvertTo-GamesSql $name) + ', ' +
                (ConvertTo-GamesSql $text) + ", 'whatsapp', " + (ConvertTo-GamesSql (Get-GamesNow)) + ', ' + (ConvertTo-GamesSql $mid) + ');'))
            $added++

            # A seated player may move by typing it: the table is still the judge,
            # so an illegal or out-of-turn move is refused exactly as it is on the
            # page.
            if ($seat -and $text.StartsWith('@')) {
                $move = $text.Substring(1).Trim()
                if ($move) {
                    try { [void](Submit-GamesMove -S $S -Id $Id -Move $move -Job $null -As 'local' -Key '') } catch { }
                }
            }
        }
    } catch { }
    return $added
}

function Update-GamesChronicle {
    # Called once when a table ends. A draw counts as finished but leaves the losing
    # streak alone; a win clears it. The row is keyed by the *person* (see
    # Get-GamesPersonKey), so a renamed seat is the same player and a guest who
    # verified against their contact keeps their record when they join a new table.
    param($Seats, [string]$Winner, [string]$Status = '', [string]$Title = '')
    Confirm-GamesDb
    $now = Get-GamesNow
    foreach ($s in @($Seats)) {
        if (-not $s) { continue }
        $name = ([string]$s.name).Trim()
        $person = Get-GamesPersonKey $s
        if (-not $person) { continue }
        $won = ($Winner -eq ('seat:' + [int]$s.i)) -or
            ($Winner -like 'team:*' -and [string]$s.team -and $Winner -eq ('team:' + [string]$s.team))
        $existing = @(Invoke-GamesQuery ('SELECT finished, wins, loss_streak FROM game_people WHERE person = ' + (ConvertTo-GamesSql $person) + ';'))
        $finished = 0; $wins = 0; $streak = 0
        if ($existing.Count) {
            $finished = [int]$existing[0].finished
            $wins = [int]$existing[0].wins
            $streak = [int]$existing[0].loss_streak
        }
        $finished++
        if ($won) { $wins++; $streak = 0 }
        elseif ($Status -ne 'drawn') { $streak++ }
        [void](Invoke-GamesExec ('INSERT OR REPLACE INTO game_people (person, name, contact, finished, wins, loss_streak, last_title, last_at) VALUES (' +
                (ConvertTo-GamesSql $person) + ', ' + (ConvertTo-GamesSql $name) + ', ' + (ConvertTo-GamesSql ([string]$s.contact)) + ', ' +
                $finished + ', ' + $wins + ', ' + $streak + ', ' +
                (ConvertTo-GamesSql $Title) + ', ' + (ConvertTo-GamesSql $now) + ');'))
    }
}

function Get-GamesHistory {
    # The house record for the seats at this table, so the AI host can say "you have
    # lost the last three" instead of starting every game from nothing. Looked up by
    # person, and reported under the seat's current label.
    param($Seats)
    $out = @()
    try {
        $keys = @(@($Seats) | ForEach-Object { Get-GamesPersonKey $_ } | Where-Object { $_ } | Select-Object -Unique)
        if (-not $keys.Count) { return @() }
        Confirm-GamesDb
        $quoted = ($keys | ForEach-Object { ConvertTo-GamesSql $_ }) -join ','
        $rows = @(Invoke-GamesQuery ('SELECT person, finished, wins, loss_streak, last_title FROM game_people WHERE person IN (' + $quoted + ');'))
        foreach ($s in @($Seats)) {
            if (-not $s) { continue }
            $k = Get-GamesPersonKey $s
            $r = @($rows | Where-Object { [string]$_.person -eq $k })[0]
            if (-not $r) { continue }
            $out += [pscustomobject]@{
                i = [int]$s.i; name = [string]$s.name
                finished = [int]$r.finished; wins = [int]$r.wins
                lossStreak = [int]$r.loss_streak; lastTitle = [string]$r.last_title
            }
        }
    } catch { }
    return @($out)
}

function Get-GamesGame {
    # The full table for a reader: seats, the moving seat, the pack's own view of
    # the board, the move log. No hidden information here - the *prompt* for a bot
    # seat asks for its seat view separately.
    param($S, [int]$Id, [string]$As = '', [string]$Key = '', [string]$Contact = '', [string]$Watch = '')

    $row = Get-GamesRow -Id $Id
    $seats = @(($row.seats | ConvertFrom-Json))
    $rules = Get-GamesRules ([string]$row.pack)
    $state = ($row.state | ConvertFrom-Json)
    # A spectator holds the table's read-only key. They are a guest for redaction
    # purposes and own no seat: no legal moves, no prose view (which is written for a
    # player and can name their hand), and the state redacted as if every seat were
    # somebody else - `Get-GuestState -Seat -1` is exactly that, and every pack's
    # version already compares seat indexes, so -1 matches nobody.
    $spectator = [bool](Test-GamesWatchKey -Row $row -Watch $Watch)

    # Who is this reader? An invite key resolves a seat without an account; a
    # verified guest cookie resolves by *person* (the contact they proved); a
    # signed-in user resolves by name. This has to come before the legal moves and
    # the text view: both are per seat, and handing a guest the seat-to-move's list
    # would hand them that player's hand in card games.
    # The host outranks a guest cookie: a browser that has both (the operator signed
    # in as a guest once) must not be demoted to that seat. The same goes for a stale
    # seat key kept in localStorage from a scanned invite - on the host's own page it
    # is a leftover, not a claim.
    if ($As -in @('local', 'token')) { $Contact = ''; $Key = '' }
    $mineSeat = $null
    if ($Key) { $mineSeat = @($seats | Where-Object { [string]$_.key -and [string]$_.key -eq $Key })[0] }
    if (-not $mineSeat -and $Contact) { $mineSeat = @($seats | Where-Object { (Get-GamesPersonKey $_) -eq $Contact })[0] }
    if (-not $mineSeat -and $As -and $As -notin @('local', 'token')) {
        $mineSeat = @($seats | Where-Object { $_.kind -eq 'human' -and [string]$_.who -eq $As })[0]
    }
    # A guest is anyone holding a key, a verified person, a spectator with the read
    # key, or a signed-in user who is not the host.
    $isGuest = [bool]$Key -or [bool]$Contact -or $spectator -or ($As -and $As -notin @('local', 'token'))
    $readerSeat = [int]$row.turn
    if ($mineSeat) { $readerSeat = [int]$mineSeat.i }

    # Legal moves belong to the seat that may use them: the host sees the seat to
    # move; a guest sees their own list (usually empty when it is not their turn); a
    # spectator has none, ever.
    $legal = @()
    if (-not $spectator -and ((-not $isGuest) -or ($mineSeat -and $readerSeat -eq [int]$row.turn))) {
        try {
            $legalSeat = $(if ($isGuest) { $readerSeat } else { [int]$row.turn })
            $legal = @(Invoke-GamesRules $rules 'Get-LegalMoves' @{ State = $state; Seat = $legalSeat } | ForEach-Object { $_.id })
        } catch { }
    }
    # The prose view is written for a player ("your hand is..."), so a spectator gets
    # none of it: the board and the log are the public record.
    $view = ''
    if (-not $spectator) {
        try {
            $view = [string](Invoke-GamesRules $rules 'Get-SeatView' @{ State = $state; Seat = $readerSeat })
        } catch { $view = $_.Exception.Message }
    }

    # Optional: a pack may describe its board instead of the host branching on its
    # name. Get-Board returns panels of cells; the page renders them generically, so
    # a new game ships with a clickable board and no change to games.html. The board
    # is built for the reader's seat when they have one (a guest sees their own fleet,
    # not the opponent's), otherwise for the seat to move (which is what a host sees).
    $stateForReader = $state
    if ($spectator) {
        # Seat -1 matches no seat, so every pack's redaction clears every hand,
        # quest, objective, deck and unsunk enemy fleet in one call.
        try {
            if ($rules.ExportedFunctions.ContainsKey('Get-GuestState')) {
                $stateForReader = Invoke-GamesRules $rules 'Get-GuestState' @{ State = $state; Seat = -1 }
            }
        } catch { $stateForReader = $state }
    } elseif ($isGuest -and $mineSeat) {
        try {
            if ($rules.ExportedFunctions.ContainsKey('Get-GuestState')) {
                $stateForReader = Invoke-GamesRules $rules 'Get-GuestState' @{ State = $state; Seat = [int]$mineSeat.i }
            }
        } catch { $stateForReader = $state }
    }
    $boardView = $null
    try {
        if ($rules.ExportedFunctions.ContainsKey('Get-Board')) {
            $boardView = Invoke-GamesRules $rules 'Get-Board' @{ State = $state; Seat = $readerSeat }
        }
    } catch { $boardView = $null }
    # A board built for a player carries the move each cell would make. A spectator
    # gets the same picture with no move on it, so a click has nothing to send.
    if ($spectator -and $boardView) {
        foreach ($panel in @($boardView)) {
            if (-not $panel) { continue }
            try {
                foreach ($cell in @($panel.cells)) {
                    if ($cell -and ($cell.PSObject.Properties.Name -contains 'move')) { $cell.move = '' }
                }
                # A map panel carries its squares as nodes, not cells - the same click
                # model, so the same strip.
                foreach ($node in @($panel.nodes)) {
                    if ($node -and ($node.PSObject.Properties.Name -contains 'move')) { $node.move = '' }
                }
            } catch { }
        }
    }
    $moves = @(Invoke-GamesQuery ('SELECT seat, move, note, metrics, created FROM game_moves WHERE game_id = ' + $Id + ' ORDER BY id ASC'))

    # Who is this reader? An invite key resolves a seat without any account; a
    # signed-in user resolves by name. A seat's key is never handed to anybody
    # else, so the seats list is projected without it.
    $publicSeats = @($seats | ForEach-Object {
            [pscustomobject]@{
                i = $_.i; kind = $_.kind; who = $_.who; name = $_.name; team = $_.team
                # Another player's phone number is not a guest's business.
                contact = $(if ($isGuest -and (-not $mineSeat -or [int]$_.i -ne [int]$mineSeat.i)) { '' } else { $_.contact })
            }
        })
    $history = @(Get-GamesHistory -Seats $seats)
    return [pscustomobject]@{
        ok      = $true
        id      = $Id
        pack    = [string]$row.pack
        title   = [string]$row.title
        status  = [string]$row.status
        winner  = [string]$row.winner
        seats   = [object[]]$publicSeats
        turn    = [int]$row.turn
        turnSeat= [object[]]$publicSeats | Where-Object { $_.i -eq [int]$row.turn }
        legal   = [object[]]$legal
        board   = $view
        boardView = $boardView
        state   = $stateForReader
        moves   = [object[]]$moves
        chat    = [object[]](Get-GamesChat -Id $Id -Limit 60)
        # The house record per seat: what the AI host can call back to.
        history = [object[]]$history
        # The WhatsApp group this table mirrors to, if any. Set by the host.
        group   = [string]$row.groupjid
        updated = [string]$row.updated
        # Who is asking: 'local' is the desktop, 'token' the shared token, a
        # signed-in user's name, or '' for an invite link.
        me      = $As
        # Is the caller really the host? The page used to infer this from the URL
        # (`?host=1`) and from whether it had a key, so a guest could add `host=1` and
        # see host controls that all failed with 403. This is the server's answer, and
        # it is the only one the page should trust.
        host    = (-not $isGuest)
        # Watching, not playing: the page draws the board and the log and no moves.
        watch   = $spectator
        # The seat this caller may move: by invite key first, then by user name.
        mySeat  = $(if ($mineSeat) {
                [pscustomobject]@{ i = [int]$mineSeat.i; name = [string]$mineSeat.name; who = [string]$mineSeat.who }
            } else { $null })
    }
}

function Submit-GamesMove {
    # The validated door into a game. Whoever calls must own the moving seat: a
    # bot seat only moves from that bot's own run, a human seat from the person it
    # belongs to (the local desktop and the shared token are the host). The pack's
    # rules decide whether the move is legal; the engine decides whether the caller
    # may make it.
    param($S, [int]$Id, [string]$Move, $Job = $null, [string]$As = '', [string]$Key = '', [bool]$GamesHost = $false, [string]$Contact = '')

    $row = Get-GamesRow -Id $Id
    if ([string]$row.status -ne 'live') { throw ('that game is ' + $row.status) }
    $seats = @(($row.seats | ConvertFrom-Json))
    $turn = [int]$row.turn
    $seat = $seats | Where-Object { $_.i -eq $turn }
    if (-not $seat) { throw 'the moving seat does not exist' }

    if ($seat.kind -eq 'bot') {
        $caller = [string]$(if ($Job) { $Job.crew } else { '' })
        if ($caller -ne [string]$seat.who) {
            throw ('seat ' + ($turn + 1) + ' is ' + $seat.name + ' - only that bot can move it')
        }
    } else {
        # A bot run must never move a human seat, whoever asks it to.
        if ($Job) { throw ('seat ' + ($turn + 1) + ' is ' + $seat.name + ', a human seat - only they can move it') }
        # The host is local/token, the games host cookie, or anonymous only when auth
        # is off entirely. An unauthenticated remote caller is not the host just
        # because $As is empty.
        $host = $GamesHost -or ($As -in @('local', 'token')) -or ((-not $S.AuthRequired) -and -not $As)
        $byKey = ($Key -and [string]$seat.key -and [string]$seat.key -eq $Key)
        # A verified guest proved the contact this seat belongs to; that is the same
        # authority as the seat's own key, without the key ever being in a URL.
        $byPerson = ($Contact -and (Get-GamesPersonKey $seat) -eq $Contact)
        if (-not $host -and -not $byKey -and -not $byPerson) {
            $owner = [string]$seat.who
            if ($owner -and $owner -ne $As) {
                throw ('seat ' + ($turn + 1) + ' is ' + $seat.name + ' (' + $owner + ') - use that seat''s invite link to move it')
            }
        }
    }

    $rules = Get-GamesRules ([string]$row.pack)
    $state = ($row.state | ConvertFrom-Json)
    $result = Invoke-GamesRules $rules 'Apply-Move' @{ State = $state; Seat = $turn; Move = $Move }
    if (-not $result) { throw 'the pack refused that move' }
    $newState = $result.state
    $note = [string]$result.note

    # A pack may describe its own scoreboard. Stored per move so the page can draw
    # history without replaying the game: a pack that exports Get-Metrics gets
    # charts for free, and one that does not simply has no metrics column filled.
    $metrics = ''
    try {
        $m = Invoke-GamesRules $rules 'Get-Metrics' @{ State = $newState; Seats = $seats }
        if ($m) { $metrics = ($m | ConvertTo-Json -Depth 5 -Compress) }
    } catch { }

    Write-GamesLogLine $Id $turn $Move $note $metrics

    # A pack may keep the seat for several moves (Risk: deploy, attack, fortify);
    # the default is one move per turn.
    $turnDone = $true
    try { if ($null -ne $result.turnDone) { $turnDone = [bool]$result.turnDone } } catch { }
    if (-not $turnDone) {
        Save-GamesRow -Id $Id -State ($newState | ConvertTo-Json -Depth 10 -Compress) -Turn $turn -Status 'live' -Winner '' -Pending $null
        return (Get-GamesGame -S $S -Id $Id)
    }

    # Advance to the next seat that can move. A pack with eliminations leaves
    # blanks, and blank seats are skipped rather than stalling the table. The
    # pack's Start-Turn runs for each candidate first (that is what gives the
    # incoming seat its phase and reserves), and a table where nobody can move
    # is a draw.
    $count = $seats.Count
    $next = ($turn + 1) % $count
    # A pack that changes turn order says who moves next (Uno's reverse and skip).
    # The host still validates it, and still skips a seat with no legal moves.
    try {
        if ($null -ne $result.nextSeat) {
            $cand = [int]$result.nextSeat
            if ($cand -ge 0 -and $cand -lt $count) { $next = $cand }
        }
    } catch { }
    $status = 'live'
    $winner = ''
    $skip = 0
    while ($skip -lt $count) {
        try {
            $ns = Invoke-GamesRules $rules 'Start-Turn' @{ State = $newState; Seat = $next }
            if ($ns) { $newState = $ns }
        } catch { }
        $has = @()
        try { $has = @(Invoke-GamesRules $rules 'Get-LegalMoves' @{ State = $newState; Seat = $next }) } catch { }
        if ($has.Count) { break }
        $next = ($next + 1) % $count
        $skip++
    }
    $w = $null
    try { $w = Invoke-GamesRules $rules 'Get-Winner' @{ State = $newState } } catch { }
    if ($w -and $w.result -eq 'win') {
        $status = 'won'
        $winner = $(if ($w.team) { 'team:' + $w.team } else { 'seat:' + $w.seat })
        $next = $turn
    }
    elseif ($w -and $w.result -eq 'draw') { $status = 'drawn'; $winner = 'draw'; $next = $turn }
    elseif ($skip -ge $count) { $status = 'drawn'; $winner = 'draw'; $next = $turn }

    Save-GamesRow -Id $Id -State ($newState | ConvertTo-Json -Depth 10 -Compress) -Turn $next -Status $status -Winner $winner -Pending $null

    if ($status -eq 'live' -and $next -ne $turn) {
        $nextSeat = $seats | Where-Object { $_.i -eq $next }
        if ($nextSeat -and $nextSeat.kind -eq 'human') { Write-GamesTurnNotice -S $S -Game $Id -Title ([string]$row.title) -Seat $nextSeat }
    }
    if ($status -in @('won', 'drawn')) {
        Write-GamesLogLine $Id -1 ('game over') ($status + $(if ($winner) { ' - ' + $winner }))
        try { Update-GamesChronicle -Seats $seats -Winner $winner -Status $status -Title ([string]$row.title) } catch { }
        Write-GamesEndNotice -S $S -Game $Id -Title ([string]$row.title) -Status $status -Winner $winner -Seats $seats
    }
    return (Get-GamesGame -S $S -Id $Id -As $As -Key $Key -Contact $Contact)
}

function Write-GamesTurnNotice {
    # A human seat's turn: a toast and a matrix line. Inside quiet hours only the
    # matrix line is written - an unattended "your turn" toast is exactly what
    # quiet hours exist to hold.
    param($S, [int]$Game, [string]$Title, $Seat)

    $text = ('your turn: ' + $Title + ' (game ' + $Game + ')')
    try {
        $quiet = $false
        try { $quiet = [bool](Test-CrewQuietHours $S) } catch { }
        if (-not $quiet -and (Get-Command Add-UiNotice -ErrorAction SilentlyContinue)) {
            [void](Add-UiNotice -Title $text -Body 'open the Game House to play' -Kind 'info')
        }
    } catch { }
    try { if (Get-Command Add-MatrixItem -ErrorAction SilentlyContinue) { [void](Add-MatrixItem $S $text 'info' -App 'games') } } catch { }
}

function Write-GamesEndNotice {
    param($S, [int]$Game, [string]$Title, [string]$Status, [string]$Winner, $Seats)
    $who = ''
    if ($Winner -like 'team:*') {
        $who = ' - team ' + $Winner.Split(':')[1] + ' won'
    } elseif ($Winner -like 'seat:*') {
        $n = [int]($Winner.Split(':')[1])
        $s0 = $Seats | Where-Object { $_.i -eq $n }
        if ($s0) { $who = ' - ' + $s0.name + ' won' }
    } elseif ($Winner -eq 'draw') { $who = ' - drawn' }
    try { if (Get-Command Add-MatrixItem -ErrorAction SilentlyContinue) { [void](Add-MatrixItem $S ($Title + ': ' + $Status + $who) 'info' -App 'games') } } catch { }
}

function Get-GamesList {
    Confirm-GamesDb
    $rows = @(Invoke-GamesQuery "SELECT id, pack, title, status, seats, turn, winner, updated FROM games ORDER BY id DESC LIMIT 50")
    $out = foreach ($r in $rows) {
        $seats = @()
        try { $seats = @(($r.seats | ConvertFrom-Json)) } catch { }
        $turnSeat = $seats | Where-Object { $_.i -eq [int]$r.turn }
        [pscustomobject]@{
            id = [int]$r.id; pack = [string]$r.pack; title = [string]$r.title
            status = [string]$r.status; winner = [string]$r.winner
            players = (($seats | ForEach-Object { $_.name }) -join ' vs ')
            turn = [string]$(if ($r.status -eq 'live' -and $turnSeat) { $turnSeat.name } else { '' })
            updated = [string]$r.updated
        }
    }
    return @($out)
}

# ---- the tick: bots take their turns ---------------------------------------

function Get-GamesApiBase {
    # Where the dashboard serves its own API, read from jobs\server.port. This is
    # a local copy of the agent's helper: a nested module cannot see
    # agent-core.psm1's functions in every runspace, and the tick depends on it.
    param($A)
    try {
        $root = [string]$A.Root
        if (-not $root) { return '' }
        $portFile = Join-Path (Join-Path $root 'jobs') 'server.port'
        if (-not (Test-Path -LiteralPath $portFile)) { return '' }
        $port = (Get-Content -LiteralPath $portFile -Raw).Trim()
        if ($port -notmatch '^\d+$') { return '' }
        return ('http://127.0.0.1:' + $port)
    } catch { return '' }
}

function Invoke-GamesTickTool {
    # One pass over the live tables: for each game whose moving seat is a bot and
    # which has no fresh job in flight, start that bot one move. The bot's job is
    # pinned, so the autonomy gate does not refuse it, and games_move is
    # seat-checked so it cannot move anyone else's pieces.
    param($A, $Job, $ArgsObj)

    Confirm-GamesDb
    $base = Get-GamesApiBase $A
    if (-not $base) { return 'games tick: the dashboard server is not reachable, so bots cannot be started' }

    $rows = @(Invoke-GamesQuery "SELECT id, pack, title, seats, state, turn, pending FROM games WHERE status = 'live' ORDER BY id")
    $started = @()
    $waiting = @()
    foreach ($row in $rows) {
        $gid = [int]$row.id
        $seats = @()
        try { $seats = @(($row.seats | ConvertFrom-Json)) } catch { }
        $turn = [int]$row.turn
        $seat = $seats | Where-Object { $_.i -eq $turn }
        if (-not $seat -or $seat.kind -ne 'bot') { continue }

        # In-flight guard: one job per table. A pending entry is cleared when its
        # job has actually finished (so a finished-but-unmoved turn retries at
        # once) or when it is older than five minutes (a job lost to a restart).
        $pending = $null
        try { if ($row.pending) { $pending = ($row.pending | ConvertFrom-Json) } } catch { }
        if ($pending -and $pending.jobId) {
            $age = 0.0
            try { $age = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [double]$pending.at } catch { }
            $stillGoing = $true
            try {
                $st = Invoke-RestMethod ($base + '/api/agent/jobs/' + [string]$pending.jobId) -TimeoutSec 15
                $stillGoing = ([string]$st.job.status) -in @('running', 'queued', 'waiting_approval')
            } catch { $stillGoing = ($age -lt 300) }
            if ($stillGoing -and [int]$pending.turn -eq $turn) { $waiting += ('game ' + $gid); continue }
        }

        $rules = $null
        try { $rules = Get-GamesRules ([string]$row.pack) } catch { continue }
        $state = $null
        try { $state = ($row.state | ConvertFrom-Json) } catch { }
        $view = ''
        try { $view = [string](Invoke-GamesRules $rules 'Get-SeatView' @{ State = $state; Seat = $turn }) } catch { $view = $_.Exception.Message }
        $legal = @()
        try { $legal = @(Invoke-GamesRules $rules 'Get-LegalMoves' @{ State = $state; Seat = $turn }) } catch { }

        # Which model moves the bot: the "Models by task > Tool work" setting is
        # the intended one, then the dashboard's last model, then the first model
        # the engine lists. An empty name makes the jobs route refuse the start.
        try {
            # Granular by house rule: the model for a bot turn is its own setting
            # (Games > Bot turns), falling back to Tool work - never to "whatever
            # was last used". Following the last model is available, but as an
            # explicit switch: on a small machine reloading a model costs more than
            # a slow turn, so it is a real preference, just not a hidden default.
            $want = ''
            try { $want = [string](Get-ConfigValue $A.Settings 'games.model') } catch { }
            if (-not $want) { try { $want = [string](Get-ConfigValue $A.Settings 'model.tools') } catch { } }
            $follow = $false
            try { $follow = [bool](Get-ConfigValue $A.Settings 'games.followLastModel') } catch { }
            if ($follow) { $want = 'last' }
            if (-not $script:GamesTickModel -or ($want -and $want -ne [string]$script:GamesTickModel)) {
                $script:GamesTickModel = ''
                if (-not $want) {
                    return 'games tick: no model chosen - set Models by task > Bot turns at the game table (blank uses Tool work)'
                }
                $info = Invoke-RestMethod ($base + '/api/agent') -TimeoutSec 20
                if ($want -eq 'last') {
                    # Explicitly asked for: the model already resident is the cheap
                    # one to use, and lastEngine is where it lives.
                    $m1 = [string]$info.lastModel
                    if (-not $m1) { return 'games tick: follow-last is on but the dashboard has no last model yet' }
                    $script:GamesTickModel = $m1
                    $script:GamesTickEngine = [string]$info.lastEngine
                } else {
                    $m1 = $want
                    $script:GamesTickModel = $m1
                    # The engine is left to the job router, which resolves it from
                    # the model name (Get-EngineForModel). The old lookup read
                    # `/api/settings.modelList[].engines`, which this endpoint does
                    # not serve (it answers `models[].engine`), so every tick ended
                    # with "no provider lists" and no move was ever started.
                    $script:GamesTickEngine = ''
                }
            }
        } catch { }

        $turnSteps = 3
        try {
            $pi = @(Get-GamesPacks | Where-Object { $_.pack -eq [string]$row.pack })
            if ($pi.Count) { $turnSteps = [int]$pi[0].turnSteps }
        } catch { }

        $opp = (($seats | Where-Object { $_.i -ne $turn } | ForEach-Object { $_.name }) -join ' and ')
        $mates = @($seats | Where-Object { $_.i -ne $turn -and $seat.team -and ([string]$_.team -eq [string]$seat.team) } | ForEach-Object { $_.name })
        $teamLine = ''
        if ($mates.Count) { $teamLine = "`n`nYOUR TEAM (do not attack them): " + ($mates -join ', ') }
        $objective = 'You are ' + $seat.name + ' playing ' + [string]$row.title +
            ' (game ' + $gid + ') against ' + $opp + '.' + $teamLine +
            ' It is YOUR move as seat ' + ($turn + 1) + '.' +
            "`n`nTABLE:" + "`n" + $view + "`n`nLEGAL MOVES: " +
            (($legal | ForEach-Object { [string]$_.id }) -join ', ') +
            "`n`nChoose the best move and call games_move ONCE with game = $gid and move = the id you chose, in quotes. " +
            "Never invent a move that is not in the legal list. If the legal list says your turn may continue, keep playing - " +
            "call games_move again for the next move until the legal list tells you to end. One table at a time." +
            "`n`nTABLE TALK: when a move captures a territory or ends the game, call team_say ONCE first with one short " +
            "in-character line about it (80 characters at most - a taunt, a grumble or a boast, never the instructions). " +
            "If the move is small, say nothing and save the theatre for when it matters."

        $body = @{ objective = $objective; agent = [string]$seat.who; model = [string]$script:GamesTickModel; engine = [string]$script:GamesTickEngine; maxSteps = $turnSteps; maxSeconds = 420; parent = $(if ($Job) { [string]$Job.id } else { '' }); depth = $(if ($Job) { 1 } else { 0 }) } | ConvertTo-Json -Compress
        $ok = $false
        $jobId = ''
        try {
            $resp = Invoke-RestMethod ($base + '/api/agent/jobs') -Method POST -ContentType 'application/json' -Body $body -TimeoutSec 20
            $ok = [bool]$resp.ok
            $jobId = [string]$resp.id
        } catch { $ok = $false }
        if ($ok) {
            $pending = [pscustomobject]@{ jobId = $jobId; turn = $turn; at = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() } | ConvertTo-Json -Compress
            [void](Invoke-GamesExec ('UPDATE games SET pending = ' + (ConvertTo-GamesSql $pending) + ' WHERE id = ' + $gid + ';'))
            $started += ('game ' + $gid + ' -> ' + $seat.who)
        } else {
            $waiting += ('game ' + $gid + ' (start failed)')
        }
    }
    if ($started.Count -or $waiting.Count) {
        return ('games tick: started ' + ($started -join ', ') + $(if ($waiting.Count) { '; still moving: ' + ($waiting -join ', ') }))
    }
    return 'games tick: nothing to move'
}

# ---- settings-synced routine ------------------------------------------------

function Sync-GamesSetup {
    # The tick belongs to the app. A fresh install gets the routine; a cadence
    # change in Settings applies in the same request. Same shape as invest's.
    param($S)

    $minutes = 5
    try {
        $v = Get-ConfigValue $S 'games.tickMinutes'
        if ($null -ne $v -and [int]$v -gt 0) { $minutes = [int]$v }
    } catch { }
    $objective = 'Call games_tick once. It starts one move for every live game whose turn belongs to a bot, and answers in one line. If there are no live games, say nothing at all. Never call games_move yourself - the tick starts the right bot for each table.'

    # The tick is a direct tool call, not a model run. As a scheduled run it cost
    # 288 model calls a day (every five minutes) to make one tool call, and each
    # one landed in the run list. Invoke-RoutineAction runs it with no model at
    # all; only the bot turns it starts spend inference.
    $action = 'games_tick'

    $path = ''
    try { $path = (Join-Path $S.Agent.Root 'schedules.json') } catch { }
    if (-not $path) { return $false }
    $doc = $null
    try { $doc = Get-Content -LiteralPath $path -Raw -ErrorAction Stop | ConvertFrom-Json } catch { }
    $list = @(); if ($doc -and $doc.schedules) { $list = @($doc.schedules) }

    $out = @(); $found = $false; $changed = $false
    foreach ($e in $list) {
        if ([string]$e.name -ne 'games tick') { $out += $e; continue }
        $found = $true
        if ([int]$e.every_minutes -ne $minutes) { $changed = $true }
        if ([string]$e.objective -ne $objective) { $changed = $true }
        if ([string]$e.action -ne $action) { $changed = $true }
        if (-not [bool]$e.enabled) { $changed = $true }
        if ([string]$e.from -ne 'games') { $changed = $true }
        $e | Add-Member -NotePropertyName every_minutes -NotePropertyValue $minutes -Force
        $e | Add-Member -NotePropertyName objective -NotePropertyValue $objective -Force
        $e | Add-Member -NotePropertyName action -NotePropertyValue $action -Force
        $e | Add-Member -NotePropertyName enabled -NotePropertyValue $true -Force
        $e | Add-Member -NotePropertyName from -NotePropertyValue 'games' -Force
        $out += $e
    }
    if (-not $found) {
        $out += [pscustomobject]@{
            name = 'games tick'; every_minutes = $minutes; objective = $objective; model = ''
            enabled = $true; offload = $false; matrix = $false; category = 'Play'
            agent = ''; task = ''; precheck = ''; profile = ''; cooldown_minutes = 2
            trigger = $null; from = 'games'; action = $action
        }
        $changed = $true
    }
    if (-not $changed) { return $false }
    try {
        $newDoc = [pscustomobject]@{ _comment = 'Runs started automatically on a timer.'; schedules = [object[]]$out }
        [System.IO.File]::WriteAllText($path, ($newDoc | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))
        return $true
    } catch { return $false }
}

# ---- tools ------------------------------------------------------------------

function Get-GamesToolState {
    param($A)
    $config = $null
    try { $config = $A.Settings.Config } catch { }
    # Root matters: the turn/end notices write the matrix line through
    # Add-MatrixItem, which resolves the app root from $S.Root.
    $r = ''
    try { $r = [string]$A.Root } catch { }
    return @{ Config = $config; Root = $r }
}

function Get-GamesTools {
    return @(
        [pscustomobject]@{
            name        = 'games_list'
            policy      = 'allow'
            description = 'List the game tables: id, game, players, status and whose turn it is. Read-only.'
            parameters  = [pscustomobject]@{ type = 'object'; properties = [pscustomobject]@{} }
            handler     = 'Invoke-GamesListTool'
        }
        [pscustomobject]@{
            name        = 'games_state'
            policy      = 'allow'
            description = 'One table in full: seats, whose turn, the board as the pack draws it, the legal move ids, and the move log. Read-only.'
            parameters  = @{
                type = 'object'
                properties = @{ game = @{ type = 'integer'; description = 'The game id from games_list' } }
                required = @('game')
            }
            handler     = 'Invoke-GamesStateTool'
        }
        [pscustomobject]@{
            name        = 'games_move'
            policy      = 'allow'
            description = 'Make the current seat move in a game. Seats are enforced: a bot seat only moves from that bot run, a human seat from the operator. The move id must be in the legal list from games_state; the engine refuses invented moves.'
            parameters  = @{
                type = 'object'
                properties = @{
                    game = @{ type = 'integer'; description = 'The game id' }
                    move = @{ type = 'string'; description = 'A move id from the legal list' }
                }
                required = @('game', 'move')
            }
            handler     = 'Invoke-GamesMoveTool'
        }
        [pscustomobject]@{
            name        = 'games_tick'
            policy      = 'allow'
            description = 'Start one move for every live game whose turn belongs to a bot. Called by the games tick routine; safe to call any time.'
            parameters  = [pscustomobject]@{ type = 'object'; properties = [pscustomobject]@{} }
            handler     = 'Invoke-GamesTickTool'
        }
    )
}

function Invoke-GamesListTool {
    param($A, $Job, $ArgsObj)
    try {
        $g = @(Get-GamesList)
        if (-not $g.Count) { return 'no games yet - open the Game House to start one' }
        $lines = foreach ($x in $g) {
            ('game ' + $x.id + '  ' + $x.title + '  [' + $x.status + ']  ' + $x.players + $(if ($x.turn) { '  - ' + $x.turn + ' to move' }))
        }
        return ($lines -join "`n")
    } catch { return ('games: ' + $_.Exception.Message) }
}

function Invoke-GamesStateTool {
    param($A, $Job, $ArgsObj)
    try {
        $id = 0
        if ($ArgsObj -and $ArgsObj.game) { $id = [int]$ArgsObj.game }
        return (Get-GamesGame -S (Get-GamesToolState $A) -Id $id | ConvertTo-Json -Depth 6)
    } catch { return ('games: ' + $_.Exception.Message) }
}

function Invoke-GamesMoveTool {
    param($A, $Job, $ArgsObj)
    try {
        $id = 0
        if ($ArgsObj -and $ArgsObj.game) { $id = [int]$ArgsObj.game }
        $move = [string]$(if ($ArgsObj -and $ArgsObj.move) { $ArgsObj.move } else { '' })
        $g = Submit-GamesMove -S (Get-GamesToolState $A) -Id $id -Move $move -Job $Job
        if ($g.status -eq 'live') {
            $t = $g.turnSeat
            return ('move accepted - ' + $(if ($t) { $t.name } else { 'seat ' + $g.turn }) + ' to move in game ' + $id)
        }
        return ('game over: ' + $g.status + $(if ($g.winner) { ' (' + $g.winner + ')' }))
    } catch { return ('games: ' + $_.Exception.Message) }
}

# ---- routes -----------------------------------------------------------------

function Get-GamesHostKey {
    # The separate key a tablet uses to be the host of its game panes. It is not the
    # dashboard token and is only ever checked against the games routes.
    param($S)
    try { return [string](Get-ConfigValue $S 'games.hostToken') } catch { return '' }
}

function Set-GamesHostKey {
    param($S, [string]$Value)
    try {
        $S.Config['games.hostToken'] = $Value
        Save-MonitorSettings $S
        return $true
    } catch { return $false }
}

function Test-GamesHostCookie {
    # pa_games is HttpOnly, Path=/api/modules/games, so only these routes ever see it.
    param($S, $Ctx)
    try {
        $cookie = $Ctx.Request.Cookies['pa_games']
        if (-not $cookie -or -not $cookie.Value) { return $false }
        $key = Get-GamesHostKey $S
        return [bool]($key -and [string]$cookie.Value -eq $key)
    } catch { return $false }
}

# ---- who is this person? ----------------------------------------------------
#
# An invite key is a bearer token: whoever holds the link is that seat. A *ticket*
# is only a claim, and a code sent to the seat's phone or email proves the person
# before a session is minted. Both still exist, because a tablet or a test table
# wants the direct link and a guest on a phone wants the code.

function Get-GamesPersonKey {
    # What identifies this seat across tables. A seat made from a game contact is
    # that contact; a seat with only a phone is that number; a seat with neither is
    # its display name, which is all it ever had.
    param($Seat)
    if (-not $Seat) { return '' }
    $ck = ([string]$Seat.contactKey).Trim()
    if ($ck) { return ('c:' + $ck) }
    $digits = ([string]$Seat.contact) -replace '[^0-9]', ''
    if ($digits) { return ('tel:' + $digits) }
    $name = ([string]$Seat.name).Trim()
    if ($name) { return ('name:' + $name) }
    return ''
}

function ConvertTo-GamesMasked {
    # What the claim screen may show: enough to recognise "the number you gave the
    # host", not enough to be a copy of the contact record.
    param([string]$Value, [string]$Kind = 'tel')
    $v = ([string]$Value).Trim()
    if (-not $v) { return '' }
    if ($Kind -eq 'mail' -or $v -match '@') {
        $at = $v.IndexOf('@')
        if ($at -le 0) { return 'an email address' }
        return ($v.Substring(0, 1) + [char]0x2022 + [char]0x2022 + [char]0x2022 + $v.Substring($at))
    }
    $d = $v -replace '[^0-9]', ''
    if ($d.Length -le 4) { return ('ends ' + $d) }
    return ('ending ' + $d.Substring($d.Length - 4))
}

function Set-GamesSeats {
    # Seats are a JSON column, so anything that adds a field (a ticket, an email)
    # rewrites the whole list. The caller owns the list it passes in.
    param([int]$Id, $Seats)
    $json = (@($Seats) | ConvertTo-Json -Depth 8 -Compress)
    [void](Invoke-GamesExec ('UPDATE games SET seats = ' + (ConvertTo-GamesSql $json) + ' WHERE id = ' + $Id + ';'))
}

function Get-GamesSeatTicket {
    # The ticket for one seat, minted on demand. A table opened before tickets
    # existed gets one the first time its host asks for an invite link, so old
    # tables need no migration step.
    param([int]$Id, [int]$Seat)

    $row = Get-GamesRow -Id $Id
    $seats = @($row.seats | ConvertFrom-Json)
    $hit = @($seats | Where-Object { [int]$_.i -eq $Seat })[0]
    if (-not $hit) { return '' }
    if ([string]$hit.ticket) { return [string]$hit.ticket }

    $ticket = [guid]::NewGuid().ToString('n').Substring(0, 16)
    foreach ($s in $seats) { if ([int]$s.i -eq $Seat) { $s | Add-Member -NotePropertyName ticket -NotePropertyValue $ticket -Force } }
    Set-GamesSeats -Id $Id -Seats $seats
    return $ticket
}

function Find-GamesTicket {
    # ticket -> the table and seat it names. The seat must still be there and still
    # human, so removing a seat kills its link without any bookkeeping.
    param([string]$Ticket)

    $t = ([string]$Ticket).Trim()
    if ($t -notmatch '^[A-Za-z0-9]{8,64}$') { return $null }
    Confirm-GamesDb
    $rows = @(Invoke-GamesQuery 'SELECT id, pack, title, status, seats, turn FROM games ORDER BY id DESC LIMIT 200')
    foreach ($r in $rows) {
        $seats = @()
        try { $seats = @($r.seats | ConvertFrom-Json) } catch { continue }
        $seat = @($seats | Where-Object { [string]$_.ticket -eq $t })[0]
        if (-not $seat) { continue }
        if ([string]$seat.kind -ne 'human') { return $null }
        return [pscustomobject]@{
            game = [int]$r.id; pack = [string]$r.pack; title = [string]$r.title
            status = [string]$r.status; turn = [int]$r.turn; seat = $seat; ticket = $t
        }
    }
    return $null
}

function Get-GamesGuest {
    # The verified guest behind this request's pa_guest cookie, or $null. Expiry and
    # the person key are re-checked on every call, so deleting the row ends every
    # browser at once.
    param($S, $Ctx)

    $token = ''
    try { $token = [string]$Ctx.Request.Cookies['pa_guest'].Value } catch { }
    if (-not $token) { return $null }
    Confirm-GamesDb
    try {
        $rows = @(Invoke-GamesQuery ('SELECT token, person, name, contact, created FROM game_guests WHERE token = ' + (ConvertTo-GamesSql $token) + ';'))
        if (-not $rows.Count) { return $null }
        $r = $rows[0]
        [void](Invoke-GamesExec ('UPDATE game_guests SET seen = ' + (ConvertTo-GamesSql (Get-GamesNow)) + ' WHERE token = ' + (ConvertTo-GamesSql $token) + ';'))
        return [pscustomobject]@{
            token = [string]$r.token; person = [string]$r.person
            name = [string]$r.name; contact = [string]$r.contact
        }
    } catch { return $null }
}

function New-GamesGuestSession {
    # Mint a browser session for one person and set the cookie. Scoped to the games
    # API: it is not the dashboard, it cannot list settings or jobs, and a page
    # script cannot read it.
    param($S, $Ctx, [string]$Person, [string]$Name = '', [string]$Contact = '')

    Confirm-GamesDb
    $token = [guid]::NewGuid().ToString('n') + [guid]::NewGuid().ToString('n')
    $days = 30
    try { $days = [int](Get-ConfigValue $S 'games.guestSessionDays'); if ($days -lt 1 -or $days -gt 365) { $days = 30 } } catch { }
    $ip = ''
    try { $ip = [string]$Ctx.Request.RemoteEndPoint.Address } catch { }
    [void](Invoke-GamesExec ('INSERT INTO game_guests (token, person, name, contact, created, seen, ip) VALUES (' +
            (ConvertTo-GamesSql $token) + ', ' + (ConvertTo-GamesSql $Person) + ', ' + (ConvertTo-GamesSql $Name) + ', ' +
            (ConvertTo-GamesSql $Contact) + ', ' + (ConvertTo-GamesSql (Get-GamesNow)) + ', ' + (ConvertTo-GamesSql (Get-GamesNow)) + ', ' +
            (ConvertTo-GamesSql $ip) + ');'))
    # Housekeeping: a session older than the longest life is dead weight.
    try { [void](Invoke-GamesExec ('DELETE FROM game_guests WHERE seen < ' + (ConvertTo-GamesSql ((Get-Date).AddDays(-365).ToString('o'))) + ';')) } catch { }
    $secure = ''
    try { if ($Ctx.Request.IsSecureConnection) { $secure = '; Secure' } } catch { }
    $Ctx.Response.Headers.Add('Set-Cookie', ('pa_guest=' + $token + '; Path=/api/modules/games; HttpOnly; SameSite=Lax; Max-Age=' + ($days * 86400) + $secure))
    return $token
}

function Clear-GamesGuestSession {
    param($Ctx)
    try {
        $token = [string]$Ctx.Request.Cookies['pa_guest'].Value
        if ($token) {
            Confirm-GamesDb
            [void](Invoke-GamesExec ('DELETE FROM game_guests WHERE token = ' + (ConvertTo-GamesSql $token) + ';'))
        }
    } catch { }
    $secure = ''
    try { if ($Ctx.Request.IsSecureConnection) { $secure = '; Secure' } } catch { }
    $Ctx.Response.Headers.Add('Set-Cookie', ('pa_guest=; Path=/api/modules/games; HttpOnly; SameSite=Lax; Max-Age=0' + $secure))
}

function Send-GamesCode {
    # Deliver one code. The transport belongs to another module, so this is the same
    # loopback call the WhatsApp sync already makes - a feature module may not call
    # another module's functions, but both speak this API.
    param($S, [string]$Channel, [string]$To, [string]$Text, [string]$Subject = 'Game House code')

    if (-not $To) { return ([pscustomobject]@{ ok = $false; error = 'there is no address to send it to' }) }
    $token = ''
    try { if ($S -and $S.Token) { $token = [string]$S.Token } } catch { }
    $port = 0
    try { $port = [int]((Get-Content (Join-Path $script:AppRoot 'jobs\server.port') -Raw) -replace '[^0-9]', '') } catch { }
    if (-not $port) { $port = 7795 }
    $h = @{}
    if ($token) { $h['Authorization'] = 'Bearer ' + $token }

    if ($Channel -eq 'email') {
        # Two mail back ends, because a person's mailbox is one or the other: an SMTP
        # account rides the agentmail bridge, Microsoft 365 rides the signed-in user's
        # Graph token. Try the one that answers first and report both failures if
        # neither does, rather than naming the wrong setting.
        $errs = @()
        $html = '<p>' + ((($Text -replace '&', '&amp;') -replace '<', '&lt;') -replace "`n", '<br>') + '</p>'
        if (Test-GamesModule '/api/modules/agentmail/state' $h) {
            $body = @{ to = $To; subject = $Subject; text = $Text } | ConvertTo-Json -Compress
            try {
                $r = Invoke-RestMethod ('http://127.0.0.1:' + $port + '/api/modules/agentmail/send') -Method Post -Headers $h -ContentType 'application/json' -Body $body -TimeoutSec 60
                if ($r.ok) { return ([pscustomobject]@{ ok = $true; via = 'smtp' }) }
                if ($r.error) { $errs += [string]$r.error }
            } catch {
                $errs += 'agent comms: ' + $_.Exception.Message
            }
        }
        if (Test-GamesModule '/api/modules/graph/me' $h) {
            $body = @{ to = $To; subject = $Subject; body = $html } | ConvertTo-Json -Compress
            try {
                $g = Invoke-RestMethod ('http://127.0.0.1:' + $port + '/api/modules/graph/send') -Method Post -Headers $h -ContentType 'application/json' -Body $body -TimeoutSec 60
                if ($g.ok) { return ([pscustomobject]@{ ok = $true; via = 'graph' }) }
                if ($g.error) { $errs += [string]$g.error }
            } catch {
                $errs += 'Microsoft 365: ' + $_.Exception.Message
            }
        }
        if (-not $errs.Count) { $errs += 'no email is set up (Settings > Agent comms, or sign in to Microsoft 365)' }
        return ([pscustomobject]@{ ok = $false; error = ($errs -join ' | ') })
    }
    if (-not (Test-GamesModule '/api/modules/whatsapp/status' $h)) { return ([pscustomobject]@{ ok = $false; error = 'WhatsApp is not running' }) }
    $body = @{ to = $To; text = $Text } | ConvertTo-Json -Compress
    try {
        # A bridge that cannot resolve a number can sit for a minute. The host is
        # waiting on a button, so fail at 25s and say so: the code is still valid and
        # can be read out.
        $r = Invoke-RestMethod ('http://127.0.0.1:' + $port + '/api/modules/whatsapp/send') -Method Post -Headers $h -ContentType 'application/json' -Body $body -TimeoutSec 25
        return ([pscustomobject]@{ ok = [bool]$r.ok; error = [string]$r.error })
    } catch {
        if ($_.Exception.Message -match 'Timeout|timed out|canceled') {
            return ([pscustomobject]@{ ok = $false; error = 'WhatsApp did not answer - the number may be wrong, or the bridge is busy' })
        }
        return ([pscustomobject]@{ ok = $false; error = 'WhatsApp: ' + $_.Exception.Message })
    }
}

function Test-GamesModule {
    # Is that module's route there at all? A disabled feature is the common case, and
    # "WhatsApp is not running" is a better sentence than a 404 from the host.
    param([string]$Path, $Headers)
    $port = 0
    try { $port = [int]((Get-Content (Join-Path $script:AppRoot 'jobs\server.port') -Raw) -replace '[^0-9]', '') } catch { }
    if (-not $port) { $port = 7795 }
    try {
        $null = Invoke-WebRequest ('http://127.0.0.1:' + $port + $Path) -Headers $Headers -UseBasicParsing -TimeoutSec 15
        return $true
    } catch {
        # A 401/500 still proves the route exists and the module answered.
        $code = 0
        try { $code = [int]$_.Exception.Response.StatusCode } catch { $code = 0 }
        return [bool]($code -and $code -ne 404)
    }
}

function New-GamesClaimCode {
    # A six-digit code with a lifetime, sent to the seat's phone or email. The code is
    # kept in plain text on purpose: when no transport is set up the host has to be
    # able to read it out, and a local database that leaks is a worse problem than
    # this. Attempts are capped, and a new code replaces the old one.
    param($S, [string]$Ticket, [string]$Channel, [string]$To, [string]$Name = '', [string]$Title = '')

    Confirm-GamesDb
    $minutes = 10
    try { $minutes = [int](Get-ConfigValue $S 'games.guestCodeMinutes'); if ($minutes -lt 2 -or $minutes -gt 60) { $minutes = 10 } } catch { }
    $code = (Get-Random -Minimum 100000 -Maximum 999999).ToString()
    $now = (Get-Date)
    $expires = $now.AddMinutes($minutes)
    [void](Invoke-GamesExec ('DELETE FROM game_claims WHERE ticket = ' + (ConvertTo-GamesSql $Ticket) + ' AND used IS NULL;'))
    # Used codes are kept only long enough to explain a log line; an unbounded table
    # of six-digit codes is a liability with no upside.
    try { [void](Invoke-GamesExec ('DELETE FROM game_claims WHERE used IS NOT NULL AND created < ' + (ConvertTo-GamesSql ((Get-Date).ToUniversalTime().AddDays(-2).ToString('yyyy-MM-ddTHH:mm:ssZ'))) + ';')) } catch { }
    [void](Invoke-GamesExec ('INSERT INTO game_claims (ticket, code, channel, sent_to, created, expires, attempts) VALUES (' +
            (ConvertTo-GamesSql $Ticket) + ', ' + (ConvertTo-GamesSql $code) + ', ' + (ConvertTo-GamesSql $Channel) + ', ' +
            (ConvertTo-GamesSql $To) + ', ' + (ConvertTo-GamesSql $now.ToString('o')) + ', ' + (ConvertTo-GamesSql $expires.ToString('o')) + ', 0);'))
    return $code
}

function Test-GamesClaimCode {
    # Wrong guesses are counted, and five ends that code. Expiry is checked before
    # the comparison, so a stale row can never be replayed.
    param([string]$Ticket, [string]$Code)

    Confirm-GamesDb
    $rows = @(Invoke-GamesQuery ('SELECT id, code, expires, attempts, used FROM game_claims WHERE ticket = ' +
            (ConvertTo-GamesSql $Ticket) + ' AND used IS NULL ORDER BY id DESC LIMIT 1;'))
    if (-not $rows.Count) { return 'no code was sent - ask for a new one' }
    $r = $rows[0]
    if ([string]$r.used) { return 'that code has already been used' }
    $exp = $null
    try { $exp = [datetime]::Parse([string]$r.expires) } catch { $exp = $null }
    if ($exp -and $exp -lt (Get-Date)) { return 'that code has expired - ask for a new one' }
    if ([int]$r.attempts -ge 5) { return 'too many tries - ask for a new code' }
    if (([string]$r.code) -ne (([string]$Code).Trim() -replace '[^0-9]', '')) {
        [void](Invoke-GamesExec ('UPDATE game_claims SET attempts = attempts + 1 WHERE id = ' + [int]$r.id + ';'))
        return 'that code is not right'
    }
    [void](Invoke-GamesExec ('UPDATE game_claims SET used = ' + (ConvertTo-GamesSql (Get-GamesNow)) + ' WHERE id = ' + [int]$r.id + ';'))
    return ''
}

function Get-GamesClaims {
    # The host's view of pending codes: what was sent, to whom, and the digits, so a
    # host whose WhatsApp is not paired can still read the code out over the phone.
    param([int]$Id)
    Confirm-GamesDb
    $rows = @(Invoke-GamesQuery ('SELECT ticket, code, channel, sent_to, created, expires, attempts FROM game_claims WHERE used IS NULL ORDER BY id DESC LIMIT 40;'))
    $row = Get-GamesRow -Id $Id
    $seats = @($row.seats | ConvertFrom-Json)
    $out = @()
    foreach ($r in $rows) {
        $seat = @($seats | Where-Object { [string]$_.ticket -and [string]$_.ticket -eq [string]$r.ticket })[0]
        if (-not $seat) { continue }
        $out += [pscustomobject]@{
            seat = [int]$seat.i; name = [string]$seat.name; code = [string]$r.code
            channel = [string]$r.channel; to = (ConvertTo-GamesMasked ([string]$r.sent_to) $(if ($r.channel -eq 'email') { 'mail' } else { 'tel' }))
            created = [string]$r.created; expires = [string]$r.expires; attempts = [int]$r.attempts
        }
    }
    return @($out)
}

function Get-GamesLobbies {
    # Everything this person holds a seat at. The lobby is the answer to "send someone
    # a link and let them see the games room": identity is the person, so the list is
    # their seats across every table, not the host's list.
    param([string]$Person, [string]$Key = '')

    if (-not $Person -and -not $Key) { return @() }
    Confirm-GamesDb
    $rows = @(Invoke-GamesQuery 'SELECT id, pack, title, status, seats, turn, winner, updated FROM games ORDER BY id DESC LIMIT 50')
    $out = @()
    foreach ($r in $rows) {
        $seats = @()
        try { $seats = @($r.seats | ConvertFrom-Json) } catch { continue }
        $mine = $null
        foreach ($s in $seats) {
            if ([string]$s.kind -ne 'human') { continue }
            if ($Person -and (Get-GamesPersonKey $s) -eq $Person) { $mine = $s; break }
            if ($Key -and [string]$s.key -eq $Key) { $mine = $s; break }
        }
        if (-not $mine) { continue }
        $turnSeat = @($seats | Where-Object { [int]$_.i -eq [int]$r.turn })[0]
        $out += [pscustomobject]@{
            id = [int]$r.id; pack = [string]$r.pack; title = [string]$r.title
            status = [string]$r.status; winner = [string]$r.winner
            seat = [int]$mine.i; name = [string]$mine.name
            players = (($seats | ForEach-Object { $_.name }) -join ' vs ')
            myTurn = [bool]($r.status -eq 'live' -and [int]$r.turn -eq [int]$mine.i)
            turn = [string]$(if ($r.status -eq 'live' -and $turnSeat) { $turnSeat.name } else { '' })
            updated = [string]$r.updated
        }
    }
    return @($out)
}

function Get-GamesWatchKey {
    # The read-only key for one table, minted the first time the host asks for the
    # watch link. It is not a seat and it cannot move anything; rotating it kills
    # every link already handed out.
    param([int]$Id, [switch]$Rotate)

    $row = Get-GamesRow -Id $Id
    $current = [string]$row.watchkey
    if ($current -and -not $Rotate) { return $current }
    $key = 'w' + [guid]::NewGuid().ToString('n').Substring(0, 15)
    [void](Invoke-GamesExec ('UPDATE games SET watchkey = ' + (ConvertTo-GamesSql $key) + ' WHERE id = ' + $Id + ';'))
    return $key
}

function Test-GamesWatchKey {
    # Does this string open a table for watching? Compared against that table's own
    # column, so a watch key from another table (or a rotated one) is not a pass.
    param($Row, [string]$Watch)
    if (-not $Row -or -not $Watch) { return $false }
    $current = ''
    try { $current = [string]$Row.watchkey } catch { $current = '' }
    return [bool]($current -and $current -eq $Watch)
}

function Test-GuestRate {
    # A small per-key (and per-IP when there is no key) bucket for the three guest
    # endpoints. It is a file plus a named mutex because feature modules are imported
    # per runspace and a script-scope counter would reset between requests. Failing
    # open on any error is deliberate: a limiter bug must not lock a table.
    param([string]$Bucket, [int]$Limit = 120)

    $file = Join-Path (Join-Path $script:AppRoot 'jobs') 'guest-rate.json'
    $mutex = $null
    $locked = $false
    try {
        $mutex = [System.Threading.Mutex]::new($false, 'Local\PowerAgentGuestRate')
        $locked = $mutex.WaitOne(800)
        if (-not $locked) { return $true }
        $doc = @{}
        if (Test-Path -LiteralPath $file) {
            try { $doc = Get-Content -LiteralPath $file -Raw | ConvertFrom-Json -AsHashtable } catch { $doc = @{} }
        }
        if (-not $doc -or $doc -isnot [hashtable]) { $doc = @{} }
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $entry = $doc[$Bucket]
        if (-not $entry) { $entry = @{ start = $now; count = 0 } }
        elseif (($now - [long]$entry.start) -ge 60) { $entry = @{ start = $now; count = 0 } }
        $entry.count = [int]$entry.count + 1
        $doc[$Bucket] = $entry
        foreach ($k in @($doc.Keys)) {
            if ($now - [long]$doc[$k].start -gt 300) { $doc.Remove($k) }
        }
        $json = $doc | ConvertTo-Json -Depth 4 -Compress
        [System.IO.File]::WriteAllText($file, $json, (New-Object System.Text.UTF8Encoding($false)))
        return ([int]$entry.count -le $Limit)
    } catch {
        return $true
    } finally {
        if ($locked -and $mutex) { try { $mutex.ReleaseMutex() } catch { } }
        if ($mutex) { $mutex.Dispose() }
    }
}

function Invoke-ModuleRoute {
    param($S, $Ctx, [string]$Path, [string]$Method, $Body = $null)

    if ($Path -notlike '/api/modules/games*') { return $false }
    $action = $Path.Trim()
    # Who is asking: 'local' on the desktop, 'token' for a script, else a user.
    # Get-RequestIdentity is exported by the host module because a feature module
    # cannot see core\90-auth.ps1's own functions.
    $as = ''
    try { $as = [string](Get-RequestIdentity $Ctx $S) } catch { $as = '' }
    # The host is this machine ('local'), the shared token, the anonymous caller when
    # auth is off, or a tablet holding the games-only pa_games cookie. The cookie is
    # not the dashboard token: it names one key from settings and only the games
    # routes read it.
    $gamesHost = Test-GamesHostCookie $S $Ctx
    $isHost = $gamesHost -or ($as -in @('local', 'token')) -or ((-not $S.AuthRequired) -and -not $as)
    if ($Path -eq '/api/modules/games/host') {
        $hostKey = Get-GamesHostKey $S
        $bodyToken = ''
        if ($Body) { try { $bodyToken = [string]$Body.token } catch { } }
        if ($Method -eq 'GET') {
            if (-not $isHost) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'only the host can see the games host key' }) 403
                return $true
            }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; configured = [bool]$hostKey; token = $hostKey })
            return $true
        }
        if ($Method -eq 'POST' -or $Method -eq 'PUT') {
            if (-not $isHost) {
                # A tablet provisioning itself: it must present the key it was given.
                if (-not ($hostKey -and $bodyToken -and $bodyToken -eq $hostKey)) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'that games host key is not valid' }) 403
                    return $true
                }
            } else {
                if ($bodyToken) {
                    if ($bodyToken -notmatch '^[A-Za-z0-9_-]{16,128}$') {
                        throw 'a host key needs 16-128 letters, digits, _ or -'
                    }
                    $hostKey = $bodyToken
                } else {
                    $hostKey = 'gh_' + [guid]::NewGuid().ToString('n') + [guid]::NewGuid().ToString('n').Substring(0, 8)
                }
                [void](Set-GamesHostKey $S $hostKey)
            }
            # The cookie is scoped to the games API, so nothing else on the origin ever
            # receives it. Secure on HTTPS; on a bare LAN cookie it has to be omitted or
            # the browser drops it.
            $secure = ''
            try { if ($Ctx.Request.IsSecureConnection) { $secure = '; Secure' } } catch { }
            $Ctx.Response.Headers.Add('Set-Cookie', ('pa_games=' + $hostKey + '; Path=/api/modules/games; HttpOnly; SameSite=Lax; Max-Age=2592000' + $secure))
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; host = $true; configured = $true; token = $hostKey })
            return $true
        }
        if ($Method -eq 'DELETE') {
            if (-not $isHost) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'only the host can clear the games host key' }) 403
                return $true
            }
            [void](Set-GamesHostKey $S '')
            $secure = ''
            try { if ($Ctx.Request.IsSecureConnection) { $secure = '; Secure' } } catch { }
            $Ctx.Response.Headers.Add('Set-Cookie', ('pa_games=; Path=/api/modules/games; HttpOnly; SameSite=Lax; Max-Age=0' + $secure))
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; host = $false; configured = $false })
            return $true
        }
    }
    # The rules of a game, open to anyone who is looking at that game. It is the same
    # text for the host and the guest, it is not per-table, and it contains nothing
    # secret - so it needs no key. The rate limiter still applies.
    if ($Path -eq '/api/modules/games/rules' -and $Method -eq 'GET') {
        $remoteIp = ''
        try { $remoteIp = [string]$Ctx.Request.RemoteEndPoint.Address } catch { }
        if ($remoteIp -and -not (Test-GuestRate -Bucket ('ip:' + $remoteIp) -Limit 400)) {
            try { $Ctx.Response.Headers.Add('Retry-After', '60') } catch { }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'too many requests - wait a minute' }) 429
            return $true
        }
        try {
            $pack = ''
            try { $pack = [string]$Ctx.Request.QueryString['pack'] } catch { }
            Send-JsonResponse $Ctx (Get-GamesRulesText -Pack $pack)
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 404
        }
        return $true
    }

    # The watch link: a read-only key for one table, minted on demand by the host and
    # rotatable. It opens the board and the log for anyone holding it, and nothing
    # else - no seat, no moves, no hands.
    if ($Path -eq '/api/modules/games/watch') {
        if (-not $isHost) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'only the host can make a watch link' }) 403
            return $true
        }
        try {
            $id = 0
            if ($Method -eq 'GET') { $id = [int]$Ctx.Request.QueryString['id'] } else { $id = [int]$Body.id }
            $rotate = ($Method -eq 'POST')
            $key = Get-GamesWatchKey -Id $id -Rotate:$rotate
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; id = $id; watch = $key; rotated = $rotate })
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }

    # The invite link: a ticket names a seat, a code sent to that seat's person proves
    # who they are, and only then is a session minted. Nothing here is host-only; the
    # ticket is the capability, exactly as the key was, but it does not open a table on
    # its own.
    if ($Path -eq '/api/modules/games/claim') {
        try {
            $ticket = ''
            if ($Method -eq 'GET') { try { $ticket = [string]$Ctx.Request.QueryString['t'] } catch { } }
            else { if ($Body) { try { $ticket = [string]$Body.t } catch { } } }
            $remoteIp = ''
            try { $remoteIp = [string]$Ctx.Request.RemoteEndPoint.Address } catch { }
            if (-not $isHost) {
                # Two ceilings: one ticket cannot be probed, and one address cannot walk
                # a list of tickets.
                if (-not (Test-GuestRate -Bucket ('claim:' + $ticket) -Limit 20) -or
                    ($remoteIp -and -not (Test-GuestRate -Bucket ('ip:' + $remoteIp) -Limit 400))) {
                    try { $Ctx.Response.Headers.Add('Retry-After', '60') } catch { }
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'too many tries - wait a minute' }) 429
                    return $true
                }
            }
            $hit = Find-GamesTicket $ticket
            if (-not $hit) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'that invite link is no longer valid - ask your host for a new one' }) 404
                return $true
            }
            $seat = $hit.seat
            $phone = [string]$seat.contact
            $email = [string]$seat.email
            $wantsCode = $true
            try { $wantsCode = [bool](Get-ConfigValue $S 'games.guestCode') } catch { }
            # A seat with no phone and no email can only be opened with a code the host
            # reads out, so it still needs one.
            $channels = @()
            if ($phone) { $channels += 'whatsapp' }
            if ($email) { $channels += 'email' }

            if ($Method -eq 'GET') {
                $pending = @(Invoke-GamesQuery ('SELECT channel, sent_to, expires FROM game_claims WHERE ticket = ' +
                        (ConvertTo-GamesSql $ticket) + ' AND used IS NULL ORDER BY id DESC LIMIT 1;'))
                $to = ''
                $chan = ''
                if ($pending.Count) {
                    $chan = [string]$pending[0].channel
                    $to = ConvertTo-GamesMasked ([string]$pending[0].sent_to) $(if ($chan -eq 'email') { 'mail' } else { 'tel' })
                }
                Send-JsonResponse $Ctx ([pscustomobject]@{
                        ok = $true; table = $hit.game; title = [string]$hit.title; pack = [string]$hit.pack
                        status = [string]$hit.status; seat = [int]$seat.i; name = [string]$seat.name
                        who = [string]$seat.who; code = $wantsCode
                        channels = [object[]]$channels
                        sentTo = $to; channel = $chan
                    })
                return $true
            }

            $channel = ''
            $codeIn = ''
            if ($Body) {
                $channel = ([string]$Body.channel).Trim().ToLowerInvariant()
                $codeIn = ([string]$Body.code).Trim()
            }

            # Verification switched off in Settings: the ticket alone opens its seat,
            # which is the pre-identity behaviour and is what a kitchen-LAN table wants.
            if (-not $wantsCode) {
                $person = Get-GamesPersonKey $seat
                [void](New-GamesGuestSession -S $S -Ctx $Ctx -Person $person -Name ([string]$seat.name) -Contact $phone)
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; verified = $true; name = [string]$seat.name; table = $hit.game; seat = [int]$seat.i })
                return $true
            }

            if ($codeIn) {
                $why = Test-GamesClaimCode -Ticket $ticket -Code $codeIn
                if ($why) {
                    Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $why }) 400
                    return $true
                }
                $person = Get-GamesPersonKey $seat
                [void](New-GamesGuestSession -S $S -Ctx $Ctx -Person $person -Name ([string]$seat.name) -Contact $phone)
                Write-GamesLogLine -Id $hit.game -Seat ([int]$seat.i) -Move 'signed in' -Note ([string]$seat.name + ' verified by code')
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; verified = $true; name = [string]$seat.name; table = $hit.game; seat = [int]$seat.i })
                return $true
            }

            if ($channel -notin @('whatsapp', 'email')) {
                $channel = $(if ($phone) { 'whatsapp' } elseif ($email) { 'email' } else { 'read' })
            }
            $to = $(if ($channel -eq 'email') { $email } else { $phone })
            $newCode = New-GamesClaimCode -S $S -Ticket $ticket -Channel $channel -To $to -Name ([string]$seat.name) -Title ([string]$hit.title)
            $masked = ConvertTo-GamesMasked $to $(if ($channel -eq 'email') { 'mail' } else { 'tel' })
            $minutes = 10
            try { $minutes = [int](Get-ConfigValue $S 'games.guestCodeMinutes'); if ($minutes -lt 2 -or $minutes -gt 60) { $minutes = 10 } } catch { }
            $sent = [pscustomobject]@{ ok = $false; error = '' }
            if ($channel -eq 'read') {
                $sent = [pscustomobject]@{ ok = $false; error = 'this seat has no phone or email - your host can read you the code' }
            } else {
                $text = 'Game House: ' + $newCode + ' is your code to join "' + [string]$hit.title + '" as ' + [string]$seat.name + '. It expires in ' + $minutes + ' minutes.'
                $sent = Send-GamesCode -S $S -Channel $channel -To $to -Text $text -Subject ('Game House code: ' + $newCode)
            }
            $out = [pscustomobject]@{
                ok = $true; sent = [bool]$sent.ok; channel = $channel; sentTo = $masked
                minutes = $minutes; error = [string]$sent.error
                # Only the host is shown the code: a guest must have received it.
                code = $(if ($isHost) { $newCode } else { '' })
            }
            Send-JsonResponse $Ctx $out
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }

    # The lobby: every table this person holds a seat at. The cookie is the identity;
    # nothing in the URL says who is asking.
    if ($Path -eq '/api/modules/games/guest') {
        $g = Get-GamesGuest $S $Ctx
        if ($Method -eq 'DELETE') {
            Clear-GamesGuestSession -Ctx $Ctx
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; signedOut = $true })
            return $true
        }
        if (-not $isHost) {
            # The lobby is cheap but it is a read a stranger can repeat: same ceiling
            # as the other open reads, per address.
            $remoteIp = ''
            try { $remoteIp = [string]$Ctx.Request.RemoteEndPoint.Address } catch { }
            if ($remoteIp -and -not (Test-GuestRate -Bucket ('guest:' + $remoteIp) -Limit 400)) {
                try { $Ctx.Response.Headers.Add('Retry-After', '60') } catch { }
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'too many requests - wait a minute' }) 429
                return $true
            }
        }
        if (-not $g) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'open the invite link your host sent you' }) 403
            return $true
        }
        $seats = @(Get-GamesLobbies -Person ([string]$g.person))
        Send-JsonResponse $Ctx ([pscustomobject]@{
                ok = $true
                me = [pscustomobject]@{ name = [string]$g.name; contact = (ConvertTo-GamesMasked ([string]$g.contact)) }
                seats = [object[]]$seats
            })
        return $true
    }

    # Pending codes for a table's seats, host only: the fallback when no transport is
    # set up is the host reading the digits out.
    if ($Path -eq '/api/modules/games/claims' -and $Method -eq 'GET') {
        if (-not $isHost) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'only the host can see the codes' }) 403
            return $true
        }
        try {
            $id = [int]$Ctx.Request.QueryString['id']
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; claims = [object[]](Get-GamesClaims -Id $id) })
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }

    # The host's one-click invitation: mint a code, then send the link *and* the
    # digits together so the guest needs no second round trip. Host only, because it
    # spends a message on the host's own account and returns the code.
    if ($Path -eq '/api/modules/games/invite' -and $Method -eq 'POST') {
        try {
            if (-not $isHost) { throw 'only the host can send an invitation' }
            $ticket = ([string]$Body.t).Trim()
            $channel = ([string]$Body.channel).Trim().ToLowerInvariant()
            if ($channel -notin @('whatsapp', 'email')) { throw 'say whatsapp or email' }
            $hit = Find-GamesTicket -Ticket $ticket
            if (-not $hit) { throw 'that seat has no invite ticket' }
            $seat = $hit.seat
            $to = ([string]$Body.to).Trim()
            if (-not $to) { $to = $(if ($channel -eq 'email') { [string]$seat.email } else { [string]$seat.contact }) }
            if (-not $to) { throw ('that seat has no ' + $(if ($channel -eq 'email') { 'email address' } else { 'phone number' }) + ' - add one to the contact, or read the code out') }
            $minutes = 10
            try { $minutes = [int](Get-ConfigValue $S 'games.guestCodeMinutes'); if ($minutes -lt 2 -or $minutes -gt 60) { $minutes = 10 } } catch { }
            $code = New-GamesClaimCode -S $S -Ticket $ticket -Channel $channel -To $to -Name ([string]$seat.name) -Title ([string]$hit.title)
            $link = ([string]$Body.link).Trim()
            $who = [string]$seat.name
            $text = $who + ', your seat at "' + [string]$hit.title + '" is ready.' + "`n`n" +
                $(if ($link) { 'Open ' + $link + "`n`n" } else { '' }) +
                'Your code: ' + $code + ' (it lasts ' + $minutes + ' minutes).'
            $sent = Send-GamesCode -S $S -Channel $channel -To $to -Text $text -Subject ('Your seat at ' + [string]$hit.title)
            # The code comes back to the host either way: if the message did not go,
            # the host reads it out.
            Send-JsonResponse $Ctx ([pscustomobject]@{
                    ok = $true; sent = [bool]$sent.ok; channel = $channel; code = $code; minutes = $minutes
                    to = (ConvertTo-GamesMasked $to $(if ($channel -eq 'email') { 'mail' } else { 'tel' }))
                    error = [string]$sent.error
                })
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }

    # Removing a table. Host only, and it takes its moves, chat and codes with it -
    # a table that is gone must not leave a live invite behind.
    if ($Path -eq '/api/modules/games/delete' -and $Method -eq 'POST') {
        try {
            if (-not $isHost) { throw 'only the host can remove a table' }
            $id = [int]$Body.id
            $row = Get-GamesRow -Id $id
            $tickets = @(@($row.seats | ConvertFrom-Json) | ForEach-Object { [string]$_.ticket } | Where-Object { $_ })
            [void](Invoke-GamesExec ('DELETE FROM game_moves WHERE game_id = ' + $id + ';'))
            [void](Invoke-GamesExec ('DELETE FROM game_chat WHERE game_id = ' + $id + ';'))
            foreach ($t in $tickets) { [void](Invoke-GamesExec ('DELETE FROM game_claims WHERE ticket = ' + (ConvertTo-GamesSql $t) + ';')) }
            [void](Invoke-GamesExec ('DELETE FROM games WHERE id = ' + $id + ';'))
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; id = $id; deleted = $true })
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }

    # The three key-open endpoints are the only public API surface; give them a
    # bucket so a script cannot hammer a table (or guess keys) without a ceiling.
    # A keyed caller is limited by its key, and every caller by its address.
    $guestEndpoints = @('/api/modules/games/state', '/api/modules/games/move', '/api/modules/games/chat')
    if (-not $isHost -and $Path -in $guestEndpoints) {
        $rateKey = ''
        if ($Method -eq 'GET') {
            try { $rateKey = [string]$Ctx.Request.QueryString['key'] } catch { }
            if (-not $rateKey) { try { $rateKey = [string]$Ctx.Request.QueryString['watch'] } catch { } }
        }
        else { try { $rateKey = [string]$Body.key } catch { } }
        $remoteIp = ''
        try { $remoteIp = [string]$Ctx.Request.RemoteEndPoint.Address } catch { }
        $bucket = $(if ($rateKey) { 'k:' + $rateKey } else { 'ip:' + $remoteIp })
        $allowed = Test-GuestRate -Bucket $bucket -Limit 120
        if ($allowed -and $remoteIp) { $allowed = Test-GuestRate -Bucket ('ip:' + $remoteIp) -Limit 400 }
        if (-not $allowed) {
            try { $Ctx.Response.Headers.Add('Retry-After', '60') } catch { }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'too many requests from this seat - try again in a minute' }) 429
            return $true
        }
    }
    if ($action -eq '/api/modules/games' -or $action -eq '/api/modules/games/') {
        if ($Method -eq 'GET') {
            if (-not $isHost) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'only the host can list the tables' }) 403
                return $true
            }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; packs = [object[]](Get-GamesPacks); games = [object[]](Get-GamesList) })
            return $true
        }
    }
    if ($Path -eq '/api/modules/games/state') {
        $id = 0
        $key = ''
        $watch = ''
        try { $id = [int]$Ctx.Request.QueryString['id'] } catch { }
        try { $key = [string]$Ctx.Request.QueryString['key'] } catch { }
        try { $watch = [string]$Ctx.Request.QueryString['watch'] } catch { }
        # A verified guest cookie names a person, and that person's seat at this table
        # is the authority - but only when the caller is not already the host. A host
        # who once signed in as a guest in the same browser kept the cookie, and it
        # demoted the whole dashboard.
        $guest = $(if ($isHost) { $null } else { Get-GamesGuest $S $Ctx })
        $contact = $(if ($guest) { [string]$guest.person } else { '' })
        if (-not $isHost) {
            $seatCheck = $null
            if ($contact) { try { $seatCheck = Resolve-GamesSeat -Id $id -Contact $contact } catch { } }
            if (-not $seatCheck -and $key) { try { $seatCheck = Resolve-GamesSeat -Id $id -Key $key -As $as -Contact $contact } catch { } }
            # A watch key is not a seat: it opens the board and the log, read-only.
            if (-not $seatCheck -and $watch) {
                try { if (Test-GamesWatchKey -Row (Get-GamesRow -Id $id) -Watch $watch) { $seatCheck = 'watch' } } catch { }
            }
            if (-not $seatCheck) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'that invite link is not valid for this table' }) 403
                return $true
            }
        }
        try {
            Send-JsonResponse $Ctx (Get-GamesGame -S $S -Id $id -As $as -Key $key -Contact $contact -Watch $watch)
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }
    if ($Path -eq '/api/modules/games/links' -and $Method -eq 'GET') {
        # Invite links are the host's to hand out. A guest asking for them would
        # be asking for everyone else's seat.
        if (-not $isHost) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'only the host can see the invite links' }) 403
            return $true
        }
        try {
            $id = [int]$Ctx.Request.QueryString['id']
            $row = Get-GamesRow -Id $id
            $links = @((@($row.seats | ConvertFrom-Json) | Where-Object { $_.kind -eq 'human' }) | ForEach-Object {
                    $t = Get-GamesSeatTicket -Id $id -Seat ([int]$_.i)
                    [pscustomobject]@{
                        seat = [int]$_.i; name = [string]$_.name; who = [string]$_.who; key = [string]$_.key
                        ticket = $t
                        # What the invite will be verified against, if anything.
                        phone = (ConvertTo-GamesMasked ([string]$_.contact))
                        email = (ConvertTo-GamesMasked ([string]$_.email) 'mail')
                    }
                })
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; id = $id; links = [object[]]$links })
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }
    if ($Path -eq '/api/modules/games/chat') {
        try {
            $guest = $(if ($isHost) { $null } else { Get-GamesGuest $S $Ctx })
            $contact = $(if ($guest) { [string]$guest.person } else { '' })
            $id = [int]$Ctx.Request.QueryString['id']
            if ($Method -eq 'GET') {
                if (-not $isHost) {
                    $ok = [bool](Resolve-GamesSeat -Id $id -Key ([string]$Ctx.Request.QueryString['key']) -As $as -Contact $contact)
                    if (-not $ok) {
                        # A spectator reads the chat too: that is most of the point of
                        # watching.
                        $w = ''
                        try { $w = [string]$Ctx.Request.QueryString['watch'] } catch { }
                        if ($w) { try { $ok = [bool](Test-GamesWatchKey -Row (Get-GamesRow -Id $id) -Watch $w) } catch { $ok = $false } }
                    }
                    if (-not $ok) {
                        Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'that invite link is not valid for this table' }) 403
                        return $true
                    }
                }
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; chat = [object[]](Get-GamesChat -Id $id) })
                return $true
            }
            $id2 = [int]$Body.id
            $key2 = [string]$Body.key
            $seat = Resolve-GamesSeat -Id $id2 -Key $key2 -As $as -Contact $contact
            if (-not $seat -and -not $isHost) {
                # Without a seat there is no name to post under; an anonymous
                # caller must not be able to talk as the host.
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'use your seat''s invite link to speak at the table' }) 403
                return $true
            }
            $name = $(if ($seat) { [string]$seat.name } else { 'host' })
            $seatIndex = $(if ($seat) { [int]$seat.i } else { -1 })
            if (-not (Add-GamesChat -Id $id2 -Text ([string]$Body.text) -Seat $seatIndex -Name $name -Source 'page')) {
                throw 'nothing to say'
            }
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; chat = [object[]](Get-GamesChat -Id $id2) })
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }
    if ($Path -eq '/api/modules/games/group' -and $Method -eq 'POST') {
        # Bind a table to a WhatsApp group so its chat mirrors there. Host only:
        # a guest binding the table to their own group would take the table's
        # conversation away from the person hosting it.
        if (-not $isHost) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'only the host can bind a group' }) 403
            return $true
        }
        try {
            $id = [int]$Body.id
            $jid = ([string]$Body.jid).Trim()
            [void](Get-GamesRow -Id $id)
            [void](Invoke-GamesExec ('UPDATE games SET groupjid = ' + (ConvertTo-GamesSql $jid) + ' WHERE id = ' + $id + ';'))
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; id = $id; group = $jid })
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }
    if ($Path -eq '/api/modules/games/syncwa' -and $Method -eq 'POST') {
        # Pull the bound WhatsApp chat into the table (host only). The page calls
        # this on its poll when a group is linked; a routine can call it too.
        if (-not $isHost) {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'only the host can sync the group' }) 403
            return $true
        }
        try {
            $id = [int]$Body.id
            $n = Sync-GamesFromWhatsApp -S $S -Id $id
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; added = [int]$n; chat = [object[]](Get-GamesChat -Id $id) })
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }
    if ($Path -eq '/api/modules/games/create' -and $Method -eq 'POST') {
        try {
            # Tables are opened by the host. A guest joins a seat that was made
            # for them, so the store of tables stays on the machine that hosts.
            if (-not $isHost) { throw 'only the host can open a table - join one that was made for you' }
            $pack = [string]$Body.pack
            $title = [string]$Body.title
            $seats = @($Body.seats)
            $g = New-GamesGame -S $S -Pack $pack -Seats $seats -Title $title -As $as
            Send-JsonResponse $Ctx $g
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }
    if ($Path -eq '/api/modules/games/move' -and $Method -eq 'POST') {
        try {
            $id = [int]$Body.id
            $move = [string]$Body.move
            $guest = $(if ($isHost) { $null } else { Get-GamesGuest $S $Ctx })
            $contact = $(if ($guest) { [string]$guest.person } else { '' })
            # Submit-GamesMove is the referee and refuses an anonymous caller; this
            # check only turns the refusal into a 403 rather than a 400.
            if (-not $isHost -and -not (Resolve-GamesSeat -Id $id -Key ([string]$Body.key) -As $as -Contact $contact)) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'that invite link is not valid for this table' }) 403
                return $true
            }
            $g = Submit-GamesMove -S $S -Id $id -Move $move -Job $null -As $as -Key ([string]$Body.key) -GamesHost $gamesHost -Contact $contact
            Send-JsonResponse $Ctx $g
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }
    if ($Path -eq '/api/modules/games/tick' -and $Method -eq 'POST') {
        try {
            if (-not $isHost) {
                Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = 'only the host can run the tick' }) 403
                return $true
            }
            # The tick starts bot jobs through the dashboard API, so it needs the
            # real agent state (jobs\server.port), not a settings-only stand-in.
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $true; note = (Invoke-GamesTickTool $S.Agent $null $null) })
        } catch {
            Send-JsonResponse $Ctx ([pscustomobject]@{ ok = $false; error = $_.Exception.Message }) 400
        }
        return $true
    }
    return $false
}

Export-ModuleMember -Function @(
    'Get-GamesPacks', 'Get-GamesRules', 'New-GamesGame', 'Get-GamesGame',
    'Submit-GamesMove', 'Get-GamesList', 'Invoke-GamesTickTool',
    'Get-GamesTools', 'Invoke-ModuleRoute', 'Sync-GamesSetup',
    # The tool handlers are resolved by NAME from a job runspace (see
    # Invoke-PluginTool), so they must be exported like any other command -
    # leaving them out is "plugin handler not available" in every run.
    'Invoke-GamesListTool', 'Invoke-GamesStateTool', 'Invoke-GamesMoveTool',
    'Get-GamesChat', 'Add-GamesChat'
)
