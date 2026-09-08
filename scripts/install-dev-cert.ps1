param(
    [string]$PfxPath = "certs/server.pfx",
    [string]$PfxPass = "devpass"
)

Write-Host "Importing $PfxPath into CurrentUser\Root (Trusted Root CA)"
$secure = ConvertTo-SecureString -String $PfxPass -AsPlainText -Force
try {
    # Import-PfxCertificate on some PowerShell versions doesn't support -Force.
    # Remove any existing certs for CN=localhost from the store first, then import.
    $existing = Get-ChildItem -Path Cert:\CurrentUser\Root | Where-Object { $_.Subject -match 'CN=localhost' }
    if ($existing) {
        Write-Host "Removing existing localhost cert(s) from CurrentUser\Root"
        foreach ($e in $existing) {
            try { Remove-Item -Path ("Cert:\CurrentUser\Root\" + $e.Thumbprint) -ErrorAction SilentlyContinue } catch { }
        }
    }

    $imported = Import-PfxCertificate -FilePath $PfxPath -CertStoreLocation Cert:\CurrentUser\Root -Password $secure -Exportable
    if ($null -ne $imported) {
        # Import-PfxCertificate may return an array; show thumbprints
        $thumbs = @()
        foreach ($c in $imported) { $thumbs += $c.Thumbprint }
        Write-Host "Imported cert thumbprint(s):" ($thumbs -join ', ')
    } else {
        Write-Host "Imported, but no object returned by Import-PfxCertificate"
    }
} catch {
    Write-Error "Failed to import PFX: $_"
    exit 1
}

Write-Host "Done. You may need to restart PowerShell sessions to pick up the trust."