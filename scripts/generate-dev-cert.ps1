param(
    [string]$PfxPath = "certs/server.pfx",
    [string]$PfxPass = "devpass",
    [string]$DnsName = "localhost"
)

# Ensure certs directory exists
$dir = Split-Path $PfxPath -Parent
if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }

Write-Host "Creating self-signed cert for $DnsName and exporting to $PfxPath"

# Create a self-signed certificate in the CurrentUser store
$cert = New-SelfSignedCertificate -DnsName $DnsName -CertStoreLocation Cert:\CurrentUser\My -NotAfter (Get-Date).AddYears(10)
if (-not $cert) { Write-Error "Failed to create certificate"; exit 1 }

# Export to PFX
$pfxSecure = ConvertTo-SecureString -String $PfxPass -Force -AsPlainText
Export-PfxCertificate -Cert $cert -FilePath $PfxPath -Password $pfxSecure -Force

Write-Host "Exported PFX to $PfxPath (password: $PfxPass)"
Write-Host "Note: certificate is installed into the CurrentUser\My store. To remove it later use Remove-Item -Path 'Cert:\CurrentUser\My\$($cert.Thumbprint)'"
