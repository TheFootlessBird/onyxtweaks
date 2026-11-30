# APP STORE - Chris Titus Tech's applications catalog (winget installs).
# Returns array of @{ Name; Cat; Desc; Winget }
# A missing / truncated / hand-edited apps.json gives an empty or partial store, never a crash at startup.
# Entries without a name or with an id that is not a plain winget id (spaces, quotes, & ...) are skipped:
# the id ends up on a winget command line. Duplicate ids are listed once.
$apps = @()
$jsonPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'data\apps.json'
$j = $null
try { $j = [IO.File]::ReadAllText($jsonPath) | ConvertFrom-Json -ErrorAction Stop } catch { $j = $null }
if ($j) {
    $seen = @{}
    foreach ($p in $j.PSObject.Properties) {
        $a = $p.Value
        if (-not $a) { continue }
        $id = ([string]$a.winget).Trim()
        $name = ([string]$a.content).Trim()
        if (-not $id -or -not $name) { continue }
        if ($id -notmatch '^(msstore:)?[A-Za-z0-9][A-Za-z0-9\.\-_+]*(;(msstore:)?[A-Za-z0-9][A-Za-z0-9\.\-_+]*)*$') { continue }
        if ($seen.ContainsKey($id.ToLowerInvariant())) { continue }
        $seen[$id.ToLowerInvariant()] = $true
        $apps += [pscustomobject]@{
            Name = $name
            Cat = if ($a.category) { [string]$a.category } else { 'Utilities' }
            Desc = if ($a.description) { [string]$a.description } else { '' }
            Winget = $id
        }
    }
}
$apps
