<#
.SYNOPSIS
    Posts today's USD economic events from Forex Factory to Discord with live countdowns.

.DESCRIPTION
    Downloads ff_calendar_thisweek.csv, filters for USD + today (ET), and posts
    a colored Discord embed via webhook. Each event line uses Discord's dynamic
    <t:UNIX:R> timestamps so every client renders a live countdown.

    Designed to run on GitHub Actions (ubuntu-latest, pwsh) with no local files.
    Works locally on Windows too.

.NOTES
    Webhook URL must be supplied via $env:DISCORD_WEBHOOK_URL (GH Actions secret).
#>

[CmdletBinding()]
param(
    [string]$WebhookUrl = $env:DISCORD_WEBHOOK_URL,
    [string]$CsvUrl     = 'https://nfs.faireconomy.media/ff_calendar_thisweek.csv',
    [string]$Country    = 'USD',
    [string]$StateFile  = $(if ($env:STATE_FILE) { $env:STATE_FILE } else { './state/daily-post.json' })
)

$ErrorActionPreference = 'Stop'

if (-not $WebhookUrl) {
    throw "DISCORD_WEBHOOK_URL is not set. Configure it as a GH Actions secret or local env var."
}

# --- Timezone setup --------------------------------------------------
# Forex Factory's public CSV (ff_calendar_thisweek.csv) reports times in UTC
# and dates as UTC calendar days. We display via Discord dynamic timestamps,
# which render in each viewer's local zone automatically — no server-side
# conversion needed for display. ET is used only for the "today" header and
# the workday filter (to match the user's local concept of "today").
$EtZone = [System.TimeZoneInfo]::FindSystemTimeZoneById(
    $(if ($IsWindows -or $env:OS -eq 'Windows_NT') { 'Eastern Standard Time' } else { 'America/New_York' })
)
$NowEt   = [System.TimeZoneInfo]::ConvertTimeFromUtc([datetime]::UtcNow, $EtZone)
$TodayEt = $NowEt.Date

# --- Dot-source the market calendar (for holiday awareness) --------
. (Join-Path $PSScriptRoot 'Market-Calendar.ps1')
$TodayHoliday = Get-MarketHoliday $TodayEt

# --- Dedup: skip if we already posted today ---
# Multiple schedulers (GH cron + Cloudflare) may both fire today, and either
# may execute late. We post on the first to land and skip subsequent triggers.
# FORCE_POST=true bypasses this (manual override).
$todayEtKey = $TodayEt.ToString('yyyy-MM-dd')
$forcePost  = ($env:FORCE_POST -eq 'true')
$lastPosted = $null
if (Test-Path $StateFile) {
    try {
        $loaded = Get-Content $StateFile -Raw | ConvertFrom-Json
        $lastPosted = [string]$loaded.last_posted_date
    } catch {}
}
if (-not $forcePost -and $lastPosted -eq $todayEtKey) {
    Write-Host "Already posted today ($todayEtKey). Skipping (set FORCE_POST=true to override)."
    return
}

# --- Time window: automatic runs only post 8:00–9:30 AM ET ---
# GH cron fallbacks can fire hours late (seen 5:43 AM, 10:45 PM), and the DST
# dual-crons fire at both 7:05 and 8:05 ET. Only a trigger inside the window posts.
$windowStart = $TodayEt.AddHours(8)
$windowEnd   = $TodayEt.AddHours(9).AddMinutes(30)
if (-not $forcePost -and ($NowEt -lt $windowStart -or $NowEt -ge $windowEnd)) {
    Write-Host ("Outside post window (now {0} ET, window 08:00-09:30). Skipping." -f $NowEt.ToString('HH:mm'))
    return
}

# --- Download CSV ----------------------------------------------------
Write-Host "Fetching $CsvUrl"
$csvText = Invoke-RestMethod -Uri $CsvUrl -Method Get
$rows    = $csvText | ConvertFrom-Csv

# --- Filter to today's USD events -----------------------------------
$todays = foreach ($r in $rows) {
    if ($r.Country -ne $Country) { continue }
    # Skip FF's "Bank Holiday" rows — redundant with our own closure line.
    if ($r.Impact -eq 'Holiday') { continue }

    # Date is MM-DD-YYYY in the FF feed.
    $eventDate = [datetime]::MinValue
    if (-not [datetime]::TryParseExact(
            [string]$r.Date, [string]'MM-dd-yyyy',
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::None,
            [ref]$eventDate)) {
        continue
    }
    if ($eventDate.Date -ne $TodayEt) { continue }

    # Time may be "8:30am", "All Day", "Tentative", or blank. Only the first parses.
    $eventUtc      = $null
    $hasParsedTime = $false
    $parsedTime    = [datetime]::MinValue
    $timeFormats   = [string[]]@('h:mmtt','htt')
    if ([datetime]::TryParseExact(
            [string]$r.Time, $timeFormats,
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::None,
            [ref]$parsedTime)) {
        # CSV times are already UTC; mark Kind=Utc so DateTimeOffset reads correctly.
        $eventUtc = [datetime]::SpecifyKind(
            $eventDate.Date.Add($parsedTime.TimeOfDay),
            [System.DateTimeKind]::Utc)
        $hasParsedTime = $true
    }

    [pscustomobject]@{
        Title     = $r.Title
        Impact    = $r.Impact
        Forecast  = $r.Forecast
        Previous  = $r.Previous
        TimeRaw   = $r.Time
        HasTime   = $hasParsedTime
        EventUtc  = $eventUtc
    }
}

# Sort: timed events by time, all-day/tentative at the end.
$todays = @($todays | Sort-Object @{Expression = { -not $_.HasTime }}, EventUtc)

# --- Build embed fields (matches original Windows script layout) ----
function Get-ImpactEmoji([string]$impact) {
    switch ($impact.ToLower()) {
        'high'    { '🔴' }
        'medium'  { '🟠' }
        'low'     { '🟡' }
        'holiday' { '🏖️' }
        default   { '⚪' }
    }
}

$fields = @()
foreach ($e in $todays) {
    $emoji = Get-ImpactEmoji $e.Impact

    if ($e.HasTime) {
        $etTime  = [System.TimeZoneInfo]::ConvertTimeFromUtc($e.EventUtc, $EtZone)
        $timeStr = $etTime.ToString('h:mm tt')
    }
    else {
        $timeStr = $e.TimeRaw
    }

    $valueParts = @()
    if ($e.Forecast) { $valueParts += "Forecast: $($e.Forecast)" }
    if ($e.Previous) { $valueParts += "Previous: $($e.Previous)" }
    $value = $valueParts -join ' | '   # empty string when no data — Discord renders with minimal gap

    $fields += @{
        name   = "$emoji $timeStr — $($e.Title)"
        value  = $value
        inline = $false
    }
}

# --- Embed color by highest impact ----------------------------------
$color = 8421504  # gray (default / no news)
if ($todays.Count -gt 0) {
    $impacts = $todays.Impact
    if ($impacts -contains 'High')        { $color = 15147282 }   # red
    elseif ($impacts -contains 'Medium')  { $color = 15105570 }   # orange
    elseif ($impacts -contains 'Low')     { $color = 15844367 }   # yellow
}

$dayHeader = $NowEt.ToString('dddd, MMM. d')
$embed = @{
    title  = "**__ $dayHeader __**"
    color  = $color
    fields = $fields
}

# --- Build description: today's closure (if any) + upcoming-closure lookahead ---
$descParts = @()

if ($TodayHoliday) {
    $futuresLine = ''
    $todayFutures = Get-FuturesHolidaySchedule $TodayEt
    if ($todayFutures) {
        if ($todayFutures.EarlyCloseEt) {
            $fh, $fm = $todayFutures.EarlyCloseEt.Split(':')
            $cT = (Get-Date 0).AddHours([int]$fh).AddMinutes([int]$fm)
            $futuresLine = " | Futures early close $($cT.ToString('h:mm tt')) ET"
        } elseif ($todayFutures.Note) {
            $futuresLine = " | $($todayFutures.Note)"
        }
    }
    $descParts += ":classical_building: **US Markets Closed today in observance of $TodayHoliday**$futuresLine"
}

# Look ahead 5 days for upcoming closures.
$LookaheadDays  = 5
$upcomingBlocks = @()
for ($i = 1; $i -le $LookaheadDays; $i++) {
    $checkDate = $TodayEt.AddDays($i)
    $h = Get-MarketHoliday $checkDate
    if (-not $h) { continue }
    $f = Get-FuturesHolidaySchedule $checkDate
    $futuresStatus = if ($f -and $f.EarlyCloseEt) {
        $fh, $fm = $f.EarlyCloseEt.Split(':')
        $cT = (Get-Date 0).AddHours([int]$fh).AddMinutes([int]$fm)
        "Futures early close $($cT.ToString('h:mm tt')) ET"
    } elseif ($f -and $f.Note) {
        $f.Note
    } else { 'Futures status unknown' }
    $dayLabel = $checkDate.ToString('ddd MMM d')
    $upcomingBlocks += ":warning: **$dayLabel — $h**`n   Equity closed | $futuresStatus"
}
if ($upcomingBlocks.Count) { $descParts += ($upcomingBlocks -join "`n") }

if ($descParts.Count) { $embed.description = ($descParts -join "`n") }

if ($todays.Count -eq 0) {
    $noEvents = 'No scheduled economic releases.'
    $embed.description = if ($embed.description) { "$($embed.description)`n$noEvents" } else { $noEvents }
    $embed.Remove('fields')
}

# --- Post to Discord -------------------------------------------------
$payload = @{
    embeds           = @($embed)
    allowed_mentions = @{ parse = @() }   # never ping @everyone/@here by accident
}
# Tuesdays: "Tally Tuesday" header above the embed (Discord large-heading markdown).
if ($NowEt.DayOfWeek -eq [System.DayOfWeek]::Tuesday) {
    $payload.content = '# :bar_chart: Tally Tuesday'
}
$payload = $payload | ConvertTo-Json -Depth 8

Invoke-RestMethod -Uri $WebhookUrl `
                  -Method Post `
                  -ContentType 'application/json; charset=utf-8' `
                  -Body $payload | Out-Null

# Mark today as posted so subsequent triggers today skip.
$stateDir = Split-Path $StateFile -Parent
if ($stateDir -and -not (Test-Path $stateDir)) {
    New-Item -ItemType Directory -Path $stateDir -Force | Out-Null
}
@{ last_posted_date = $todayEtKey } | ConvertTo-Json | Out-File -FilePath $StateFile -Encoding utf8 -Force

Write-Host ("Posted {0} USD event(s) for {1}." -f $todays.Count, $TodayEt.ToString('yyyy-MM-dd'))
