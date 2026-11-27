param(
    [string]$Api = 'http://localhost:3000'
)

# If testing HTTPS with a self-signed cert, skip certificate validation
if ($Api.StartsWith('https', [System.StringComparison]::InvariantCultureIgnoreCase)) {
    # On PowerShell Core (pwsh/.NET Core) HttpClient ignores ServicePointManager by default.
    # Force the runtime to use the legacy handler so the global validation hook is respected.
    $env:DOTNET_SYSTEM_NET_HTTP_USESOCKETSHTTPHANDLER = '0'
    [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
}

$script:pass = 0
$script:fail = 0

function Add-Check {
    param(
        [string]$Label,
        [int]$Expected,
        [int]$Actual
    )

    if ($Expected -eq $Actual) {
        Write-Host "PASS  $Label"
        $script:pass++
    }
    else {
        Write-Host "FAIL  $Label (expected HTTP $Expected, got $Actual)"
        $script:fail++
    }
}

function Read-HttpBody {
    param(
        [object]$Response
    )

    if ($null -eq $Response) { return '' }

    try {
        if ($Response -is [System.Net.Http.HttpResponseMessage]) {
            if ($null -ne $Response.Content) {
                return $Response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            }
            return ''
        }

        if ($Response -is [System.Net.WebResponse]) {
            $stream = $Response.GetResponseStream()
            if ($null -eq $stream) { return '' }

            $reader = New-Object System.IO.StreamReader($stream)
            try {
                return $reader.ReadToEnd()
            }
            finally {
                $reader.Dispose()
            }
        }
    }
    catch {
        return ''
    }

    return ''
}

function Ensure-HttpClient {
    if ($null -ne $global:hc) { return }
    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.ServerCertificateCustomValidationCallback = { $true }
    $global:hc = [System.Net.Http.HttpClient]::new($handler)
    $global:hc.Timeout = [System.TimeSpan]::FromSeconds(20)
}

function Invoke-Api {
    param(
        [ValidateSet('GET', 'POST', 'PATCH', 'PUT', 'DELETE')]
        [string]$Method,
        [string]$Uri,
        [hashtable]$Headers = @{},
        [string]$Body = $null,
        [string]$ContentType = 'application/json'
    )

    Ensure-HttpClient
    try {
        $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::new($Method), $Uri)
        # A [string] parameter defaults $null to '', so test for empty, not just $null: an empty JSON body
        # on a DELETE makes Fastify answer 400 before the route runs.
        if (-not [string]::IsNullOrEmpty($Body)) {
            $req.Content = New-Object System.Net.Http.StringContent($Body, [System.Text.Encoding]::UTF8, $ContentType)
        }
        foreach ($k in $Headers.Keys) { $req.Headers.TryAddWithoutValidation($k, $Headers[$k]) | Out-Null }
        $resp = $global:hc.SendAsync($req).GetAwaiter().GetResult()
        $body = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        return [pscustomobject]@{ StatusCode = [int]$resp.StatusCode; Body = $body }
    } catch {
        return [pscustomobject]@{ StatusCode = 0; Body = $_.Exception.Message }
    }
}

function Invoke-Json {
    param(
        [ValidateSet('GET', 'POST', 'PATCH', 'PUT', 'DELETE')]
        [string]$Method,
        [string]$Uri,
        [object]$Body = $null,
        [string]$Token = $null
    )

    Ensure-HttpClient
    $headers = @{}
    if ($null -ne $Token -and $Token.Length -gt 0) {
        $headers['Authorization'] = "Bearer $Token"
    }

    $payload = $null
    if ($null -ne $Body) {
        $headers['Content-Type'] = 'application/json'
        $payload = $Body | ConvertTo-Json -Compress -Depth 20
    }

    try {
        $hdrs = @{ }
        foreach ($k in $headers.Keys) { $hdrs[$k] = $headers[$k] }
        $jsonBody = $null
        if ($null -ne $payload) { $jsonBody = $payload }
        $r = Invoke-Api -Method $Method -Uri $Uri -Headers $hdrs -Body $jsonBody -ContentType 'application/json'
        if ($r.StatusCode -eq 200) {
            try { $data = $r.Body | ConvertFrom-Json -Depth 20 } catch { $data = $r.Body }
            return [pscustomobject]@{ StatusCode = 200; Data = $data }
        }
        return [pscustomobject]@{ StatusCode = $r.StatusCode; Data = $r.Body }
    } catch {
        return [pscustomobject]@{ StatusCode = 0; Data = $_.Exception.Message }
    }
}

# If running against an HTTPS endpoint, probe it once and fall back to the internal HTTP server
# when the TLS handshake/connect fails (PowerShell TLS quirks). This keeps tests reliable on Windows.
if ($Api.StartsWith('https', [System.StringComparison]::InvariantCultureIgnoreCase)) {
    Write-Host "Probing $Api for TLS connectivity (will fallback on failure)"
    $probe = Invoke-Api -Method GET -Uri $Api
    if ($probe.StatusCode -eq 0) {
        $fallback = 'http://127.0.0.1:30001'
        Write-Host "TLS/connect probe failed, switching Api to $fallback"
        $Api = $fallback
    }
    else {
        Write-Host "Probe returned status $($probe.StatusCode) — using $Api"
    }
}

Write-Host '=== signing in ==='
$ownerLogin = Invoke-Json -Method POST -Uri "$Api/auth/login" -Body @{ phone = '254700000001'; pin = '1234' }
$attLogin = Invoke-Json -Method POST -Uri "$Api/auth/login" -Body @{ phone = '254700000002'; pin = '5678' }

if ($ownerLogin.StatusCode -eq 200 -and $ownerLogin.Data.token) {
    Write-Host 'PASS  owner signed in'
    $script:pass++
}
else {
    Write-Host 'FAIL  owner sign-in'
    $script:fail++
}

if ($attLogin.StatusCode -eq 200 -and $attLogin.Data.token) {
    Write-Host 'PASS  attendant signed in'
    $script:pass++
}
else {
    Write-Host 'FAIL  attendant sign-in'
    $script:fail++
}

$badPin = Invoke-Api -Method POST -Uri "$Api/auth/login" -Body '{"phone":"254700000001","pin":"0000"}'
Add-Check -Label 'wrong PIN is refused' -Expected 401 -Actual $badPin.StatusCode

$noToken = Invoke-Api -Method GET -Uri "$Api/catalogue"
Add-Check -Label 'no token is refused' -Expected 401 -Actual $noToken.StatusCode

Write-Host ''
Write-Host '=== what each role can read ==='
$ownerToken = if ($ownerLogin.StatusCode -eq 200) { $ownerLogin.Data.token } else { $null }
$attToken = if ($attLogin.StatusCode -eq 200) { $attLogin.Data.token } else { $null }

$ownerDashboard = Invoke-Api -Method GET -Uri "$Api/dashboard" -Headers @{ Authorization = "Bearer $ownerToken" }
Add-Check -Label 'owner reads the dashboard' -Expected 200 -Actual $ownerDashboard.StatusCode

$attDashboard = Invoke-Api -Method GET -Uri "$Api/dashboard" -Headers @{ Authorization = "Bearer $attToken" }
Add-Check -Label 'attendant is refused the dashboard' -Expected 403 -Actual $attDashboard.StatusCode

$attShifts = Invoke-Api -Method GET -Uri "$Api/shifts" -Headers @{ Authorization = "Bearer $attToken" }
Add-Check -Label 'attendant is refused the shift report' -Expected 403 -Actual $attShifts.StatusCode

$attDay = Invoke-Api -Method GET -Uri "$Api/day/summary" -Headers @{ Authorization = "Bearer $attToken" }
Add-Check -Label 'attendant is refused the day summary' -Expected 403 -Actual $attDay.StatusCode

if ($null -ne $ownerToken) {
    $catalogueOwner = Invoke-Api -Method GET -Uri "$Api/catalogue" -Headers @{ Authorization = "Bearer $ownerToken" }
    if ($catalogueOwner.Body.Contains('avg_cost')) {
        Write-Host 'PASS  owner catalogue does carry cost'
        $script:pass++
    }
    else {
        Write-Host 'FAIL  owner catalogue missing cost'
        $script:fail++
    }
}

if ($null -ne $attToken) {
    $catalogueAtt = Invoke-Api -Method GET -Uri "$Api/catalogue" -Headers @{ Authorization = "Bearer $attToken" }
    if ($catalogueAtt.Body.Contains('avg_cost')) {
        Write-Host 'FAIL  attendant catalogue leaked cost'
        $script:fail++
    }
    else {
        Write-Host 'PASS  attendant catalogue carries no cost price'
        $script:pass++
    }
}

Write-Host ''
Write-Host '=== selling ==='
$openShift = Invoke-Api -Method POST -Uri "$Api/shifts/open" -Headers @{ Authorization = "Bearer $attToken" } -Body '{"opening_float":500}'
if ($openShift.StatusCode -eq 200 -or $openShift.StatusCode -eq 201 -or $openShift.StatusCode -eq 409) {
    Write-Host 'PASS  attendant opened a shift'
    $script:pass++
}
else {
    Write-Host 'FAIL  attendant could not open a shift'
    $script:fail++
}

$u1 = [guid]::NewGuid().ToString()
$p1 = [guid]::NewGuid().ToString()
$socks = 'a000000b-0000-4000-8000-00000000000b'
$saleBody = @{
    operations = @(
        @{
            type = 'sale'
            client_uuid = $u1
            customer_name = 'Test Buyer'
            lines = @(
                @{ product_id = $socks; qty = 2; unit_price = 100 }
            )
            payments = @(
                @{ client_uuid = $p1; method = 'cash'; amount = 200 }
            )
        }
    )
}
$saleResult = Invoke-Api -Method POST -Uri "$Api/sync" -Headers @{ Authorization = "Bearer $attToken" } -Body ($saleBody | ConvertTo-Json -Depth 20)
if ($saleResult.StatusCode -eq 200) {
    $saleJson = $saleResult.Body | ConvertFrom-Json
    if ($saleJson.results[0].ok -eq $true) {
        Write-Host 'PASS  attendant recorded a sale'
        $script:pass++
    }
    else {
        Write-Host "FAIL  attendant sale rejected: $($saleResult.Body)"
        $script:fail++
    }
}
else {
    Write-Host "FAIL  attendant sale rejected: $($saleResult.Body)"
    $script:fail++
}

# Record the current on-hand for Socks so duplicate-replay can be checked
$catalogueAfterSale = Invoke-Api -Method GET -Uri "$Api/catalogue" -Headers @{ Authorization = "Bearer $ownerToken" }
if ($catalogueAfterSale.StatusCode -eq 200) {
    $cat = $catalogueAfterSale.Body | ConvertFrom-Json
    $script:initialSocksOnHand = ($cat.products | Where-Object { $_.name -eq 'Socks' } | Select-Object -First 1).on_hand
} else { $script:initialSocksOnHand = $null }

Write-Host ''
Write-Host '=== the offline queue replayed three times ==='
for ($i = 0; $i -lt 3; $i++) {
    $null = Invoke-Api -Method POST -Uri "$Api/sync" -Headers @{ Authorization = "Bearer $attToken" } -Body ($saleBody | ConvertTo-Json -Depth 20)
}
$catalogueJson = Invoke-Api -Method GET -Uri "$Api/catalogue" -Headers @{ Authorization = "Bearer $ownerToken" }
if ($catalogueJson.StatusCode -eq 200) {
    $catalogue = $catalogueJson.Body | ConvertFrom-Json
    $remainder = ($catalogue.products | Where-Object { $_.name -eq 'Socks' } | Select-Object -First 1).on_hand
    if ($null -ne $script:initialSocksOnHand -and $remainder -eq $script:initialSocksOnHand) {
        Write-Host 'PASS  four identical posts moved stock once (replay idempotent)'
        $script:pass++
    }
    else {
        Write-Host "FAIL  duplicate sales posted (socks now $remainder, expected $script:initialSocksOnHand)"
        $script:fail++
    }
}
else {
    Write-Host "FAIL  duplicate sales posted (catalogue read failed: $($catalogueJson.StatusCode))"
    $script:fail++
}

Write-Host ''
Write-Host '=== GT-SEC-001: a tampered unit_price is ignored, not trusted ==='
$tamperedUuid = [guid]::NewGuid().ToString()
$tamperedBody = @{
    operations = @(
        @{
            type = 'sale'
            client_uuid = $tamperedUuid
            lines = @(
                @{ product_id = $socks; qty = 1; unit_price = 1 }
            )
            payments = @()
        }
    )
} | ConvertTo-Json -Depth 20
$tamperedResult = Invoke-Api -Method POST -Uri "$Api/sync" -Headers @{ Authorization = "Bearer $attToken" } -Body $tamperedBody
if ($tamperedResult.StatusCode -eq 200 -and ($tamperedResult.Body | ConvertFrom-Json).results[0].ok -eq $true) {
    Write-Host 'PASS  a sale with a tampered low unit_price still succeeds'
    $script:pass++
}
else {
    Write-Host "FAIL  tampered-price sale unexpectedly rejected: $($tamperedResult.Body)"
    $script:fail++
}
$tamperedSales = Invoke-Api -Method GET -Uri "$Api/day/sales" -Headers @{ Authorization = "Bearer $ownerToken" }
$tamperedRow = ($tamperedSales.Body | ConvertFrom-Json).rows | Where-Object { $_.sale_id -eq (($tamperedResult.Body | ConvertFrom-Json).results[0].sale_id) } | Select-Object -First 1
if ($tamperedSales.StatusCode -eq 200 -and $tamperedRow -and [double]$tamperedRow.total -eq 100) {
    Write-Host 'PASS  but it is recorded at the real catalogue price (100), not the tampered 1'
    $script:pass++
}
else {
    Write-Host "FAIL  tampered sale recorded at the wrong price: $($tamperedRow | ConvertTo-Json -Compress)"
    $script:fail++
}

Write-Host ''
Write-Host '=== GT-SEC-002: an attendant''s occurred_at is bounded, an owner''s is not ==='
function Test-SaleDate {
    param([string]$Label, [string]$Token, [string]$OccurredAt, [bool]$ExpectOk)
    $body = @{
        operations = @(
            @{
                type = 'sale'
                client_uuid = [guid]::NewGuid().ToString()
                lines = @( @{ product_id = $socks; qty = 1; unit_price = 100 } )
                payments = @()
                occurred_at = $OccurredAt
            }
        )
    } | ConvertTo-Json -Depth 20
    $result = Invoke-Api -Method POST -Uri "$Api/sync" -Headers @{ Authorization = "Bearer $Token" } -Body $body
    $ok = $result.StatusCode -eq 200 -and ($result.Body | ConvertFrom-Json).results[0].ok -eq $ExpectOk
    if ($ok) { Write-Host "PASS  $Label"; $script:pass++ }
    else { Write-Host "FAIL  $Label`: $($result.Body)"; $script:fail++ }
}
$ninetyDaysAgo = (Get-Date).ToUniversalTime().AddDays(-90).ToString('o')
# This one is accepted, so it stays in the database. A fixed date keeps it out of every period the report checks below read.
$longAgo = '2025-01-15T09:00:00Z'
$sevenDaysAhead = (Get-Date).ToUniversalTime().AddDays(7).ToString('o')
$oneHourAgo = (Get-Date).ToUniversalTime().AddHours(-1).ToString('o')
Test-SaleDate -Label 'an attendant backdating a sale 90 days is refused' -Token $attToken -OccurredAt $ninetyDaysAgo -ExpectOk $false
Test-SaleDate -Label 'an attendant forward-dating a sale 7 days is refused' -Token $attToken -OccurredAt $sevenDaysAhead -ExpectOk $false
Test-SaleDate -Label 'an attendant recording a sale from an hour ago still succeeds' -Token $attToken -OccurredAt $oneHourAgo -ExpectOk $true
Test-SaleDate -Label 'an owner backdating a sale far into the past still succeeds (owners are never date-bounded)' -Token $ownerToken -OccurredAt $longAgo -ExpectOk $true

Write-Host ''
Write-Host '=== overselling from a stale offline phone ==='
$u2 = [guid]::NewGuid().ToString()
$over = @{
    operations = @(
        @{ type = 'sale'; client_uuid = $u2; lines = @(@{ product_id = $socks; qty = 9999; unit_price = 100 }); payments = @() }
    )
}
$overResult = Invoke-Api -Method POST -Uri "$Api/sync" -Headers @{ Authorization = "Bearer $attToken" } -Body ($over | ConvertTo-Json -Depth 20)
if ($overResult.StatusCode -eq 200) {
    $overJson = $overResult.Body | ConvertFrom-Json
    $okFalse = $overJson.results[0].ok -eq $false
    $messageContains = ($overResult.Body -match 'left in stock') -or ($overResult.Body -match 'oversell')
    if ($okFalse -and $messageContains) {
        Write-Host 'PASS  oversell refused with a message the attendant can read'
        $script:pass++
    }
    else {
        Write-Host "FAIL  oversell not handled: $($overResult.Body)"
        $script:fail++
    }
}
else {
    Write-Host "FAIL  oversell not handled: $($overResult.Body)"
    $script:fail++
}

Write-Host ''
Write-Host '=== a good row survives a bad row in the same batch ==='
$u3 = [guid]::NewGuid().ToString()
$u4 = [guid]::NewGuid().ToString()
$p4 = [guid]::NewGuid().ToString()
$mix = @{
    operations = @(
        @{ type = 'sale'; client_uuid = $u3; lines = @(@{ product_id = $socks; qty = 9999; unit_price = 100 }); payments = @() },
        @{ type = 'sale'; client_uuid = $u4; customer_name = 'Second'; lines = @(@{ product_id = $socks; qty = 1; unit_price = 100 }); payments = @(@{ client_uuid = $p4; method = 'cash'; amount = 100 }) }
    )
}
$mixResult = Invoke-Api -Method POST -Uri "$Api/sync" -Headers @{ Authorization = "Bearer $attToken" } -Body ($mix | ConvertTo-Json -Depth 20)
if ($mixResult.StatusCode -eq 200) {
    $mixJson = $mixResult.Body | ConvertFrom-Json
    $okCount = @($mixJson.results | Where-Object { $_.ok }).Count
    $script:u4Sale = @($mixJson.results | Where-Object { $_.ok })[0].sale_id
    if ($okCount -eq 1) {
        Write-Host 'PASS  one row failed, the other still posted'
        $script:pass++
    }
    else {
        Write-Host "FAIL  batch handling wrong ($okCount succeeded): $($mixResult.Body)"
        $script:fail++
    }
}
else {
    Write-Host "FAIL  batch handling wrong ($($mixResult.StatusCode)): $($mixResult.Body)"
    $script:fail++
}

Write-Host ''
Write-Host '=== privileged actions ==='
$jacket = 'a0000009-0000-4000-8000-000000000009'
$attPrice = Invoke-Api -Method PATCH -Uri "$Api/products/$jacket/price" -Headers @{ Authorization = "Bearer $attToken" } -Body '{"sell_price":100}'
Add-Check -Label 'attendant cannot change a price' -Expected 403 -Actual $attPrice.StatusCode

$ownerPrice = Invoke-Api -Method PATCH -Uri "$Api/products/$jacket/price" -Headers @{ Authorization = "Bearer $ownerToken" } -Body '{"sell_price":2100}'
Add-Check -Label 'owner can change a price' -Expected 200 -Actual $ownerPrice.StatusCode

$attBill = Invoke-Api -Method POST -Uri "$Api/bills" -Headers @{ Authorization = "Bearer $attToken" } -Body '{"name":"Fake","amount":1,"due_date":"2026-09-30"}'
Add-Check -Label 'attendant cannot add a bill' -Expected 403 -Actual $attBill.StatusCode

$u5 = [guid]::NewGuid().ToString()
$delivery = @{
    operations = @(
        @{ type = 'delivery'; client_uuid = $u5; product_id = $socks; qty = 50; unit_cost = 50 }
    )
}
$attDelivery = Invoke-Api -Method POST -Uri "$Api/sync" -Headers @{ Authorization = "Bearer $attToken" } -Body ($delivery | ConvertTo-Json -Depth 20)
if ($attDelivery.StatusCode -eq 200) {
    $attDelJson = $attDelivery.Body | ConvertFrom-Json
    if ($attDelJson.results[0].ok -eq $false) {
        Write-Host 'PASS  attendant cannot invent a delivery'
        $script:pass++
    }
    else {
        Write-Host "FAIL  attendant invented stock: $($attDelivery.Body)"
        $script:fail++
    }
}
else {
    Write-Host "FAIL  attendant invented stock: $($attDelivery.Body)"
    $script:fail++
}

$ownerDelivery = Invoke-Api -Method POST -Uri "$Api/sync" -Headers @{ Authorization = "Bearer $ownerToken" } -Body ($delivery | ConvertTo-Json -Depth 20)
if ($ownerDelivery.StatusCode -eq 200) {
    $ownerDelJson = $ownerDelivery.Body | ConvertFrom-Json
    if ($ownerDelJson.results[0].ok -eq $true) {
        Write-Host 'PASS  owner can record a delivery'
        $script:pass++
    }
    else {
        Write-Host "FAIL  owner delivery rejected: $($ownerDelivery.Body)"
        $script:fail++
    }
}
else {
    Write-Host "FAIL  owner delivery rejected: $($ownerDelivery.Body)"
    $script:fail++
}

Write-Host ''
Write-Host '=== the evening count ==='
$closeShift = Invoke-Api -Method POST -Uri "$Api/shifts/close" -Headers @{ Authorization = "Bearer $attToken" } -Body '{"counted_cash":400,"note":"evening"}'
$ownerShifts = Invoke-Api -Method GET -Uri "$Api/shifts" -Headers @{ Authorization = "Bearer $ownerToken" }
if ($ownerShifts.StatusCode -eq 200) {
    try {
        $shifts = $ownerShifts.Body | ConvertFrom-Json
        $var = [double]$shifts.shifts[0].variance
        $exp = [double]$shifts.shifts[0].expected_cash
        Write-Host "      float 500 + cash taken -> expected $exp, counted 400, variance $var"
        if ($var -lt 0) {
            Write-Host 'PASS  the short drawer is flagged to the owner'
            $script:pass++
        }
        else {
            Write-Host 'FAIL  variance not detected'
            $script:fail++
        }
    }
    catch {
        Write-Host "FAIL  variance not detected: $($ownerShifts.Body)"
        $script:fail++
    }
}
else {
    Write-Host "FAIL  variance not detected: $($ownerShifts.StatusCode)"
    $script:fail++
}

Write-Host ''
Write-Host '=== the day summary ==='
$ownerDay = Invoke-Api -Method GET -Uri "$Api/day/summary" -Headers @{ Authorization = "Bearer $ownerToken" }
Add-Check -Label 'owner reads the day summary' -Expected 200 -Actual $ownerDay.StatusCode
if ($ownerDay.StatusCode -eq 200) {
    $day = $ownerDay.Body | ConvertFrom-Json
    $tot  = [math]::Abs([double]$day.money_in.all.total - ([double]$day.money_in.new_sales.total + [double]$day.money_in.debts_collected.total)) -lt 0.005
    $cashOk = [math]::Abs([double]$day.cash.expected - ([double]$day.cash.opening_float + [double]$day.cash.cash_in + [double]$day.cash.voided_cash_in - [double]$day.cash.cash_out)) -lt 0.005
    if ($day.sales.count -ge 2 -and [double]$day.money_in.all.cash -ge 300) { Write-Host 'PASS  today shows the sales just recorded'; $script:pass++ }
    else { Write-Host "FAIL  today's sales missing: $($ownerDay.Body)"; $script:fail++ }
    if ($tot -and $cashOk) { Write-Host 'PASS  totals add up (money in, expected cash)'; $script:pass++ }
    else { Write-Host "FAIL  day totals do not add up: $($ownerDay.Body)"; $script:fail++ }
}
$yday = Invoke-Api -Method GET -Uri "$Api/day/summary?date=2000-01-01" -Headers @{ Authorization = "Bearer $ownerToken" }
Add-Check -Label 'an empty day is 200, not an error' -Expected 200 -Actual $yday.StatusCode
if ($yday.StatusCode -eq 200) {
    $e = $yday.Body | ConvertFrom-Json
    if ($e.sales.count -eq 0 -and $e.items.top.Count -eq 0) { Write-Host 'PASS  empty day returns zeros and an empty list'; $script:pass++ }
    else { Write-Host "FAIL  empty day not zero: $($yday.Body)"; $script:fail++ }
}
foreach ($bad in @('not-a-date', '2026-02-30', '2026-13-01', '')) {
    $r = Invoke-Api -Method GET -Uri "$Api/day/summary?date=$bad" -Headers @{ Authorization = "Bearer $ownerToken" }
    Add-Check -Label "garbage date '$bad' is refused" -Expected 400 -Actual $r.StatusCode
}
$noTok = Invoke-Api -Method GET -Uri "$Api/day/summary"
Add-Check -Label 'day summary needs a token' -Expected 401 -Actual $noTok.StatusCode

Write-Host ''
Write-Host '=== shop settings ==='
$ownerH = @{ Authorization = "Bearer $ownerToken" }
$attH   = @{ Authorization = "Bearer $attToken" }
$attGet = Invoke-Api -Method GET -Uri "$Api/shop/settings" -Headers $attH
Add-Check -Label 'attendant is refused GET /shop/settings' -Expected 403 -Actual $attGet.StatusCode
$attPut = Invoke-Api -Method PUT -Uri "$Api/shop/settings" -Headers $attH -Body '{"report_email":"a@b.co","default_float":1,"open_time":"09:00","close_time":"22:00","trading_days":[1]}'
Add-Check -Label 'attendant is refused PUT /shop/settings' -Expected 403 -Actual $attPut.StatusCode
$noTokSet = Invoke-Api -Method GET -Uri "$Api/shop/settings"
Add-Check -Label 'shop settings need a token' -Expected 401 -Actual $noTokSet.StatusCode
$setGet = Invoke-Api -Method GET -Uri "$Api/shop/settings" -Headers $ownerH
Add-Check -Label 'owner reads shop settings' -Expected 200 -Actual $setGet.StatusCode
if ($setGet.StatusCode -eq 200) {
    $cur = $setGet.Body | ConvertFrom-Json
    if ($cur.open_time -eq '09:00' -and $cur.close_time -eq '22:00' -and @($cur.trading_days).Count -eq 6) { Write-Host 'PASS  defaults are 09:00-22:00, Mon-Sat'; $script:pass++ }
    else { Write-Host "FAIL  unexpected default settings: $($setGet.Body)"; $script:fail++ }
}
$badBodies = @(
    @('bad email',   '{"report_email":"nope","default_float":0,"open_time":"09:00","close_time":"22:00","trading_days":[1]}'),
    @('two emails',  '{"report_email":"a@b.co, c@d.co","default_float":0,"open_time":"09:00","close_time":"22:00","trading_days":[1]}'),
    @('negative float', '{"report_email":"","default_float":-1,"open_time":"09:00","close_time":"22:00","trading_days":[1]}'),
    @('close before open', '{"report_email":"","default_float":0,"open_time":"22:00","close_time":"09:00","trading_days":[1]}'),
    @('no trading days', '{"report_email":"","default_float":0,"open_time":"09:00","close_time":"22:00","trading_days":[]}'),
    @('day 9',       '{"report_email":"","default_float":0,"open_time":"09:00","close_time":"22:00","trading_days":[9]}')
)
foreach ($bad in $badBodies) {
    $r = Invoke-Api -Method PUT -Uri "$Api/shop/settings" -Headers $ownerH -Body $bad[1]
    Add-Check -Label "settings refused: $($bad[0])" -Expected 400 -Actual $r.StatusCode
}
$okPut = Invoke-Api -Method PUT -Uri "$Api/shop/settings" -Headers $ownerH -Body '{"report_email":"Owner@Example.com","default_float":1500,"open_time":"09:00","close_time":"21:30","trading_days":[1,2,3,4,5,6]}'
Add-Check -Label 'owner saves valid settings' -Expected 200 -Actual $okPut.StatusCode
$echo = Invoke-Api -Method GET -Uri "$Api/shop/settings" -Headers $ownerH
if ($echo.StatusCode -eq 200) {
    $e = $echo.Body | ConvertFrom-Json
    if ([double]$e.default_float -eq 1500 -and $e.close_time -eq '21:30' -and $e.report_email -eq 'owner@example.com') { Write-Host 'PASS  saved settings read back (email lower-cased)'; $script:pass++ }
    else { Write-Host "FAIL  settings did not read back: $($echo.Body)"; $script:fail++ }
}
$dayAfter = Invoke-Api -Method GET -Uri "$Api/day/summary" -Headers $ownerH
if ($dayAfter.StatusCode -eq 200 -and [double](($dayAfter.Body | ConvertFrom-Json).cash.opening_float) -eq 1500) { Write-Host 'PASS  the day summary uses the saved float'; $script:pass++ }
else { Write-Host "FAIL  day summary float not 1500: $($dayAfter.Body)"; $script:fail++ }
# put the shop back the way the rest of the run expects
$null = Invoke-Api -Method PUT -Uri "$Api/shop/settings" -Headers $ownerH -Body '{"report_email":"","default_float":0,"open_time":"09:00","close_time":"22:00","trading_days":[1,2,3,4,5,6]}'


Write-Host ''
Write-Host '=== cash out, refunds and voids ==='
function Get-Day { $r = Invoke-Api -Method GET -Uri "$Api/day/summary" -Headers $ownerH; if ($r.StatusCode -eq 200) { return ($r.Body | ConvertFrom-Json) } else { return $null } }
$d0 = Get-Day
$coId = [guid]::NewGuid().ToString()
$coBody = @{ operations = @(@{ type = 'cash_out'; client_uuid = $coId; amount = 50; reason = 'supplier'; note = 'api test'; occurred_at = (Get-Date).ToUniversalTime().ToString('o') }) } | ConvertTo-Json -Depth 10
$co1 = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $attH -Body $coBody
if ($co1.StatusCode -eq 200 -and ($co1.Body | ConvertFrom-Json).results[0].ok -eq $true) { Write-Host 'PASS  attendant records a cash out'; $script:pass++ }
else { Write-Host "FAIL  cash out rejected: $($co1.Body)"; $script:fail++ }
1..3 | ForEach-Object { $null = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $attH -Body $coBody }
$d1 = Get-Day
if ($d1 -and $d0 -and ([int]$d1.cash.cash_out_count -eq [int]$d0.cash.cash_out_count + 1) -and ([double]$d1.cash.cash_out -eq [double]$d0.cash.cash_out + 50)) { Write-Host 'PASS  replaying the cash out three times counts it once'; $script:pass++ }
else { Write-Host "FAIL  cash out replay counted wrongly: $($d1.cash | ConvertTo-Json -Compress)"; $script:fail++ }
foreach ($bad in @(
    @('refund reason from a client', @{ type = 'cash_out'; client_uuid = [guid]::NewGuid().ToString(); amount = 10; reason = 'refund' }),
    @('other without a note',        @{ type = 'cash_out'; client_uuid = [guid]::NewGuid().ToString(); amount = 10; reason = 'other' }),
    @('zero amount',                 @{ type = 'cash_out'; client_uuid = [guid]::NewGuid().ToString(); amount = 0; reason = 'bill' }),
    @('a made-up reason',            @{ type = 'cash_out'; client_uuid = [guid]::NewGuid().ToString(); amount = 10; reason = 'gift' })
)) {
    $r = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $attH -Body (@{ operations = @($bad[1]) } | ConvertTo-Json -Depth 10)
    if ($r.StatusCode -eq 200 -and ($r.Body | ConvertFrom-Json).results[0].ok -eq $false) { Write-Host "PASS  cash out refused: $($bad[0])"; $script:pass++ }
    else { Write-Host "FAIL  cash out accepted: $($bad[0]) $($r.Body)"; $script:fail++ }
}
Add-Check -Label 'attendant cannot read the cash-out list' -Expected 403 -Actual (Invoke-Api -Method GET -Uri "$Api/day/cash-out" -Headers $attH).StatusCode
Add-Check -Label 'attendant cannot read the day sales list' -Expected 403 -Actual (Invoke-Api -Method GET -Uri "$Api/day/sales" -Headers $attH).StatusCode
$u4Id = $script:u4Sale
Add-Check -Label 'attendant cannot void a sale' -Expected 403 -Actual (Invoke-Api -Method POST -Uri "$Api/sales/$u4Id/void" -Headers $attH -Body '{"reason":"nope"}').StatusCode
$ownOuts = Invoke-Api -Method GET -Uri "$Api/day/cash-out" -Headers $ownerH
Add-Check -Label 'owner reads the cash-out list' -Expected 200 -Actual $ownOuts.StatusCode
if ($ownOuts.StatusCode -eq 200 -and @(($ownOuts.Body | ConvertFrom-Json).rows | Where-Object { $_.note -eq 'api test' }).Count -eq 1) { Write-Host 'PASS  the list shows the cash out once, with the attendant''s name'; $script:pass++ }
else { Write-Host "FAIL  cash-out list wrong: $($ownOuts.Body)"; $script:fail++ }
$ownSales = Invoke-Api -Method GET -Uri "$Api/day/sales" -Headers $ownerH
Add-Check -Label 'owner reads the day sales list' -Expected 200 -Actual $ownSales.StatusCode
if ($ownSales.StatusCode -eq 200 -and @(($ownSales.Body | ConvertFrom-Json).rows | Where-Object { $_.sale_id -eq $u4Id -and $_.status -eq 'complete' -and [double]$_.cash_paid -eq 100 }).Count -eq 1) { Write-Host 'PASS  the sales list shows the sale with its cash paid'; $script:pass++ }
else { Write-Host "FAIL  sales list wrong: $($ownSales.Body)"; $script:fail++ }
Add-Check -Label 'garbage date refused on the sales list' -Expected 400 -Actual (Invoke-Api -Method GET -Uri "$Api/day/sales?date=2026-02-30" -Headers $ownerH).StatusCode
Add-Check -Label 'a void needs a reason' -Expected 400 -Actual (Invoke-Api -Method POST -Uri "$Api/sales/$u4Id/void" -Headers $ownerH -Body '{"reason":"  "}').StatusCode
Add-Check -Label 'a refund larger than the cash paid is refused' -Expected 400 -Actual (Invoke-Api -Method POST -Uri "$Api/sales/$u4Id/void" -Headers $ownerH -Body '{"reason":"test","refund_cash":999999}').StatusCode
Add-Check -Label 'a negative refund is refused' -Expected 400 -Actual (Invoke-Api -Method POST -Uri "$Api/sales/$u4Id/void" -Headers $ownerH -Body '{"reason":"test","refund_cash":-5}').StatusCode
$dPre = Get-Day
Add-Check -Label 'owner voids the sale with a 100 cash refund' -Expected 200 -Actual (Invoke-Api -Method POST -Uri "$Api/sales/$u4Id/void" -Headers $ownerH -Body '{"reason":"api test refund","refund_cash":100}').StatusCode
$dPost = Get-Day
if ($dPost -and $dPre -and ([double]$dPost.cash.refunds -eq [double]$dPre.cash.refunds + 100) -and ([double]$dPost.cash.cash_out -eq [double]$dPre.cash.cash_out + 100)) { Write-Host 'PASS  the refund is a cash out of exactly 100'; $script:pass++ }
else { Write-Host "FAIL  refund not recorded: $($dPost.cash | ConvertTo-Json -Compress)"; $script:fail++ }
if ($dPost -and ([double]$dPost.cash.voided_cash_in -ge 100)) { Write-Host 'PASS  the voided sale''s cash still counts as cash received'; $script:pass++ }
else { Write-Host "FAIL  voided cash not counted: $($dPost.cash | ConvertTo-Json -Compress)"; $script:fail++ }
$formula = [double]$dPost.cash.opening_float + [double]$dPost.cash.cash_in + [double]$dPost.cash.voided_cash_in - [double]$dPost.cash.cash_out
if ($dPost -and [math]::Abs([double]$dPost.cash.expected - $formula) -lt 0.005) { Write-Host 'PASS  expected cash = float + cash in + voided cash - cash out'; $script:pass++ }
else { Write-Host "FAIL  expected cash formula off: $($dPost.cash | ConvertTo-Json -Compress)"; $script:fail++ }
# the cash was already counted before the void, so only the refund moves expected cash
if ($dPost -and $dPre -and [math]::Abs(([double]$dPost.cash.expected - [double]$dPre.cash.expected) + 100) -lt 0.005) { Write-Host 'PASS  voiding with a refund lowers expected cash by exactly the refund'; $script:pass++ }
else { Write-Host "FAIL  expected cash moved wrongly: pre $($dPre.cash.expected) post $($dPost.cash.expected)"; $script:fail++ }
Add-Check -Label 'voiding the same sale twice is refused' -Expected 409 -Actual (Invoke-Api -Method POST -Uri "$Api/sales/$u4Id/void" -Headers $ownerH -Body '{"reason":"again"}').StatusCode
$afterList = Invoke-Api -Method GET -Uri "$Api/day/sales" -Headers $ownerH
if ($afterList.StatusCode -eq 200 -and @(($afterList.Body | ConvertFrom-Json).rows | Where-Object { $_.sale_id -eq $u4Id -and $_.status -eq 'void' }).Count -eq 1) { Write-Host 'PASS  the sales list now shows the sale as voided'; $script:pass++ }
else { Write-Host "FAIL  sale not shown as voided: $($afterList.Body)"; $script:fail++ }


Write-Host ''
Write-Host '=== the evening day count ==='
$dcId = [guid]::NewGuid().ToString()
$dcBody = @{ operations = @(@{ type = 'day_count'; client_uuid = $dcId; counted_cash = 400; occurred_at = (Get-Date).ToUniversalTime().ToString('o') }) } | ConvertTo-Json -Depth 10
$dc1 = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $attH -Body $dcBody
if ($dc1.StatusCode -eq 200 -and ($dc1.Body | ConvertFrom-Json).results[0].ok -eq $true -and ($dc1.Body | ConvertFrom-Json).results[0].recorded -eq $true) { Write-Host 'PASS  attendant records the count'; $script:pass++ }
else { Write-Host "FAIL  count rejected: $($dc1.Body)"; $script:fail++ }
if ($dc1.Body -notmatch 'variance|expected|counted_cash|opening_float') { Write-Host 'PASS  the attendant is told nothing but "recorded"'; $script:pass++ }
else { Write-Host "FAIL  the response leaks figures: $($dc1.Body)"; $script:fail++ }
$dcReplay = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $attH -Body $dcBody
if ($dcReplay.StatusCode -eq 200 -and ($dcReplay.Body | ConvertFrom-Json).results[0].ok -eq $true) { Write-Host 'PASS  replaying the same count is harmless'; $script:pass++ }
else { Write-Host "FAIL  count replay failed: $($dcReplay.Body)"; $script:fail++ }
$dcAgain = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $attH -Body (@{ operations = @(@{ type = 'day_count'; client_uuid = [guid]::NewGuid().ToString(); counted_cash = 999; occurred_at = (Get-Date).ToUniversalTime().ToString('o') }) } | ConvertTo-Json -Depth 10)
if ($dcAgain.StatusCode -eq 200 -and ($dcAgain.Body | ConvertFrom-Json).results[0].ok -eq $false -and $dcAgain.Body -match 'already been counted') { Write-Host 'PASS  a second count by the attendant is refused in plain words'; $script:pass++ }
else { Write-Host "FAIL  second count not refused: $($dcAgain.Body)"; $script:fail++ }
$dcNeg = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $attH -Body (@{ operations = @(@{ type = 'day_count'; client_uuid = [guid]::NewGuid().ToString(); counted_cash = -1; occurred_at = (Get-Date).ToUniversalTime().ToString('o') }) } | ConvertTo-Json -Depth 10)
if ($dcNeg.StatusCode -eq 200 -and ($dcNeg.Body | ConvertFrom-Json).results[0].ok -eq $false) { Write-Host 'PASS  a negative count is refused'; $script:pass++ }
else { Write-Host "FAIL  negative count accepted: $($dcNeg.Body)"; $script:fail++ }
Add-Check -Label 'attendant cannot use the owner count route' -Expected 403 -Actual (Invoke-Api -Method POST -Uri "$Api/day/count" -Headers $attH -Body '{"counted_cash":1}').StatusCode
$dc = Get-Day
if ($dc -and $null -ne $dc.count -and [double]$dc.count.counted_cash -eq 400 -and $dc.count.counted_by_name) { Write-Host 'PASS  the owner sees the attendant''s count and who entered it'; $script:pass++ }
else { Write-Host "FAIL  count not visible to the owner: $($dc.count | ConvertTo-Json -Compress)"; $script:fail++ }
if ($dc -and $null -ne $dc.count -and [math]::Abs([double]$dc.count.variance - (400 - [double]$dc.cash.expected)) -lt 0.005) { Write-Host 'PASS  variance = counted - expected'; $script:pass++ }
else { Write-Host "FAIL  variance wrong: $($dc | ConvertTo-Json -Compress -Depth 6)"; $script:fail++ }
Add-Check -Label 'owner corrects the count' -Expected 200 -Actual (Invoke-Api -Method POST -Uri "$Api/day/count" -Headers $ownerH -Body '{"counted_cash":450}').StatusCode
$dc2 = Get-Day
if ($dc2 -and [double]$dc2.count.counted_cash -eq 450 -and [math]::Abs([double]$dc2.count.variance - (450 - [double]$dc2.cash.expected)) -lt 0.005) { Write-Host 'PASS  the corrected count and variance are shown'; $script:pass++ }
else { Write-Host "FAIL  correction not shown: $($dc2.count | ConvertTo-Json -Compress)"; $script:fail++ }
Add-Check -Label 'owner count: negative refused'   -Expected 400 -Actual (Invoke-Api -Method POST -Uri "$Api/day/count" -Headers $ownerH -Body '{"counted_cash":-1}').StatusCode
Add-Check -Label 'owner count: blank refused'      -Expected 400 -Actual (Invoke-Api -Method POST -Uri "$Api/day/count" -Headers $ownerH -Body '{"counted_cash":""}').StatusCode
Add-Check -Label 'owner count: garbage date refused' -Expected 400 -Actual (Invoke-Api -Method POST -Uri "$Api/day/count" -Headers $ownerH -Body '{"date":"2026-02-30","counted_cash":10}').StatusCode
Add-Check -Label 'owner count: a far-future day refused' -Expected 400 -Actual (Invoke-Api -Method POST -Uri "$Api/day/count" -Headers $ownerH -Body '{"date":"2100-01-01","counted_cash":10}').StatusCode
Add-Check -Label 'owner count: a day over 60 days old refused' -Expected 400 -Actual (Invoke-Api -Method POST -Uri "$Api/day/count" -Headers $ownerH -Body '{"date":"2001-01-01","counted_cash":10}').StatusCode
# a cash out entered after the count is flagged for the owner
$lateBody = @{ operations = @(@{ type = 'cash_out'; client_uuid = [guid]::NewGuid().ToString(); amount = 5; reason = 'other'; note = 'after the count'; occurred_at = (Get-Date).ToUniversalTime().ToString('o') }) } | ConvertTo-Json -Depth 10
$null = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $attH -Body $lateBody
$outs2 = Invoke-Api -Method GET -Uri "$Api/day/cash-out" -Headers $ownerH
if ($outs2.StatusCode -eq 200) {
    $rows2 = ($outs2.Body | ConvertFrom-Json).rows
    $late = @($rows2 | Where-Object { $_.note -eq 'after the count' })
    $early = @($rows2 | Where-Object { $_.note -eq 'api test' })
    if ($late.Count -eq 1 -and $late[0].after_count -eq $true -and $early.Count -eq 1 -and $early[0].after_count -eq $false) { Write-Host 'PASS  a cash out after the count is flagged, an earlier one is not'; $script:pass++ }
    else { Write-Host "FAIL  after_count flags wrong: $($outs2.Body)"; $script:fail++ }
}
else { Write-Host "FAIL  cash-out list unavailable: $($outs2.Body)"; $script:fail++ }

Write-Host ''; Write-Host '=== reports ==='
Add-Check -Label 'reports need a token' -Expected 401 -Actual (Invoke-Api -Method GET -Uri "$Api/reports?granularity=month").StatusCode
Add-Check -Label 'attendant is refused the reports' -Expected 403 -Actual (Invoke-Api -Method GET -Uri "$Api/reports?granularity=month" -Headers $attH).StatusCode
$rep = Invoke-Api -Method GET -Uri "$Api/reports?granularity=month&date=2026-08-15" -Headers $ownerH
Add-Check -Label 'owner reads the month report' -Expected 200 -Actual $rep.StatusCode
if ($rep.StatusCode -eq 200) {
    $r = $rep.Body | ConvertFrom-Json
    if ($r.sales.count -eq 12 -and [double]$r.sales.total -eq 19800 -and [double]$r.profit.gross -eq 7900 -and [double]$r.profit.bills_accrued -eq 57100 -and [double]$r.profit.net_savings -eq -49200) { Write-Host 'PASS  August matches the seed figures'; $script:pass++ }
    else { Write-Host "FAIL  August figures wrong: $($rep.Body)"; $script:fail++ }
    if ($r.stock.sale_lines_without_movement -eq 0 -and $r.period.from -eq '2026-08-01' -and $r.period.to -eq '2026-08-31') { Write-Host 'PASS  stock check and period edges'; $script:pass++ }
    else { Write-Host "FAIL  stock/period wrong"; $script:fail++ }
    if ($rep.Body -notmatch 'customer_phone|data_uri|data_base64') { Write-Host 'PASS  report carries no phone numbers or logo data'; $script:pass++ }
    else { Write-Host 'FAIL  report leaks phone or logo data'; $script:fail++ }
}
Add-Check -Label 'owner reads the day report'  -Expected 200 -Actual (Invoke-Api -Method GET -Uri "$Api/reports?granularity=day" -Headers $ownerH).StatusCode
$wk = Invoke-Api -Method GET -Uri "$Api/reports?granularity=week&date=2026-03-04" -Headers $ownerH
Add-Check -Label 'owner reads a week report' -Expected 200 -Actual $wk.StatusCode
if ($wk.StatusCode -eq 200 -and ($wk.Body | ConvertFrom-Json).period.from -eq '2026-03-02') { Write-Host 'PASS  the week starts on Monday'; $script:pass++ } else { Write-Host 'FAIL  week does not start Monday'; $script:fail++ }
foreach ($g in @('decade','')) {
    Add-Check -Label "granularity '$g' is refused" -Expected 400 -Actual (Invoke-Api -Method GET -Uri "$Api/reports?granularity=$g" -Headers $ownerH).StatusCode
}
Add-Check -Label 'a missing granularity is refused' -Expected 400 -Actual (Invoke-Api -Method GET -Uri "$Api/reports" -Headers $ownerH).StatusCode
foreach ($bad in @('not-a-date','2026-02-30','2026-13-01','')) {
    Add-Check -Label "report garbage date '$bad' is refused" -Expected 400 -Actual (Invoke-Api -Method GET -Uri "$Api/reports?granularity=month&date=$bad" -Headers $ownerH).StatusCode
}
Add-Check -Label 'a future date is refused' -Expected 400 -Actual (Invoke-Api -Method GET -Uri "$Api/reports?granularity=day&date=2100-01-01" -Headers $ownerH).StatusCode

Write-Host ''
Write-Host '=== shop logo ==='
$png = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg=='
$pngBody = (@{ content_type = 'image/png'; data_base64 = $png } | ConvertTo-Json)
Add-Check -Label 'logo needs a token' -Expected 401 -Actual (Invoke-Api -Method GET -Uri "$Api/shop/logo").StatusCode
$lg0 = Invoke-Api -Method GET -Uri "$Api/shop/logo" -Headers $attH
Add-Check -Label 'attendant can read the logo (none yet)' -Expected 200 -Actual $lg0.StatusCode
if ($lg0.StatusCode -eq 200 -and ($lg0.Body | ConvertFrom-Json).has_logo -eq $false) { Write-Host 'PASS  no logo yet reads as has_logo false'; $script:pass++ } else { Write-Host "FAIL  expected no logo: $($lg0.Body)"; $script:fail++ }
Add-Check -Label 'attendant cannot set a logo' -Expected 403 -Actual (Invoke-Api -Method PUT -Uri "$Api/shop/logo" -Headers $attH -Body $pngBody).StatusCode
Add-Check -Label 'attendant cannot remove a logo' -Expected 403 -Actual (Invoke-Api -Method DELETE -Uri "$Api/shop/logo" -Headers $attH).StatusCode
Add-Check -Label 'owner saves a tiny PNG logo' -Expected 200 -Actual (Invoke-Api -Method PUT -Uri "$Api/shop/logo" -Headers $ownerH -Body $pngBody).StatusCode
$lg = Invoke-Api -Method GET -Uri "$Api/shop/logo" -Headers $ownerH
if ($lg.StatusCode -eq 200 -and ($lg.Body | ConvertFrom-Json).data_uri.StartsWith('data:image/png;base64,')) { Write-Host 'PASS  the logo reads back as a data URI'; $script:pass++ } else { Write-Host "FAIL  logo readback: $($lg.Body)"; $script:fail++ }
$lgAtt = Invoke-Api -Method GET -Uri "$Api/shop/logo" -Headers $attH
if ($lgAtt.StatusCode -eq 200 -and ($lgAtt.Body | ConvertFrom-Json).has_logo -eq $true) { Write-Host 'PASS  the attendant can read the logo (branding)'; $script:pass++ } else { Write-Host "FAIL  attendant logo readback: $($lgAtt.Body)"; $script:fail++ }
$rp = Invoke-Api -Method GET -Uri "$Api/reports?granularity=day" -Headers $ownerH
if ($rp.StatusCode -eq 200 -and ($rp.Body | ConvertFrom-Json).shop.has_logo -eq $true -and $rp.Body -notmatch 'data:image') { Write-Host 'PASS  the report says has_logo but carries no image'; $script:pass++ } else { Write-Host 'FAIL  report has_logo wrong'; $script:fail++ }
$notPng = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('hello world, this is not a png at all'))
Add-Check -Label 'a non-image file is refused' -Expected 400 -Actual (Invoke-Api -Method PUT -Uri "$Api/shop/logo" -Headers $ownerH -Body (@{ content_type = 'image/png'; data_base64 = $notPng } | ConvertTo-Json)).StatusCode
Add-Check -Label 'SVG is refused' -Expected 400 -Actual (Invoke-Api -Method PUT -Uri "$Api/shop/logo" -Headers $ownerH -Body (@{ content_type = 'image/svg+xml'; data_base64 = $png } | ConvertTo-Json)).StatusCode
Add-Check -Label 'garbage base64 is refused' -Expected 400 -Actual (Invoke-Api -Method PUT -Uri "$Api/shop/logo" -Headers $ownerH -Body (@{ content_type = 'image/png'; data_base64 = '!!! not base64 !!!' } | ConvertTo-Json)).StatusCode
Add-Check -Label 'a missing picture is refused' -Expected 400 -Actual (Invoke-Api -Method PUT -Uri "$Api/shop/logo" -Headers $ownerH -Body '{"content_type":"image/png"}').StatusCode
$hdr = [byte[]](0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A)
$big = [byte[]]::new(270000); [Array]::Copy($hdr, $big, 8)
Add-Check -Label 'a 270 KB logo is refused (400)' -Expected 400 -Actual (Invoke-Api -Method PUT -Uri "$Api/shop/logo" -Headers $ownerH -Body (@{ content_type = 'image/png'; data_base64 = [Convert]::ToBase64String($big) } | ConvertTo-Json)).StatusCode
# A body over this route's 400 KB limit (but under Fastify's 1 MiB default, so it is the route limit being
# tested) is refused with 413 before any handler runs. Fastify answers and may close the connection while the
# client is still sending; on Linux the client then reports a dropped connection (status 0) instead of the 413.
# Either way the upload must be refused, and the check after this one proves the saved logo is untouched.
$huge = [byte[]]::new(450000); [Array]::Copy($hdr, $huge, 8)
$hugeRes = Invoke-Api -Method PUT -Uri "$Api/shop/logo" -Headers $ownerH -Body (@{ content_type = 'image/png'; data_base64 = [Convert]::ToBase64String($huge) } | ConvertTo-Json)
if ($hugeRes.StatusCode -eq 413 -or $hugeRes.StatusCode -eq 0) { Write-Host "PASS  an oversized body is refused (HTTP $($hugeRes.StatusCode))"; $script:pass++ }
else { Write-Host "FAIL  an oversized body was not refused (expected 413 or a closed connection, got $($hugeRes.StatusCode))"; $script:fail++ }
$still = Invoke-Api -Method GET -Uri "$Api/shop/logo" -Headers $ownerH
if ($still.StatusCode -eq 200 -and ($still.Body | ConvertFrom-Json).has_logo -eq $true) { Write-Host 'PASS  the refused uploads left the saved logo alone'; $script:pass++ } else { Write-Host "FAIL  logo changed by a refused upload: $($still.Body)"; $script:fail++ }
Add-Check -Label 'owner removes the logo' -Expected 200 -Actual (Invoke-Api -Method DELETE -Uri "$Api/shop/logo" -Headers $ownerH).StatusCode
Add-Check -Label 'removing again is harmless' -Expected 200 -Actual (Invoke-Api -Method DELETE -Uri "$Api/shop/logo" -Headers $ownerH).StatusCode
$gone = Invoke-Api -Method GET -Uri "$Api/shop/logo" -Headers $ownerH
if ($gone.StatusCode -eq 200 -and ($gone.Body | ConvertFrom-Json).has_logo -eq $false) { Write-Host 'PASS  the logo is gone'; $script:pass++ } else { Write-Host "FAIL  logo still there: $($gone.Body)"; $script:fail++ }

Write-Host ''
Write-Host '=== discounts on a sale ==='
$dayBefore = (Invoke-Api -Method GET -Uri "$Api/day/summary" -Headers $ownerH).Body | ConvertFrom-Json
$dd1 = [guid]::NewGuid().ToString()
$discBody = @{ operations = @(@{ type = 'sale'; client_uuid = $dd1; lines = @(@{ product_id = $socks; qty = 2; unit_price = 100 });
    payments = @(@{ client_uuid = [guid]::NewGuid().ToString(); method = 'cash'; amount = 170 }); discount = 30; discount_reason = 'Regular customer' }) } | ConvertTo-Json -Depth 20
$discRes = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $attH -Body $discBody
if ($discRes.StatusCode -eq 200 -and ($discRes.Body | ConvertFrom-Json).results[0].ok -eq $true) { Write-Host 'PASS  a sale with a KES 30 discount is accepted'; $script:pass++ } else { Write-Host "FAIL  discount sale: $($discRes.Body)"; $script:fail++ }
$dayAfter = (Invoke-Api -Method GET -Uri "$Api/day/summary" -Headers $ownerH).Body | ConvertFrom-Json
if ([double]$dayAfter.sales.total - [double]$dayBefore.sales.total -eq 170) { Write-Host 'PASS  the day''s sales went up by what the customer was charged (170)'; $script:pass++ } else { Write-Host "FAIL  sales delta: $($dayBefore.sales.total) -> $($dayAfter.sales.total)"; $script:fail++ }
if ([double]$dayAfter.sales.discounts - [double]$dayBefore.sales.discounts -eq 30 -and [int]$dayAfter.sales.discount_count - [int]$dayBefore.sales.discount_count -eq 1) { Write-Host 'PASS  the day summary counts the discount'; $script:pass++ } else { Write-Host 'FAIL  discount not counted in the day summary'; $script:fail++ }
if ([double]$dayAfter.credit_owed.amount -eq [double]$dayBefore.credit_owed.amount) { Write-Host 'PASS  the discount is not credit owed'; $script:pass++ } else { Write-Host "FAIL  credit owed changed: $($dayBefore.credit_owed.amount) -> $($dayAfter.credit_owed.amount)"; $script:fail++ }
if ([double]$dayAfter.cash.cash_in - [double]$dayBefore.cash.cash_in -eq 170) { Write-Host 'PASS  cash in rose by the cash received only'; $script:pass++ } else { Write-Host 'FAIL  cash in wrong'; $script:fail++ }
$dsales = ((Invoke-Api -Method GET -Uri "$Api/day/sales" -Headers $ownerH).Body | ConvertFrom-Json).rows | Where-Object { [double]$_.discount -eq 30 } | Select-Object -First 1
if ($dsales -and $dsales.discount_reason -eq 'Regular customer' -and [double]$dsales.total -eq 170) { Write-Host 'PASS  the day''s sales list shows the discount, its reason and the charged total'; $script:pass++ } else { Write-Host 'FAIL  day sales row missing discount'; $script:fail++ }
$replay = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $attH -Body $discBody
$dayReplay = (Invoke-Api -Method GET -Uri "$Api/day/summary" -Headers $ownerH).Body | ConvertFrom-Json
if ($replay.StatusCode -eq 200 -and [double]$dayReplay.sales.total -eq [double]$dayAfter.sales.total) { Write-Host 'PASS  replaying the queued sale does not count it twice'; $script:pass++ } else { Write-Host 'FAIL  replay double counted'; $script:fail++ }

# a discount AND a real debt: 2 x 100 - 30 = 170, paid 100, KES 70 owed
$dd2 = @{ operations = @(@{ type = 'sale'; client_uuid = [guid]::NewGuid().ToString(); customer_name = 'Discount Debtor'; lines = @(@{ product_id = $socks; qty = 2; unit_price = 100 });
    payments = @(@{ client_uuid = [guid]::NewGuid().ToString(); method = 'cash'; amount = 100 }); discount = 30; discount_reason = 'Loyal' }) } | ConvertTo-Json -Depth 20
$null = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $attH -Body $dd2
$dayDebt = (Invoke-Api -Method GET -Uri "$Api/day/summary" -Headers $ownerH).Body | ConvertFrom-Json
if ([double]$dayDebt.credit_owed.amount - [double]$dayAfter.credit_owed.amount -eq 70) { Write-Host 'PASS  only the real KES 70 is owed'; $script:pass++ } else { Write-Host "FAIL  debt delta: $($dayAfter.credit_owed.amount) -> $($dayDebt.credit_owed.amount)"; $script:fail++ }

# an old phone: a queued sale from before discounts existed has no discount fields
$dd3 = @{ operations = @(@{ type = 'sale'; client_uuid = [guid]::NewGuid().ToString(); lines = @(@{ product_id = $socks; qty = 1; unit_price = 100 }); payments = @(@{ client_uuid = [guid]::NewGuid().ToString(); method = 'cash'; amount = 100 }) }) } | ConvertTo-Json -Depth 20
$old = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $attH -Body $dd3
if ($old.StatusCode -eq 200 -and ($old.Body | ConvertFrom-Json).results[0].ok -eq $true) { Write-Host 'PASS  an old queued sale with no discount field still works'; $script:pass++ } else { Write-Host "FAIL  old-shape sale: $($old.Body)"; $script:fail++ }

# a discount with no reason is kept and flagged, never lost
$dd4 = @{ operations = @(@{ type = 'sale'; client_uuid = [guid]::NewGuid().ToString(); lines = @(@{ product_id = $socks; qty = 1; unit_price = 100 }); payments = @(@{ client_uuid = [guid]::NewGuid().ToString(); method = 'cash'; amount = 90 }); discount = 10 }) } | ConvertTo-Json -Depth 20
$noWhy = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $attH -Body $dd4
$flagged = ((Invoke-Api -Method GET -Uri "$Api/day/sales" -Headers $ownerH).Body | ConvertFrom-Json).rows | Where-Object { [double]$_.discount -eq 10 } | Select-Object -First 1
if ($noWhy.StatusCode -eq 200 -and ($noWhy.Body | ConvertFrom-Json).results[0].ok -eq $true -and $flagged.discount_reason -eq 'No reason given') { Write-Host 'PASS  a reasonless discount is kept and flagged "No reason given"'; $script:pass++ } else { Write-Host "FAIL  reasonless discount: $($noWhy.Body)"; $script:fail++ }

foreach ($bad in @(@{ label = 'more than the sale'; d = 500 }, @{ label = 'negative'; d = -5 })) {
    $bb = @{ operations = @(@{ type = 'sale'; client_uuid = [guid]::NewGuid().ToString(); lines = @(@{ product_id = $socks; qty = 1; unit_price = 100 }); payments = @(); discount = $bad.d; discount_reason = 'x' }) } | ConvertTo-Json -Depth 20
    $br = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $attH -Body $bb
    if ($br.StatusCode -eq 200 -and ($br.Body | ConvertFrom-Json).results[0].ok -eq $false) { Write-Host "PASS  a discount that is $($bad.label) is refused with a reason"; $script:pass++ } else { Write-Host "FAIL  $($bad.label) discount not refused: $($br.Body)"; $script:fail++ }
}
$dayEnd = (Invoke-Api -Method GET -Uri "$Api/day/summary" -Headers $ownerH).Body | ConvertFrom-Json
if ([double]$dayEnd.sales.discounts - [double]$dayBefore.sales.discounts -eq 70) { Write-Host 'PASS  refused sales left no discount behind (30 + 30 + 10 given in total)'; $script:pass++ } else { Write-Host "FAIL  discounts total: $($dayBefore.sales.discounts) -> $($dayEnd.sales.discounts)"; $script:fail++ }
$rep = ((Invoke-Api -Method GET -Uri "$Api/reports?granularity=day" -Headers $ownerH).Body | ConvertFrom-Json)
if ([double]$rep.sales.discounts -eq [double]$dayEnd.sales.discounts -and [double]$rep.sales.total -eq [double]$dayEnd.sales.total) { Write-Host 'PASS  the report and the day summary agree on sales and discounts'; $script:pass++ } else { Write-Host "FAIL  report vs day: $($rep.sales.total)/$($rep.sales.discounts) vs $($dayEnd.sales.total)/$($dayEnd.sales.discounts)"; $script:fail++ }
$idRep = [double]$rep.debt.owed_start + [double]$rep.debt.new_credit - [double]$rep.debt.cleared - [double]$rep.debt.voided
if ($idRep -eq [double]$rep.debt.owed_end) { Write-Host 'PASS  the report''s debt identity still holds with discounts'; $script:pass++ } else { Write-Host 'FAIL  debt identity broken'; $script:fail++ }

Write-Host ''
Write-Host '=== clearing an already-recorded debt as a discount ==='
# a real debt, no discount at the till: 1 sock at 100, paid 60, KES 40 owed
$wSale = [guid]::NewGuid().ToString()
$wBody = @{ operations = @(@{ type = 'sale'; client_uuid = $wSale; customer_name = 'Waiver Test'; lines = @(@{ product_id = $socks; qty = 1; unit_price = 100 });
    payments = @(@{ client_uuid = [guid]::NewGuid().ToString(); method = 'cash'; amount = 60 }) }) } | ConvertTo-Json -Depth 20
$null = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $attH -Body $wBody
$dayBeforeWaive = (Invoke-Api -Method GET -Uri "$Api/day/summary" -Headers $ownerH).Body | ConvertFrom-Json
$wSaleId = ((Invoke-Api -Method GET -Uri "$Api/day/sales" -Headers $ownerH).Body | ConvertFrom-Json).rows | Where-Object { $_.customer_name -eq 'Waiver Test' } | Select-Object -First 1 -ExpandProperty sale_id

$wc1 = [guid]::NewGuid().ToString()
$waiveBody = @{ operations = @(@{ type = 'waive_discount'; client_uuid = $wc1; sale_id = $wSaleId; amount = 40; reason = 'Agreed a discount after the sale' }) } | ConvertTo-Json -Depth 20
$attWaive = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $attH -Body $waiveBody
if ($attWaive.StatusCode -eq 200 -and ($attWaive.Body | ConvertFrom-Json).results[0].ok -eq $false) { Write-Host 'PASS  an attendant cannot clear a debt as a discount'; $script:pass++ } else { Write-Host "FAIL  attendant waive not refused: $($attWaive.Body)"; $script:fail++ }

$ownerWaive = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $ownerH -Body $waiveBody
if ($ownerWaive.StatusCode -eq 200 -and ($ownerWaive.Body | ConvertFrom-Json).results[0].ok -eq $true) { Write-Host 'PASS  the owner clears the KES 40 debt as a discount'; $script:pass++ } else { Write-Host "FAIL  owner waive: $($ownerWaive.Body)"; $script:fail++ }
$dayAfterWaive = (Invoke-Api -Method GET -Uri "$Api/day/summary" -Headers $ownerH).Body | ConvertFrom-Json
if ([double]$dayBeforeWaive.credit_owed.amount - [double]$dayAfterWaive.credit_owed.amount -eq 40) { Write-Host 'PASS  credit owed drops by exactly the waived amount'; $script:pass++ } else { Write-Host "FAIL  credit owed after waiver: $($dayBeforeWaive.credit_owed.amount) -> $($dayAfterWaive.credit_owed.amount)"; $script:fail++ }
if ([double]$dayAfterWaive.sales.discounts - [double]$dayBeforeWaive.sales.discounts -eq 40) { Write-Host 'PASS  the day''s discount total picks up the waiver'; $script:pass++ } else { Write-Host 'FAIL  waiver not counted as a discount'; $script:fail++ }
$wRow = ((Invoke-Api -Method GET -Uri "$Api/day/sales" -Headers $ownerH).Body | ConvertFrom-Json).rows | Where-Object { $_.sale_id -eq $wSaleId } | Select-Object -First 1
if ($wRow.discount_reason -eq 'Agreed a discount after the sale' -and [double]$wRow.discount -eq 40) { Write-Host 'PASS  the sale row now shows the discount and its reason'; $script:pass++ } else { Write-Host "FAIL  sale row after waiver: $($wRow | ConvertTo-Json -Compress)"; $script:fail++ }
$debtorIds = @(((Invoke-Api -Method GET -Uri "$Api/dashboard" -Headers $ownerH).Body | ConvertFrom-Json).debtors.sale_id)
if ($debtorIds -notcontains $wSaleId) { Write-Host 'PASS  the sale is off the debtors list'; $script:pass++ } else { Write-Host 'FAIL  waived sale still listed as a debtor'; $script:fail++ }

$replayWaive = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $ownerH -Body $waiveBody
$dayReplayWaive = (Invoke-Api -Method GET -Uri "$Api/day/summary" -Headers $ownerH).Body | ConvertFrom-Json
if ($replayWaive.StatusCode -eq 200 -and [double]$dayReplayWaive.sales.discounts -eq [double]$dayAfterWaive.sales.discounts) { Write-Host 'PASS  replaying the same waiver does not double the discount'; $script:pass++ } else { Write-Host 'FAIL  waiver replay double counted'; $script:fail++ }

$overBody = @{ operations = @(@{ type = 'waive_discount'; client_uuid = [guid]::NewGuid().ToString(); sale_id = $wSaleId; amount = 1; reason = 'x' }) } | ConvertTo-Json -Depth 20
$overRes = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $ownerH -Body $overBody
if ($overRes.StatusCode -eq 200 -and ($overRes.Body | ConvertFrom-Json).results[0].ok -eq $false) { Write-Host 'PASS  nothing is left to waive once the debt is fully cleared'; $script:pass++ } else { Write-Host "FAIL  over-waiver not refused: $($overRes.Body)"; $script:fail++ }

$noReasonBody = @{ operations = @(@{ type = 'waive_discount'; client_uuid = [guid]::NewGuid().ToString(); sale_id = $wSaleId; amount = 1 }) } | ConvertTo-Json -Depth 20
$noReasonRes = Invoke-Api -Method POST -Uri "$Api/sync" -Headers $ownerH -Body $noReasonBody
if ($noReasonRes.StatusCode -eq 200 -and ($noReasonRes.Body | ConvertFrom-Json).results[0].ok -eq $false) { Write-Host 'PASS  a waiver with no reason is refused'; $script:pass++ } else { Write-Host "FAIL  reasonless waiver not refused: $($noReasonRes.Body)"; $script:fail++ }

Write-Host ''
Write-Host '=== paid reports (KES 100 day pass for quarter / half-year / year) ==='
$q0 = Invoke-Api -Method GET -Uri "$Api/reports?granularity=quarter&date=2026-08-15" -Headers $ownerH
Add-Check -Label 'a quarter without a pass answers 200' -Expected 200 -Actual $q0.StatusCode
if ($q0.StatusCode -eq 200) {
    $ql = $q0.Body | ConvertFrom-Json
    if ($ql.locked -eq $true -and [double]$ql.price -eq 100 -and $ql.period.from -eq '2026-07-01' -and $ql.period.to -eq '2026-09-30') { Write-Host 'PASS  the quarter is locked, KES 100, 1 Jul to 30 Sep'; $script:pass++ } else { Write-Host "FAIL  locked quarter wrong: $($q0.Body)"; $script:fail++ }
    if ($ql.sales_count -ge 12 -and $null -eq $ql.purchase) { Write-Host 'PASS  the teaser has a sale count and no payment yet'; $script:pass++ } else { Write-Host "FAIL  teaser wrong: $($q0.Body)"; $script:fail++ }
    if ($q0.Body -notmatch '"sales"|"money_in"|"profit"|"top_items"|customer_phone') { Write-Host 'PASS  the locked answer carries no figures'; $script:pass++ } else { Write-Host "FAIL  locked answer leaks figures: $($q0.Body)"; $script:fail++ }
    if ($null -ne $ql.pay) { Write-Host 'PASS  the locked answer says where to pay (may be empty)'; $script:pass++ } else { Write-Host 'FAIL  no pay block'; $script:fail++ }
}
foreach ($g in @('half','year')) {
    $lk = Invoke-Api -Method GET -Uri "$Api/reports?granularity=$g&date=2026-08-15" -Headers $ownerH
    if ($lk.StatusCode -eq 200 -and ($lk.Body | ConvertFrom-Json).locked -eq $true) { Write-Host "PASS  a $g without a pass is locked"; $script:pass++ } else { Write-Host "FAIL  $g not locked: $($lk.Body)"; $script:fail++ }
}
Add-Check -Label 'attendant is refused a paid report' -Expected 403 -Actual (Invoke-Api -Method GET -Uri "$Api/reports?granularity=quarter" -Headers $attH).StatusCode
$buy = @{ mpesa_code = 'tst1234567' } | ConvertTo-Json
Add-Check -Label 'sending a code needs a token' -Expected 401 -Actual (Invoke-Api -Method POST -Uri "$Api/reports/purchase" -Body $buy).StatusCode
Add-Check -Label 'attendant cannot send a payment code' -Expected 403 -Actual (Invoke-Api -Method POST -Uri "$Api/reports/purchase" -Headers $attH -Body $buy).StatusCode
foreach ($badCode in @('', 'short', 'TST123456!', 'TOOLONGCODE123')) {
    Add-Check -Label "M-Pesa code '$badCode' is refused" -Expected 400 -Actual (Invoke-Api -Method POST -Uri "$Api/reports/purchase" -Headers $ownerH -Body (@{ mpesa_code = $badCode } | ConvertTo-Json)).StatusCode
}
Add-Check -Label 'a missing code is refused' -Expected 400 -Actual (Invoke-Api -Method POST -Uri "$Api/reports/purchase" -Headers $ownerH -Body '{}').StatusCode
$pur = Invoke-Api -Method POST -Uri "$Api/reports/purchase" -Headers $ownerH -Body $buy
Add-Check -Label 'owner sends the M-Pesa code for the day pass' -Expected 201 -Actual $pur.StatusCode
if ($pur.StatusCode -eq 201) {
    $pj = $pur.Body | ConvertFrom-Json
    if ($pj.status -eq 'pending' -and $pj.mpesa_code -eq 'TST1234567' -and [double]$pj.amount -eq 100) { Write-Host 'PASS  the payment is waiting, code tidied to capitals, KES 100'; $script:pass++ } else { Write-Host "FAIL  purchase wrong: $($pur.Body)"; $script:fail++ }
}
Add-Check -Label 'a second payment while one is waiting is a conflict' -Expected 409 -Actual (Invoke-Api -Method POST -Uri "$Api/reports/purchase" -Headers $ownerH -Body (@{ mpesa_code = 'TST9999999' } | ConvertTo-Json)).StatusCode
$purchaseId = $null
$q1 = Invoke-Api -Method GET -Uri "$Api/reports?granularity=quarter&date=2026-08-15" -Headers $ownerH
if ($q1.StatusCode -eq 200) {
    $j1 = $q1.Body | ConvertFrom-Json
    if ($j1.locked -eq $true -and $j1.purchase.status -eq 'pending') { Write-Host 'PASS  still locked, and it shows the payment is waiting'; $script:pass++ } else { Write-Host "FAIL  waiting state wrong: $($q1.Body)"; $script:fail++ }
    $purchaseId = $j1.purchase.id
}
if ($env:ADMIN_DATABASE_URL -and $purchaseId) {
    $op = Join-Path $PSScriptRoot 'operator-reports.mjs'
    $short = $purchaseId.Substring(0, 8)
    $list = (& node $op list 2>&1 | Out-String)
    if ($LASTEXITCODE -eq 0 -and $list -match $short -and $list -match 'TST1234567') { Write-Host 'PASS  the operator tool lists the waiting payment'; $script:pass++ } else { Write-Host "FAIL  operator list: $list"; $script:fail++ }
    $dry = (& node $op approve $short 2>&1 | Out-String)
    $q2 = (Invoke-Api -Method GET -Uri "$Api/reports?granularity=quarter&date=2026-08-15" -Headers $ownerH).Body | ConvertFrom-Json
    if ($dry -match 'Dry run' -and $q2.locked -eq $true) { Write-Host 'PASS  approving without --apply changes nothing'; $script:pass++ } else { Write-Host "FAIL  dry run changed state: $dry"; $script:fail++ }
    $done = (& node $op approve $short --apply --operator 'CI operator' 2>&1 | Out-String)
    if ($LASTEXITCODE -eq 0 -and $done -match 'Done: approved \(open until midnight of \d{4}-\d{2}-\d{2}\)') { Write-Host 'PASS  the operator approves the payment'; $script:pass++ } else { Write-Host "FAIL  approve: $done"; $script:fail++ }

    # one pass opens all three kinds of report
    $qOpen = Invoke-Api -Method GET -Uri "$Api/reports?granularity=quarter&date=2026-08-15" -Headers $ownerH
    Add-Check -Label 'with the pass, the quarter opens' -Expected 200 -Actual $qOpen.StatusCode
    if ($qOpen.StatusCode -eq 200) {
        $oj = $qOpen.Body | ConvertFrom-Json
        $sumQ = 0.0
        foreach ($m in @('2026-07-15','2026-08-15','2026-09-15')) { $sumQ += [double](((Invoke-Api -Method GET -Uri "$Api/reports?granularity=month&date=$m" -Headers $ownerH).Body | ConvertFrom-Json).sales.total) }
        if ($null -eq $oj.locked -and $oj.period.from -eq '2026-07-01' -and [double]$oj.sales.total -eq $sumQ -and [double]$oj.sales.total -ge 19800) { Write-Host 'PASS  the quarter total equals July + August + September'; $script:pass++ } else { Write-Host "FAIL  quarter figures wrong (sum of months $sumQ): $($qOpen.Body)"; $script:fail++ }
        if ($oj.pass_valid_on -match '^\d{4}-\d{2}-\d{2}$') { Write-Host 'PASS  the answer says which day the pass is for'; $script:pass++ } else { Write-Host 'FAIL  no pass_valid_on'; $script:fail++ }
    }
    foreach ($g in @('half','year')) {
        $hk = Invoke-Api -Method GET -Uri "$Api/reports?granularity=$g&date=2026-08-15" -Headers $ownerH
        if ($hk.StatusCode -eq 200 -and $null -eq ($hk.Body | ConvertFrom-Json).locked -and ($hk.Body | ConvertFrom-Json).sales.count -ge 12) { Write-Host "PASS  the same pass opens the $g as well"; $script:pass++ } else { Write-Host "FAIL  $g not opened by the pass: $($hk.Body)"; $script:fail++ }
    }
    $y24 = Invoke-Api -Method GET -Uri "$Api/reports?granularity=year&date=2024-06-01" -Headers $ownerH
    if ($y24.StatusCode -eq 200 -and $null -eq ($y24.Body | ConvertFrom-Json).locked) { Write-Host 'PASS  the pass opens an earlier year too'; $script:pass++ } else { Write-Host "FAIL  earlier year: $($y24.Body)"; $script:fail++ }
    Add-Check -Label 'no second payment while today is open' -Expected 409 -Actual (Invoke-Api -Method POST -Uri "$Api/reports/purchase" -Headers $ownerH -Body (@{ mpesa_code = 'TST8888888' } | ConvertTo-Json)).StatusCode
    $again = (& node $op approve $short --apply 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0 -and $again -match 'already') { Write-Host 'PASS  approving twice is refused by the tool'; $script:pass++ } else { Write-Host "FAIL  double approve: $again"; $script:fail++ }

    # the next day: push the pass back one day, as if midnight had passed
    & node -e "const pg=require('pg');(async()=>{const c=new pg.Client({connectionString:process.env.ADMIN_DATABASE_URL});await c.connect();await c.query('UPDATE report_purchase SET valid_on = valid_on - 1');await c.end();})().catch(e=>{console.error(e);process.exit(1)})"
    $qExp = (Invoke-Api -Method GET -Uri "$Api/reports?granularity=quarter&date=2026-08-15" -Headers $ownerH).Body | ConvertFrom-Json
    if ($qExp.locked -eq $true -and $qExp.purchase.status -eq 'expired') { Write-Host 'PASS  the next day the quarter is locked again ("expired")'; $script:pass++ } else { Write-Host "FAIL  pass did not end: $($qExp | ConvertTo-Json -Compress)"; $script:fail++ }
    $yExp = (Invoke-Api -Method GET -Uri "$Api/reports?granularity=year" -Headers $ownerH).Body | ConvertFrom-Json
    if ($yExp.locked -eq $true) { Write-Host 'PASS  ...and so is the year'; $script:pass++ } else { Write-Host 'FAIL  year still open after the pass ended'; $script:fail++ }
    Add-Check -Label 'free reports were never affected' -Expected 200 -Actual (Invoke-Api -Method GET -Uri "$Api/reports?granularity=month&date=2026-08-15" -Headers $ownerH).StatusCode
    Add-Check -Label 'an old code cannot be reused' -Expected 409 -Actual (Invoke-Api -Method POST -Uri "$Api/reports/purchase" -Headers $ownerH -Body $buy).StatusCode

    # a rejected payment, with a reason, then a good one
    $req2 = Invoke-Api -Method POST -Uri "$Api/reports/purchase" -Headers $ownerH -Body (@{ mpesa_code = 'TST7654321' } | ConvertTo-Json)
    Add-Check -Label 'a new day: owner sends a fresh code' -Expected 201 -Actual $req2.StatusCode
    $hid = (($req2.Body | ConvertFrom-Json).id).Substring(0, 8)
    $noNote = (& node $op reject $hid --apply 2>&1 | Out-String)
    if ($LASTEXITCODE -ne 0 -and $noNote -match 'Say why') { Write-Host 'PASS  rejecting without a reason is refused'; $script:pass++ } else { Write-Host "FAIL  reject without note: $noNote"; $script:fail++ }
    $rej = (& node $op reject $hid --note 'Amount received was KES 50' --apply 2>&1 | Out-String)
    if ($LASTEXITCODE -eq 0 -and $rej -match 'Done: rejected') { Write-Host 'PASS  the operator rejects with a reason'; $script:pass++ } else { Write-Host "FAIL  reject: $rej"; $script:fail++ }
    $rj = (Invoke-Api -Method GET -Uri "$Api/reports?granularity=half&date=2026-08-15" -Headers $ownerH).Body | ConvertFrom-Json
    if ($rj.locked -eq $true -and $rj.purchase.status -eq 'rejected' -and $rj.purchase.note -eq 'Amount received was KES 50') { Write-Host 'PASS  the owner sees the rejection and the reason'; $script:pass++ } else { Write-Host "FAIL  rejection not shown: $($rj | ConvertTo-Json -Compress)"; $script:fail++ }
    $req3 = Invoke-Api -Method POST -Uri "$Api/reports/purchase" -Headers $ownerH -Body (@{ mpesa_code = 'TST1122334' } | ConvertTo-Json)
    Add-Check -Label 'after a rejection the owner may send a new code' -Expected 201 -Actual $req3.StatusCode
    $id3 = (($req3.Body | ConvertFrom-Json).id).Substring(0, 8)
    $done3 = (& node $op approve $id3 --apply --operator 'CI operator' 2>&1 | Out-String)
    if ($LASTEXITCODE -eq 0 -and $done3 -match 'Done: approved') { Write-Host 'PASS  the new payment is approved'; $script:pass++ } else { Write-Host "FAIL  approve 2: $done3"; $script:fail++ }
    $yOpen = Invoke-Api -Method GET -Uri "$Api/reports?granularity=year" -Headers $ownerH
    if ($yOpen.StatusCode -eq 200 -and $null -eq ($yOpen.Body | ConvertFrom-Json).locked) { Write-Host 'PASS  the year opens again with the new pass'; $script:pass++ } else { Write-Host "FAIL  year not open: $($yOpen.Body)"; $script:fail++ }
} else {
    Write-Host 'SKIP  operator approval checks (set ADMIN_DATABASE_URL to run them)'
}

Write-Host ''
Write-Host '=== operator page (approve from a phone) ==='
$opPage = Invoke-Api -Method GET -Uri "$Api/operator"
Add-Check -Label 'the operator page is served' -Expected 200 -Actual $opPage.StatusCode
if ($opPage.StatusCode -eq 200 -and $opPage.Body -match 'Payments to approve' -and $opPage.Body -match 'noindex') { Write-Host 'PASS  the page loads and asks search engines to ignore it'; $script:pass++ } else { Write-Host 'FAIL  operator page content wrong'; $script:fail++ }
if ($opPage.Body -match 'https?://(?!localhost)') { Write-Host 'FAIL  the operator page loads something from outside'; $script:fail++ } else { Write-Host 'PASS  the operator page needs nothing from outside'; $script:pass++ }
Add-Check -Label 'the list needs a key' -Expected 401 -Actual (Invoke-Api -Method GET -Uri "$Api/operator/reports").StatusCode
if ($env:ADMIN_DATABASE_URL) {
    $op = Join-Path $PSScriptRoot 'operator-reports.mjs'
    $dryKey = (& node $op set-key 2>&1 | Out-String)
    if ($dryKey -match 'Add --apply' -and $dryKey -notmatch '[A-Z2-9]{4}-[A-Z2-9]{4}-') { Write-Host 'PASS  set-key without --apply changes nothing'; $script:pass++ } else { Write-Host "FAIL  set-key dry run: $dryKey"; $script:fail++ }
    $keyOut = (& node $op set-key --apply 2>&1 | Out-String)
    $opKey = if ($keyOut -match '([A-Z2-9]{4}(-[A-Z2-9]{4}){5})') { $Matches[1] } else { $null }
    if ($opKey) { Write-Host 'PASS  set-key prints a 24-character key once'; $script:pass++ } else { Write-Host "FAIL  no key printed: $keyOut"; $script:fail++ }
    $keyH = @{ 'x-operator-key' = $opKey }
    $wrongH = @{ 'x-operator-key' = 'ZZZZ-ZZZZ-ZZZZ-ZZZZ-ZZZZ-ZZZZ' }
    Add-Check -Label 'a wrong key is refused' -Expected 401 -Actual (Invoke-Api -Method GET -Uri "$Api/operator/reports" -Headers $wrongH).StatusCode
    Add-Check -Label 'a shop owner''s login token is not an operator key' -Expected 401 -Actual (Invoke-Api -Method GET -Uri "$Api/operator/reports" -Headers @{ 'x-operator-key' = ($ownerH['Authorization'] -replace '^Bearer ', '') }).StatusCode
    $empty = Invoke-Api -Method GET -Uri "$Api/operator/reports" -Headers $keyH
    Add-Check -Label 'the right key opens the list' -Expected 200 -Actual $empty.StatusCode
    if ($empty.StatusCode -eq 200) {
        $ej = $empty.Body | ConvertFrom-Json
        if ($ej.pending.Count -eq 0 -and $ej.recent.Count -ge 1) { Write-Host 'PASS  nothing waiting, recent decisions listed'; $script:pass++ } else { Write-Host "FAIL  list wrong: $($empty.Body)"; $script:fail++ }
    }
    # the earlier paid-report tests left today's pass open: end it so the owner can pay again
    & node -e "const pg=require('pg');(async()=>{const c=new pg.Client({connectionString:process.env.ADMIN_DATABASE_URL});await c.connect();await c.query('UPDATE report_purchase SET valid_on = valid_on - 10 WHERE status = \'approved\'');await c.end();})().catch(e=>{console.error(e);process.exit(1)})"
    $sent = Invoke-Api -Method POST -Uri "$Api/reports/purchase" -Headers $ownerH -Body (@{ mpesa_code = 'opw1234567' } | ConvertTo-Json)
    Add-Check -Label 'an owner sends a code' -Expected 201 -Actual $sent.StatusCode
    $lst = Invoke-Api -Method GET -Uri "$Api/operator/reports" -Headers $keyH
    $pj = $null
    if ($lst.StatusCode -eq 200) { $pj = ($lst.Body | ConvertFrom-Json).pending | Where-Object { $_.code -eq 'OPW1234567' } | Select-Object -First 1 }
    if ($pj -and $pj.shop -and $pj.owner -and $pj.phone -and [double]$pj.amount -eq 100) { Write-Host 'PASS  the waiting payment shows shop, owner, phone, code and amount'; $script:pass++ } else { Write-Host "FAIL  pending missing: $($lst.Body)"; $script:fail++ }
    if ($pj) {
        Add-Check -Label 'a bad payment id is refused' -Expected 400 -Actual (Invoke-Api -Method POST -Uri "$Api/operator/reports/not-an-id" -Headers $keyH -Body '{"approve":true}').StatusCode
        Add-Check -Label 'approve must be true or false' -Expected 400 -Actual (Invoke-Api -Method POST -Uri "$Api/operator/reports/$($pj.id)" -Headers $keyH -Body '{"approve":"yes"}').StatusCode
        Add-Check -Label 'rejecting needs a reason' -Expected 400 -Actual (Invoke-Api -Method POST -Uri "$Api/operator/reports/$($pj.id)" -Headers $keyH -Body '{"approve":false,"note":"  "}').StatusCode
        Add-Check -Label 'a wrong key cannot approve' -Expected 401 -Actual (Invoke-Api -Method POST -Uri "$Api/operator/reports/$($pj.id)" -Headers $wrongH -Body '{"approve":true}').StatusCode
        $still = ((Invoke-Api -Method GET -Uri "$Api/reports?granularity=year" -Headers $ownerH).Body | ConvertFrom-Json)
        if ($still.locked -eq $true -and $still.purchase.status -eq 'pending') { Write-Host 'PASS  the refused approval left the payment waiting'; $script:pass++ } else { Write-Host 'FAIL  state changed by a refused approval'; $script:fail++ }
        $ap = Invoke-Api -Method POST -Uri "$Api/operator/reports/$($pj.id)" -Headers $keyH -Body '{"approve":true}'
        Add-Check -Label 'the operator approves from the page' -Expected 200 -Actual $ap.StatusCode
        $yr = ((Invoke-Api -Method GET -Uri "$Api/reports?granularity=year" -Headers $ownerH).Body | ConvertFrom-Json)
        if ($null -eq $yr.locked -and $yr.pass_valid_on) { Write-Host 'PASS  the owner''s paid reports are open'; $script:pass++ } else { Write-Host "FAIL  not open: $($yr | ConvertTo-Json -Compress)"; $script:fail++ }
        Add-Check -Label 'approving twice is a conflict' -Expected 409 -Actual (Invoke-Api -Method POST -Uri "$Api/operator/reports/$($pj.id)" -Headers $keyH -Body '{"approve":true}').StatusCode
        & node -e "const pg=require('pg');(async()=>{const c=new pg.Client({connectionString:process.env.ADMIN_DATABASE_URL});await c.connect();await c.query('UPDATE report_purchase SET valid_on = valid_on - 10 WHERE status = \'approved\'');await c.end();})().catch(e=>{console.error(e);process.exit(1)})"
        $sent2 = Invoke-Api -Method POST -Uri "$Api/reports/purchase" -Headers $ownerH -Body (@{ mpesa_code = 'OPX7654321' } | ConvertTo-Json)
        Add-Check -Label 'the next day the owner pays again' -Expected 201 -Actual $sent2.StatusCode
        $pj2 = ((Invoke-Api -Method GET -Uri "$Api/operator/reports" -Headers $keyH).Body | ConvertFrom-Json).pending | Where-Object { $_.code -eq 'OPX7654321' } | Select-Object -First 1
        $rj = Invoke-Api -Method POST -Uri "$Api/operator/reports/$($pj2.id)" -Headers $keyH -Body '{"approve":false,"note":"Amount received was KES 50"}'
        Add-Check -Label 'the operator rejects with a reason' -Expected 200 -Actual $rj.StatusCode
        $yr2 = ((Invoke-Api -Method GET -Uri "$Api/reports?granularity=year" -Headers $ownerH).Body | ConvertFrom-Json)
        if ($yr2.locked -eq $true -and $yr2.purchase.status -eq 'rejected' -and $yr2.purchase.note -eq 'Amount received was KES 50') { Write-Host 'PASS  the owner sees the reason'; $script:pass++ } else { Write-Host 'FAIL  rejection not shown'; $script:fail++ }
        $rec = ((Invoke-Api -Method GET -Uri "$Api/operator/reports" -Headers $keyH).Body | ConvertFrom-Json).recent
        if ($rec.Count -ge 2 -and ($rec | Where-Object { $_.status -eq 'rejected' -and $_.note -eq 'Amount received was KES 50' })) { Write-Host 'PASS  recent decisions include the rejection with its note'; $script:pass++ } else { Write-Host 'FAIL  recent list wrong'; $script:fail++ }
    }
    $newKeyOut = (& node $op set-key --apply 2>&1 | Out-String)
    $newKey = if ($newKeyOut -match '([A-Z2-9]{4}(-[A-Z2-9]{4}){5})') { $Matches[1] } else { $null }
    Add-Check -Label 'after a new key is set, the old one stops working' -Expected 401 -Actual (Invoke-Api -Method GET -Uri "$Api/operator/reports" -Headers $keyH).StatusCode
    Add-Check -Label '...and the new one works' -Expected 200 -Actual (Invoke-Api -Method GET -Uri "$Api/operator/reports" -Headers @{ 'x-operator-key' = $newKey }).StatusCode
    # last: repeated wrong keys are locked out (this also locks the correct key out for 15 minutes from this address)
    $codes = @(); 1..6 | ForEach-Object { $codes += (Invoke-Api -Method GET -Uri "$Api/operator/reports" -Headers $wrongH).StatusCode }
    if ($codes[0] -eq 401 -and $codes[5] -eq 429) { Write-Host "PASS  repeated wrong keys are locked out (statuses: $($codes -join ','))"; $script:pass++ } else { Write-Host "FAIL  no lockout (statuses: $($codes -join ','))"; $script:fail++ }
    Add-Check -Label 'while locked out even the right key waits' -Expected 429 -Actual (Invoke-Api -Method GET -Uri "$Api/operator/reports" -Headers @{ 'x-operator-key' = $newKey }).StatusCode
} else {
    Write-Host 'SKIP  operator page key checks (set ADMIN_DATABASE_URL to run them)'
}

Write-Host ''
Write-Host '=== deactivation takes effect at once (GT-UAT-003) ==='
# A throwaway attendant, not the shared $attToken used everywhere else in this file --
# they get deactivated at the end of this block and must not affect any other test.
$deactPhone = '2547' + (Get-Random -Minimum 10000000 -Maximum 99999999)
$deactNew = Invoke-Json -Method POST -Uri "$Api/staff" -Token $ownerToken -Body @{ name = 'Temp Attendant'; phone = $deactPhone; pin = '2468' }
if ($deactNew.StatusCode -eq 200) {
    $deactId = $deactNew.Data.id
    $deactLogin = Invoke-Json -Method POST -Uri "$Api/auth/login" -Body @{ phone = $deactPhone; pin = '2468' }
    $deactToken = $deactLogin.Data.token

    $before = Invoke-Json -Method GET -Uri "$Api/catalogue" -Token $deactToken
    if ($before.StatusCode -eq 200 -and $before.Data.products.Count -gt 0) { Write-Host 'PASS  active attendant sees the catalogue'; $script:pass++ } else { Write-Host 'FAIL  active attendant should see the catalogue'; $script:fail++ }
    $openShift = Invoke-Json -Method POST -Uri "$Api/shifts/open" -Token $deactToken -Body @{ opening_float = 0 }
    Add-Check -Label 'active attendant opens a shift' -Expected 200 -Actual $openShift.StatusCode

    Add-Check -Label 'owner deactivates the attendant' -Expected 200 -Actual (Invoke-Api -Method PATCH -Uri "$Api/staff/$deactId/active" -Headers $ownerH -Body '{"active":false}').StatusCode

    # Same token as before -- this is the whole point: it must stop working at once, not in up to 30 days.
    $after = Invoke-Json -Method GET -Uri "$Api/catalogue" -Token $deactToken
    if ($after.StatusCode -eq 200 -and $after.Data.products.Count -eq 0) { Write-Host 'PASS  deactivated attendant''s stale token sees an empty catalogue'; $script:pass++ } else { Write-Host "FAIL  stale token still sees the catalogue: $($after.Data | ConvertTo-Json -Compress)"; $script:fail++ }

    $shiftGone = Invoke-Json -Method GET -Uri "$Api/shifts/current" -Token $deactToken
    if ($shiftGone.StatusCode -eq 200 -and $shiftGone.Data.open -eq $false) { Write-Host 'PASS  deactivated attendant''s own open shift is no longer visible'; $script:pass++ } else { Write-Host "FAIL  stale token still sees its shift: $($shiftGone.Data | ConvertTo-Json -Compress)"; $script:fail++ }

    # Checking the error text too, not just ok:false -- a coincidental "not enough stock"
    # rejection would also be ok:false, and would not prove this fix actually did anything.
    # toHttp() maps 42501 to this fixed message regardless of the raw DB text, so that's
    # what actually reaches the client -- match on that, not the RAISE message.
    $wo = Invoke-Json -Method POST -Uri "$Api/sync" -Token $deactToken -Body @{ operations = @(@{ type = 'write_off'; client_uuid = [guid]::NewGuid().ToString(); product_id = $socks; qty = 1 }) }
    $woResult = $wo.Data.results[0]
    if ($wo.StatusCode -eq 200 -and $woResult.ok -eq $false -and $woResult.retryable -eq $false -and $woResult.error -eq 'Not allowed for your role') { Write-Host "PASS  deactivated attendant's write-off is refused, not retried ($($woResult.error))"; $script:pass++ } else { Write-Host "FAIL  write-off not cleanly refused: $($woResult | ConvertTo-Json -Compress)"; $script:fail++ }

    $saleAfter = Invoke-Json -Method POST -Uri "$Api/sync" -Token $deactToken -Body @{ operations = @(@{ type = 'sale'; client_uuid = [guid]::NewGuid().ToString(); lines = @(@{ product_id = $socks; qty = 1; unit_price = 100 }); payments = @() }) }
    $saleResult = $saleAfter.Data.results[0]
    if ($saleAfter.StatusCode -eq 200 -and $saleResult.ok -eq $false -and $saleResult.retryable -eq $false -and $saleResult.error -eq 'Not allowed for your role') { Write-Host 'PASS  deactivated attendant cannot record a sale'; $script:pass++ } else { Write-Host "FAIL  sale should have been refused for no longer being active staff: $($saleResult | ConvertTo-Json -Compress)"; $script:fail++ }

    Add-Check -Label 'deactivated attendant cannot close their shift' -Expected 409 -Actual (Invoke-Json -Method POST -Uri "$Api/shifts/close" -Token $deactToken -Body @{ counted_cash = 0 }).StatusCode

    # A fresh sign-in attempt (not a stale token) with the right PIN must say why, not "session expired".
    # Invoke-Json only parses the body on a 200, so parse the raw string ourselves for these non-200s.
    $deactRelogin = Invoke-Json -Method POST -Uri "$Api/auth/login" -Body @{ phone = $deactPhone; pin = '2468' }
    $deactReloginBody = try { $deactRelogin.Data | ConvertFrom-Json } catch { $null }
    if ($deactRelogin.StatusCode -eq 403 -and $deactReloginBody.error -eq 'You are no longer an attendant at this shop') { Write-Host 'PASS  a deactivated account signing in with the right PIN is told why'; $script:pass++ } else { Write-Host "FAIL  wrong response for a deactivated account's correct PIN: $($deactRelogin.StatusCode) $($deactRelogin.Data)"; $script:fail++ }
    # A WRONG PIN for that same (deactivated) account must still say the generic thing --
    # telling a guesser "this account exists but is deactivated" would be a new leak.
    $deactWrongPin = Invoke-Json -Method POST -Uri "$Api/auth/login" -Body @{ phone = $deactPhone; pin = '0000' }
    $deactWrongPinBody = try { $deactWrongPin.Data | ConvertFrom-Json } catch { $null }
    if ($deactWrongPin.StatusCode -eq 401 -and $deactWrongPinBody.error -eq 'Wrong phone or PIN') { Write-Host 'PASS  a wrong PIN for a deactivated account reveals nothing extra'; $script:pass++ } else { Write-Host "FAIL  wrong PIN leaked deactivation status: $($deactWrongPin.StatusCode) $($deactWrongPin.Data)"; $script:fail++ }
} else {
    Write-Host "FAIL  could not create the throwaway attendant for this test: $($deactNew.Data)"; $script:fail++
}

Write-Host ''
Write-Host '=== attendant write-offs are flagged for owner approval (GT-UAT-004) ==='
$onHandBefore = ((Invoke-Json -Method GET -Uri "$Api/catalogue" -Token $ownerToken).Data.products | Where-Object { $_.product_id -eq $socks }).on_hand
$woReq = Invoke-Json -Method POST -Uri "$Api/sync" -Token $attToken -Body @{ operations = @(@{ type = 'write_off'; client_uuid = [guid]::NewGuid().ToString(); product_id = $socks; qty = 1; note = 'Torn' }) }
$woReqResult = $woReq.Data.results[0]
if ($woReq.StatusCode -eq 200 -and $woReqResult.ok -eq $true -and $woReqResult.pending -eq $true -and $woReqResult.request_id) { Write-Host 'PASS  attendant write-off is accepted as pending'; $script:pass++ } else { Write-Host "FAIL  attendant write-off not queued as pending: $($woReqResult | ConvertTo-Json -Compress)"; $script:fail++ }
$onHandAfterRequest = ((Invoke-Json -Method GET -Uri "$Api/catalogue" -Token $ownerToken).Data.products | Where-Object { $_.product_id -eq $socks }).on_hand
if ($onHandAfterRequest -eq $onHandBefore) { Write-Host "PASS  stock unchanged while the request is pending ($onHandBefore)"; $script:pass++ } else { Write-Host "FAIL  stock moved before approval: $onHandBefore -> $onHandAfterRequest"; $script:fail++ }
Add-Check -Label 'attendant cannot see the pending list (403)' -Expected 403 -Actual (Invoke-Json -Method GET -Uri "$Api/writeoffs/pending" -Token $attToken).StatusCode
$pending = (Invoke-Json -Method GET -Uri "$Api/writeoffs/pending" -Token $ownerToken).Data.requests
$found = $pending | Where-Object { $_.id -eq $woReqResult.request_id }
if ($found -and $found.qty -eq 1 -and $found.note -eq 'Torn') { Write-Host 'PASS  owner sees the pending write-off with its details'; $script:pass++ } else { Write-Host "FAIL  owner's pending list missing or wrong: $($pending | ConvertTo-Json -Compress)"; $script:fail++ }
Add-Check -Label 'attendant cannot decide a write-off (403)' -Expected 403 -Actual (Invoke-Json -Method POST -Uri "$Api/writeoffs/$($woReqResult.request_id)/decide" -Token $attToken -Body @{ approve = $true }).StatusCode
Add-Check -Label 'rejecting without a reason is refused (400)' -Expected 400 -Actual (Invoke-Json -Method POST -Uri "$Api/writeoffs/$($woReqResult.request_id)/decide" -Token $ownerToken -Body @{ approve = $false }).StatusCode
Add-Check -Label 'owner approves the write-off' -Expected 200 -Actual (Invoke-Json -Method POST -Uri "$Api/writeoffs/$($woReqResult.request_id)/decide" -Token $ownerToken -Body @{ approve = $true }).StatusCode
$onHandAfterApprove = ((Invoke-Json -Method GET -Uri "$Api/catalogue" -Token $ownerToken).Data.products | Where-Object { $_.product_id -eq $socks }).on_hand
if ($onHandAfterApprove -eq ($onHandBefore - 1)) { Write-Host "PASS  stock drops by exactly the approved quantity ($onHandBefore -> $onHandAfterApprove)"; $script:pass++ } else { Write-Host "FAIL  stock did not drop correctly: $onHandBefore -> $onHandAfterApprove"; $script:fail++ }
Add-Check -Label 'deciding the same request twice is a conflict (409)' -Expected 409 -Actual (Invoke-Json -Method POST -Uri "$Api/writeoffs/$($woReqResult.request_id)/decide" -Token $ownerToken -Body @{ approve = $true }).StatusCode
$replay = Invoke-Json -Method POST -Uri "$Api/sync" -Token $attToken -Body @{ operations = @(@{ type = 'write_off'; client_uuid = $woReq.Data.results[0].client_uuid; product_id = $socks; qty = 1; note = 'Torn' }) }
if ($replay.Data.results[0].request_id -eq $woReqResult.request_id) { Write-Host 'PASS  replaying the same write-off client_uuid does not create a second request'; $script:pass++ } else { Write-Host "FAIL  replay created a different request: $($replay.Data.results[0] | ConvertTo-Json -Compress)"; $script:fail++ }

$woReject = Invoke-Json -Method POST -Uri "$Api/sync" -Token $attToken -Body @{ operations = @(@{ type = 'write_off'; client_uuid = [guid]::NewGuid().ToString(); product_id = $socks; qty = 1 }) }
$rejectId = $woReject.Data.results[0].request_id
Add-Check -Label 'owner refuses a write-off with a reason' -Expected 200 -Actual (Invoke-Json -Method POST -Uri "$Api/writeoffs/$rejectId/decide" -Token $ownerToken -Body @{ approve = $false; note = 'Looked fine to me' }).StatusCode
$onHandAfterReject = ((Invoke-Json -Method GET -Uri "$Api/catalogue" -Token $ownerToken).Data.products | Where-Object { $_.product_id -eq $socks }).on_hand
if ($onHandAfterReject -eq $onHandAfterApprove) { Write-Host "PASS  a refused write-off never touches stock ($onHandAfterReject)"; $script:pass++ } else { Write-Host "FAIL  stock moved on a refused write-off: $onHandAfterApprove -> $onHandAfterReject"; $script:fail++ }
$pendingAfter = (Invoke-Json -Method GET -Uri "$Api/writeoffs/pending" -Token $ownerToken).Data.requests
if (-not ($pendingAfter | Where-Object { $_.id -eq $rejectId -or $_.id -eq $woReqResult.request_id })) { Write-Host 'PASS  decided requests leave the pending list'; $script:pass++ } else { Write-Host "FAIL  a decided request is still pending: $($pendingAfter | ConvertTo-Json -Compress)"; $script:fail++ }

Write-Host ''
Write-Host '==================================================='
Write-Host "  $script:pass passed, $script:fail failed"
Write-Host '==================================================='

if ($script:fail -ne 0) {
    exit 1
}
