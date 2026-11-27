<#
  db-update.ps1 - guided database update for UAT and production.

  Run it from the backend folder, in your own terminal:

    .\scripts\db-update.ps1 -Target uat            check only, changes nothing
    .\scripts\db-update.ps1 -Target uat  -Apply    check, confirm, apply, verify
    .\scripts\db-update.ps1 -Target prod           check only, changes nothing
    .\scripts\db-update.ps1 -Target prod -Apply    check, confirm, apply, verify

  It loads the owner connection string itself (.env.uat for UAT, .env for
  production), never prints it, and leaves your terminal variables as they were.
  It never uses --reset or --baseline-through.

  Production is accepted only when ALL of these hold:
    - the host is listed in PROTECTED_DB_HOSTS in .env.uat
    - the database has no UAT marker
    - you are on main, equal to origin/main, with no edited migration files
    - to apply: every waiting file is already on UAT with the same content
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)][ValidateSet('uat', 'prod')][string]$Target,
  [switch]$Apply
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2

$root = Split-Path -Parent $PSScriptRoot
$label = 'UAT'
if ($Target -eq 'prod') { $label = 'PRODUCTION' }

function Title($m) { Write-Host ''; Write-Host $m -ForegroundColor Cyan }
function Say($m)   { Write-Host "  $m" }
function Ok($m)    { Write-Host "  OK    $m" -ForegroundColor Green }
function Note($m)  { Write-Host "  NOTE  $m" -ForegroundColor Yellow }
function Stop-Run($m) { throw [System.OperationCanceledException]::new($m) }

# One value from an env file. The value is returned to the script and never printed.
function Get-EnvValue([string]$File, [string]$Name) {
  $path = Join-Path $root $File
  if (-not (Test-Path $path)) { Stop-Run "$File was not found in $root." }
  $line = Get-Content $path | Where-Object { $_ -match "^\s*$Name\s*=" } | Select-Object -Last 1
  $value = ("$line" -replace "^\s*$Name\s*=\s*", '').Trim()
  if ($value -match '^(["''])(.*)\1') { return $Matches[2] }
  return ($value -replace '\s+#.*$', '').Trim()
}

# Neon gives one database two host names, with and without "-pooler".
function Get-BaseHost([string]$Name) {
  return ($Name.Trim().ToLower() -replace '^([^.]+)-pooler(\.|$)', '$1$2')
}

function Invoke-Sql([string]$Url, [string]$Sql) {
  $out = & psql $Url -X -q -At -v ON_ERROR_STOP=1 -c $Sql
  if ($LASTEXITCODE -ne 0) { Stop-Run 'psql could not run a query. Read its message above. Nothing was changed by that query.' }
  return @($out | Where-Object { $_ -ne '' })
}

# Connects to UAT or production and proves it is the one asked for.
function Get-Database([string]$Which) {
  if ($Which -eq 'uat') { $file = '.env.uat'; $name = 'UAT_ADMIN_DATABASE_URL' }
  else                  { $file = '.env';     $name = 'ADMIN_DATABASE_URL' }
  $url = Get-EnvValue $file $name
  if (-not $url) { Stop-Run "$name is missing or empty in $file." }
  try { $dbHost = ([uri]$url).Host.ToLower() } catch { Stop-Run "$name in $file is not a valid connection address." }
  if (-not $dbHost) { Stop-Run "$name in $file has no host name." }

  $protected = @((Get-EnvValue '.env.uat' 'PROTECTED_DB_HOSTS') -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  if ($protected.Count -eq 0) { Stop-Run 'PROTECTED_DB_HOSTS in .env.uat is empty. It must hold the production host.' }
  $base = Get-BaseHost $dbHost
  $isProtected = @($protected | Where-Object { $p = Get-BaseHost $_; $base -eq $p -or $base.EndsWith(".$p") }).Count -gt 0

  if ($Which -eq 'prod' -and -not $isProtected) {
    Stop-Run "$dbHost is not listed in PROTECTED_DB_HOSTS in .env.uat, so it is not accepted as production. If it really is production, add its host name there."
  }
  if ($Which -eq 'uat' -and $isProtected) { Stop-Run "$dbHost is a protected host, which means production. It cannot be used as UAT." }

  $marker = @(Invoke-Sql $url "SELECT to_regclass('gt_uat.environment') IS NOT NULL")[0]
  if ($Which -eq 'prod' -and $marker -ne 'f') { Stop-Run "$dbHost carries the UAT marker, so it is not production." }
  if ($Which -eq 'uat' -and $marker -ne 't')  { Stop-Run "$dbHost has no UAT marker, so it is not accepted as UAT." }

  return @{ Url = $url; DbHost = $dbHost }
}

# filename -> checksum, or $null when the database has no history table.
function Get-History([string]$Url) {
  if (@(Invoke-Sql $Url "SELECT to_regclass('public.schema_migrations') IS NOT NULL")[0] -ne 't') { return $null }
  $history = @{}
  foreach ($row in (Invoke-Sql $Url "SELECT filename, coalesce(checksum, '') FROM public.schema_migrations")) {
    $parts = $row.Split('|')
    $history[$parts[0]] = $parts[1]
  }
  return $history
}

# The same checksum migrate.mjs records: sha256 of the text with Windows line endings normalised.
function Get-Checksum([string]$Path) {
  $text = [System.Text.Encoding]::UTF8.GetString([System.IO.File]::ReadAllBytes($Path)).Replace("`r`n", "`n")
  $sha = [System.Security.Cryptography.SHA256]::Create()
  return -join ($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($text)) | ForEach-Object { $_.ToString('x2') })
}

function Get-Number([string]$Name) { return [int]($Name -split '_')[0] }

$startFolder = Get-Location
try {
  Set-Location $root
  $mode = 'check only, nothing will be changed'
  if ($Apply) { $mode = 'check, then apply after you confirm' }
  Write-Host ''
  Write-Host "Database update: $label ($mode)" -ForegroundColor White

  foreach ($tool in 'git', 'node', 'psql') {
    if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) { Stop-Run "$tool was not found on this computer's PATH." }
  }

  # ------------------------------------------------------------------ 1
  Title '1. Your code'
  if (-not (Test-Path 'migrate.mjs') -or -not (Select-String -Path 'migrate.mjs' -Pattern 'baseline-through' -Quiet)) {
    Stop-Run 'This migrate.mjs is the old one, which runs every file again. Update your code first: git switch main; git pull'
  }
  $branch = "$(& git branch --show-current)"
  Say "branch $branch, commit $(& git log -1 --format=%h)"
  $edited = @(& git status --porcelain --untracked-files=all | ForEach-Object { $_.Substring(3) } |
    Where-Object { $_ -match '^(\d+_[^/]*\.sql|migrate\.mjs|check_migrations\.sql)$' -and $_ -notmatch '^99_' })
  if ($Target -eq 'prod') {
    & git fetch --quiet origin
    if ($LASTEXITCODE -ne 0) { Stop-Run 'git fetch failed, so the code cannot be compared with GitHub.' }
    if ($branch -ne 'main') { Stop-Run 'Production only gets merged code. Run: git switch main; git pull' }
    if ("$(& git rev-parse HEAD)" -ne "$(& git rev-parse origin/main)") { Stop-Run 'Your main differs from GitHub. Run: git pull' }
    if ($edited.Count) { Stop-Run "These migration files are edited but not merged: $($edited -join ', ')" }
    Ok 'on main, same as GitHub, no edited migration files'
  }
  elseif ($edited.Count) { Note "not committed yet: $($edited -join ', ')" }
  else { Ok 'no uncommitted migration files' }

  # ------------------------------------------------------------------ 2
  Title "2. The database ($label)"
  $db = Get-Database $Target
  Ok "host $($db.DbHost)"
  Ok 'host list and UAT marker agree that this is the database you asked for'
  Say "PostgreSQL $(@(Invoke-Sql $db.Url 'SHOW server_version')[0])"
  if (@(Invoke-Sql $db.Url "SELECT rolcanlogin FROM pg_roles WHERE rolname = 'gt_app'")[0] -ne 't') {
    Stop-Run 'The app user gt_app cannot log in. The migration script would give it a new password. Find out why first.'
  }

  # ------------------------------------------------------------------ 3
  Title '3. What has run, and what is waiting'
  $files = @(Get-ChildItem -Path $root -File -Filter '*.sql' |
    Where-Object { $_.Name -match '^\d+_.*\.sql$' -and $_.Name -notmatch '^99_' } | Sort-Object Name)
  $history = Get-History $db.Url
  if ($null -eq $history -or $history.Count -eq 0) {
    Stop-Run 'This database has no migration history. See "A database that existed before 29_schema_migrations.sql" in README.dev.md.'
  }
  $names = @($files | ForEach-Object { $_.Name })
  $ahead = @($history.Keys | Where-Object { $names -notcontains $_ -and $_ -ne '04_seed.sql' } | Sort-Object)
  if ($ahead.Count) {
    Stop-Run "The database has files your code does not have: $($ahead -join ', '). You are probably on an older branch."
  }
  $newest = ($history.Keys | ForEach-Object { Get-Number $_ } | Measure-Object -Maximum).Maximum
  Ok "$($history.Count) files recorded, up to number $newest"

  foreach ($f in $files) {
    if ($history.ContainsKey($f.Name) -and $history[$f.Name] -and $history[$f.Name] -ne (Get-Checksum $f.FullName)) {
      Note "$($f.Name) has changed since it was recorded. It will NOT run again. Put new changes in a new numbered file."
    }
  }

  $waiting = @($files | Where-Object { -not $history.ContainsKey($_.Name) })
  $late = @($waiting | Where-Object { (Get-Number $_.Name) -lt $newest } | ForEach-Object { $_.Name })
  if ($late.Count) { Stop-Run "Out of order: $($late -join ', ') is older than number $newest but was never recorded. Find out why first." }

  if ($waiting.Count -eq 0) {
    Ok 'Nothing is waiting. The database matches your code.'
    Write-Host ''
    Write-Host 'FINISHED. Nothing was changed.' -ForegroundColor Green
    exit 0
  }
  Say 'waiting to be applied, in this order:'
  foreach ($f in $waiting) { Say "    $($f.Name)" }

  if (-not $Apply) {
    Write-Host ''
    Write-Host 'CHECK FINISHED. Nothing was changed. To apply:' -ForegroundColor Green
    Say ".\scripts\db-update.ps1 -Target $Target -Apply"
    exit 0
  }

  # ------------------------------------------------------------------ 4
  Title '4. Before applying'
  if ($Target -eq 'prod') {
    $uat = Get-Database 'uat'
    $uatHistory = Get-History $uat.Url
    $untried = @($waiting | Where-Object {
        $null -eq $uatHistory -or -not $uatHistory.ContainsKey($_.Name) -or $uatHistory[$_.Name] -ne (Get-Checksum $_.FullName)
      } | ForEach-Object { $_.Name })
    if ($untried.Count) {
      Stop-Run "Not on UAT yet, or different there: $($untried -join ', '). Apply to UAT and test first. (A nightly UAT rebuild removes files that are not merged into main.)"
    }
    Ok 'every waiting file is already on UAT with the same content'
    Say 'In the Neon console, create a backup branch of production now. Leave it untouched.'
    $backup = Read-Host '  Name of the backup branch you just made'
    if (-not "$backup".Trim()) { Stop-Run 'No backup named. Nothing was changed.' }
  }
  $answer = Read-Host "  Type $label to apply $($waiting.Count) file(s)"
  if ("$answer" -cne $label) { Stop-Run 'Not confirmed. Nothing was changed.' }

  # ------------------------------------------------------------------ 5
  Title '5. Applying'
  $before = @{
    ADMIN_DATABASE_URL = $env:ADMIN_DATABASE_URL
    APP_DB_PASSWORD    = $env:APP_DB_PASSWORD
    NODE_NO_WARNINGS   = $env:NODE_NO_WARNINGS
  }
  try {
    $env:ADMIN_DATABASE_URL = $db.Url
    $env:APP_DB_PASSWORD = $null        # so the app password cannot be changed
    $env:NODE_NO_WARNINGS = '1'         # hides the harmless SSL mode notice
    & node migrate.mjs
    $code = $LASTEXITCODE
  }
  finally {
    foreach ($key in $before.Keys) { [Environment]::SetEnvironmentVariable($key, $before[$key], 'Process') }
  }
  if ($code -ne 0) {
    Stop-Run 'The migration script stopped with an error. Do not retry yet. Copy its message, without any password, and run the check again to see what was recorded.'
  }

  # ------------------------------------------------------------------ 6
  Title '6. Verify'
  $after = Get-History $db.Url
  $missing = @($waiting | Where-Object { -not $after.ContainsKey($_.Name) } | ForEach-Object { $_.Name })
  if ($missing.Count) { Stop-Run "Still not recorded: $($missing -join ', ')" }
  Ok 'every waiting file is now recorded'
  if (@(Invoke-Sql $db.Url "SELECT rolcanlogin FROM pg_roles WHERE rolname = 'gt_app'")[0] -ne 't') { Stop-Run 'gt_app can no longer log in.' }
  Ok 'gt_app is still allowed to log in'
  $open = @(Invoke-Sql $db.Url "SELECT has_table_privilege('gt_app', 'public.schema_migrations', 'SELECT') OR has_table_privilege('gt_owner', 'public.schema_migrations', 'SELECT') OR has_table_privilege('gt_attendant', 'public.schema_migrations', 'SELECT')")[0]
  if ($open -ne 'f') { Stop-Run 'The app roles can read the history table. They should not.' }
  Ok 'the app roles cannot read the history table'
  Say 'latest records:'
  foreach ($row in (Invoke-Sql $db.Url "SELECT filename || '   ' || coalesce(note, 'applied') FROM public.schema_migrations ORDER BY split_part(filename, '_', 1)::int DESC LIMIT 4")) { Say "    $row" }

  Write-Host ''
  Write-Host "FINISHED. $label is updated." -ForegroundColor Green
  Say 'Now check by hand: open the app in a private window, sign in as the owner,'
  Say 'and open the dashboard and the stock list.'
  if ($Target -eq 'prod') { Say 'Do not record test sales on production.' }
  exit 0
}
catch [System.OperationCanceledException] {
  Write-Host ''
  Write-Host "STOP  $($_.Exception.Message)" -ForegroundColor Red
  exit 1
}
catch {
  Write-Host ''
  Write-Host "ERROR  $($_.Exception.Message)" -ForegroundColor Red
  Write-Host "       at line $($_.InvocationInfo.ScriptLineNumber). Do not retry until you know why."
  exit 1
}
finally {
  Set-Location $startFolder
}
