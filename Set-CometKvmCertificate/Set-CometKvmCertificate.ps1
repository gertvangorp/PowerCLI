<#
.SYNOPSIS
  Put an AD CS signed certificate on GL.iNet Comet KVMs - PowerShell 7 edition.

.DESCRIPTION
  Runs on a Windows admin host on the management network (jump host / admin workstation), domain-joined
  or not, NOT on the Comet. Per Comet:
    RSA key + CSR (SAN = FQDN, short name, IP)
    -> AD CS Web Enrollment with an AD account (NTLM; asked once for all Comets),
       or certreq (Kerberos) when the host is domain-joined (-Enroll CertReq)
    -> key match / SAN / EKU / chain checks
    -> backup of the current Comet certificate over SSH
    -> install in /etc/kvmd/user/ssl, reload kvmd-nginx
    -> verify fingerprint + served chain + hostname on :443
    -> automatic rollback when the Comet does not present the new certificate.

  Private keys are stored DPAPI-encrypted (current user) in %LOCALAPPDATA%\comet-cert\<fqdn>\ and are only
  decrypted in memory to push them to the Comet (or to a file with 'export' for the web UI upload).

.EXAMPLE
  .\Set-CometKvmCertificate.ps1 auto kvm01.corp.local, kvm02.corp.local, kvm03.corp.local
.EXAMPLE
  .\Set-CometKvmCertificate.ps1 fetch kvm01.corp.local -RequestId 123        # pending request was approved
.EXAMPLE
  .\Set-CometKvmCertificate.ps1 csr kvm01.corp.local                         # manual: prints the CSR
  .\Set-CometKvmCertificate.ps1 import kvm01.corp.local -CertFile kvm01.cer -ChainFile ca-chain.p7b
.EXAMPLE
  .\Set-CometKvmCertificate.ps1 show kvm01.corp.local, kvm02.corp.local
.EXAMPLE
  .\Set-CometKvmCertificate.ps1 auto kvm01.corp.local -NoPush; .\Set-CometKvmCertificate.ps1 export kvm01.corp.local   # web UI upload
.EXAMPLE
  .\Set-CometKvmCertificate.ps1 auto kvm01.corp.local -NewKey                # renewal with key rotation
.EXAMPLE
  .\Set-CometKvmCertificate.ps1 rollback kvm01.corp.local [-Original]
.EXAMPLE
  .\Set-CometKvmCertificate.ps1 auto kvm01.corp.local -CAScheme http          # /certsrv only bound on HTTP
.EXAMPLE
  .\Set-CometKvmCertificate.ps1 auto kvm01.corp.local -SkipCaCheck            # CA web server cert not trusted yet (first run)
.EXAMPLE
  .\Set-CometKvmCertificate.ps1 auto kvm01.corp.local -Enroll CertReq         # domain-joined host: Kerberos, no password
.NOTES
    Name        : Set-CometKvmCertificate.ps1
    Version     : 1.0
    Date        : 2026-12-07
    Author      : Gert (https://www.v-consult.be)
    Repository  : https://github.com/gertvangorp/PowerCLI
    Requires    : PowerShell 7.4+ on Windows, the OpenSSH client, GL.iNet Comet firmware 1.8.0 or later.
    License     : provided as is, without warranty. Test on one Comet first.

    -Confirm:$false skips the confirmation per Comet. A bash version (comet-cert.sh) is in the same folder.

    Version history
    1.0  2026-12-07  First public version.
#>
#Requires -Version 7.4
using namespace System.Security.Cryptography
using namespace System.Security.Cryptography.X509Certificates

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Position = 0)]
    [ValidateSet('auto', 'csr', 'fetch', 'import', 'push', 'show', 'rollback', 'export')]
    [string]$Action,

    [Parameter(Position = 1)]
    [string[]]$Comet,

    [string]$RequestId,
    [string]$CertFile,
    [string]$ChainFile,
    [string]$RootCA,

    [ValidateSet('CertReq', 'Web')]
    [string]$Enroll = 'Web',
    [string]$CAConfig,                                  # "ca01.corp.local\<CA name>" - found in AD when empty
    [string]$CAHost = 'ca01.corp.local',
    [ValidateSet('https', 'http')]
    [string]$CAScheme = 'https',
    [string]$Template = 'WebServer',                    # template NAME, not display name
    [pscredential]$Credential,                          # Web enrollment: user@corp.local - prompted once when omitted
    [switch]$SkipCaCheck,                               # don't validate the CA web server certificate (compare fingerprints!)

    [ValidateSet(2048, 3072, 4096)]
    [int]$KeySize = 2048,
    [switch]$NewKey,
    [switch]$NoIP,
    [string[]]$ExtraSans = @(),
    [string]$Organization = 'Lab',                      # O= in the certificate subject

    [string]$SshUser = 'root',
    [string]$SshKey,
    [string]$CometSslDir = '/etc/kvmd/user/ssl',

    [switch]$NoPush,
    [switch]$Original,
    [int]$WarnDays = 30,
    [string]$WorkDir = (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'comet-cert')
)

Set-StrictMode -Version 3
$ErrorActionPreference = 'Stop'
$script:EkuServerAuth = '1.3.6.1.5.5.7.3.1'
$script:Cmdlet = Get-Variable -Name PSCmdlet -ValueOnly -ErrorAction SilentlyContinue   # for -WhatIf / -Confirm

# ---------------------------------------------------------------- helpers
function Write-Step([string]$Text) { Write-Host '==> ' -ForegroundColor Green -NoNewline; Write-Host $Text }
function Write-Fail([string]$Text) { Write-Host "ERROR: $Text" -ForegroundColor Red }
function Get-Fp([X509Certificate2]$Cert) {
    ($Cert.GetCertHash([HashAlgorithmName]::SHA256) | ForEach-Object { $_.ToString('X2') }) -join ':'
}
function Get-Pem([X509Certificate2[]]$Certs) {
    (($Certs | ForEach-Object { $_.ExportCertificatePem() }) -join "`n") + "`n"
}
function Write-Text([string]$Path, [string]$Text) {
    [IO.File]::WriteAllText($Path, ($Text -replace "`r`n", "`n"))      # UTF-8 without BOM, LF
}
function Protect-Text {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingConvertToSecureStringWithPlainText', '', Justification = 'Encrypts a private key file with DPAPI; the plain text is the key itself, not a password from the user')]
    param([string]$Text, [string]$Path)
    # DPAPI (CurrentUser): only this Windows account on this machine can decrypt it
    $enc = ConvertTo-SecureString -String $Text -AsPlainText -Force | ConvertFrom-SecureString
    Set-Content -LiteralPath $Path -Value $enc -NoNewline -Encoding ascii
}
function Unprotect-Text([string]$Path) {
    (Get-Content -LiteralPath $Path -Raw).Trim() | ConvertTo-SecureString | ConvertFrom-SecureString -AsPlainText
}
function Get-CtxPath($Ctx, [string]$Name) { Join-Path $Ctx.Dir $Name }
function Confirm-Change([string]$Target, [string]$What) {
    if ($script:Cmdlet) { return $script:Cmdlet.ShouldProcess($Target, $What) }
    $true
}

# ---------------------------------------------------------------- per-Comet context
function New-CometContext([string]$Name) {
    $fqdn = $Name.Trim().ToLowerInvariant().TrimEnd('.')
    if ($fqdn -notmatch '\.') { throw "'$Name' is not an FQDN - use e.g. kvm01.corp.local" }
    $ip = $null
    try { $ip = [Net.Dns]::GetHostAddresses($fqdn) | Where-Object AddressFamily -EQ 'InterNetwork' | Select-Object -First 1 } catch { }
    if (-not $ip) { throw "$fqdn does not resolve - create the DNS A + PTR record on the CA first" }
    $ptr = $null
    try { $ptr = [Net.Dns]::GetHostEntry($ip).HostName.ToLowerInvariant().TrimEnd('.') } catch { }
    if ($ptr -ne $fqdn) { Write-Warning "PTR for $ip is '$ptr', expected $fqdn" }
    $dir = Join-Path $WorkDir $fqdn
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    [pscustomobject]@{ Fqdn = $fqdn; Short = $fqdn.Split('.')[0]; Ip = $ip; Dir = $dir }
}

# ---------------------------------------------------------------- key + CSR
function Get-CometKey($Ctx, [switch]$Create) {
    $f = Get-CtxPath $Ctx 'server.key.dpapi'
    if ((Test-Path $f) -and -not ($Create -and $NewKey)) {
        if ($Create) { Write-Step "$($Ctx.Fqdn): re-using the existing key (-NewKey rotates it)" }
        $rsa = [RSA]::Create(); $rsa.ImportFromPem((Unprotect-Text $f)); return $rsa
    }
    if (-not $Create) { throw "no key for $($Ctx.Fqdn) - the certificate must belong to a CSR made by 'csr' or 'auto'" }
    Write-Step "$($Ctx.Fqdn): generating RSA $KeySize key"
    $rsa = [RSA]::Create($KeySize)
    Protect-Text $rsa.ExportPkcs8PrivateKeyPem() $f
    return $rsa
}
function New-CometCsr($Ctx) {
    $rsa = Get-CometKey $Ctx -Create
    $dn = [X500DistinguishedNameBuilder]::new()
    $dn.AddOrganizationName($Organization); $dn.AddCommonName($Ctx.Fqdn)
    $req = [CertificateRequest]::new($dn.Build(), $rsa, [HashAlgorithmName]::SHA256, [RSASignaturePadding]::Pkcs1)
    $san = [SubjectAlternativeNameBuilder]::new()
    $names = @($Ctx.Fqdn, $Ctx.Short) + @($ExtraSans -split ',' | Where-Object { $_ })
    foreach ($n in $names) { $san.AddDnsName($n.Trim()) }
    if (-not $NoIP) { $san.AddIpAddress($Ctx.Ip) }
    $req.CertificateExtensions.Add($san.Build())
    $req.CertificateExtensions.Add([X509KeyUsageExtension]::new(
            [X509KeyUsageFlags]::DigitalSignature -bor [X509KeyUsageFlags]::KeyEncipherment, $true))
    $eku = [OidCollection]::new(); [void]$eku.Add([Oid]::new($script:EkuServerAuth))
    $req.CertificateExtensions.Add([X509EnhancedKeyUsageExtension]::new($eku, $false))
    Write-Text (Get-CtxPath $Ctx 'server.csr') ($req.CreateSigningRequestPem() + "`n")
    $sanText = ($names + $(if (-not $NoIP) { "IP:$($Ctx.Ip)" })) -join ', '
    Write-Step "$($Ctx.Fqdn): CSR $(Get-CtxPath $Ctx 'server.csr')  SAN: $sanText"
}

# ---------------------------------------------------------------- enrollment
function Get-CAConfig {
    if ($CAConfig) { return $CAConfig }
    $cfgNc = ([adsi]'LDAP://RootDSE').configurationNamingContext
    $base = [adsi]"LDAP://CN=Enrollment Services,CN=Public Key Services,CN=Services,$cfgNc"
    $cas = [DirectoryServices.DirectorySearcher]::new($base, '(objectClass=pKIEnrollmentService)').FindAll() |
        ForEach-Object { '{0}\{1}' -f $_.Properties['dnshostname'][0], $_.Properties['cn'][0] }
    $pick = @($cas | Where-Object { $_ -like "$CAHost\*" })
    if ($pick.Count -eq 1) { $script:CAConfig = $pick[0]; return $pick[0] }
    if (@($cas).Count -eq 1) { $script:CAConfig = @($cas)[0]; return @($cas)[0] }
    throw "cannot choose an enterprise CA ($(@($cas) -join '; ')) - pass -CAConfig 'host\CA name'"
}
function Request-CometCert($Ctx, [string]$Id) {
    $csr = Get-CtxPath $Ctx 'server.csr'; $cer = Get-CtxPath $Ctx 'cert.cer'; $p7b = Get-CtxPath $Ctx 'chain.p7b'
    Remove-Item -Path (Get-CtxPath $Ctx 'chain.*'), $cer -ErrorAction SilentlyContinue
    $how = "$PSCommandPath fetch $($Ctx.Fqdn) -RequestId"

    if ($Enroll -eq 'CertReq') {
        $cfg = Get-CAConfig
        if ($Id) {
            $out = & certreq.exe -q -f -retrieve -config $cfg $Id $cer $p7b 2>&1
        } else {
            Write-Step "$($Ctx.Fqdn): submitting to $cfg (template $Template, Kerberos)"
            $out = & certreq.exe -q -f -submit -config $cfg -attrib "CertificateTemplate:$Template" $csr $cer $p7b 2>&1
        }
        $text = ($out | Out-String).Trim()
        $rid = if ($text -match 'RequestId:\s*"?(\d+)') { $Matches[1] } else { $Id }
        if (-not (Test-Path $cer)) {
            if ($text -match '(?i)pending|taken under submission') { throw "request $rid is PENDING - approve it on the CA, then: $how $rid" }
            throw "CA did not issue the certificate (template NAME published? Enroll permission? Supply in the request?)`n$text"
        }
    } else {
        $base = "${CAScheme}://$CAHost/certsrv"
        if (-not $script:Credential) {
            $script:Credential = Get-Credential -Message "AD account for $CAHost (user@corp.local)"
        }
        $iw = @{ UseBasicParsing = $true; Credential = $script:Credential }
        if ($CAScheme -eq 'http') { $iw.AllowUnencryptedAuthentication = $true }
        if ($CAScheme -eq 'https' -and $SkipCaCheck) {
            $iw.SkipCertificateCheck = $true
            Write-Warning 'CA web server not verified (-SkipCaCheck) - compare the root fingerprint printed below with the CA'
        }
        if (-not $Id) {
            Write-Step "$($Ctx.Fqdn): submitting to $base (template $Template)"
            $body = @{ Mode = 'newreq'; CertRequest = (Get-Content -Raw $csr); CertAttrib = "CertificateTemplate:$Template"
                       TargetStoreFlags = '0'; SaveCert = 'yes' }
            try { $r = Invoke-WebRequest @iw -Method Post -Uri "$base/certfnsh.asp" -Body $body }
            catch {
                $m = $_.Exception.Message
                if ($m -match '(?i)SSL|certificate|trust|remote certificate') { throw "CA web server certificate not trusted on this host - import the root CA first (see README) or rerun with -SkipCaCheck ($m)" }
                if ($m -match '401|Unauthorized') { throw "authentication failed - use user@corp.local, check Windows Authentication (NTLM) on CertSrv, or try -CAScheme http ($m)" }
                throw
            }
            if ($r.Content -match 'certnew\.cer\?ReqID=(\d+)') { $Id = $Matches[1] }
            elseif ($r.Content -match '(?i)Request Id is (\d+)') { throw "request $($Matches[1]) is PENDING - approve it on the CA, then: $how $($Matches[1]) -Enroll Web" }
            else { throw "CA did not issue the certificate:`n$(($r.Content -replace '<[^>]+>', ' ' -replace '\s+', ' ').Trim())" }
        }
        Invoke-WebRequest @iw -Uri "$base/certnew.cer?ReqID=$Id&Enc=b64" -OutFile $cer | Out-Null
        Invoke-WebRequest @iw -Uri "$base/certnew.p7b?ReqID=$Id&Enc=b64" -OutFile $p7b | Out-Null
        $rid = $Id
    }
    Set-Content -LiteralPath (Get-CtxPath $Ctx 'reqid') -Value $rid
    Write-Step "$($Ctx.Fqdn): issued, request ID $rid"
}

# ---------------------------------------------------------------- bundle building
function Read-Certs([string]$Path) {
    # PEM (any label, incl. AD CS b64 p7b), PKCS#7 DER, DER cert, or bare base64 -> certificates
    $col = [X509Certificate2Collection]::new()
    $raw = [IO.File]::ReadAllBytes($Path)
    $txt = [Text.Encoding]::ASCII.GetString($raw)
    $blocks = [regex]::Matches($txt, '-----BEGIN [A-Z0-9 #]+-----(.+?)-----END [A-Z0-9 #]+-----', 'Singleline')
    try {
        if ($blocks.Count) {
            foreach ($b in $blocks) { $col.Import([Convert]::FromBase64String(($b.Groups[1].Value -replace '\s', ''))) }
        } elseif ($txt -match '^[A-Za-z0-9+/=\s]+$') {
            $col.Import([Convert]::FromBase64String(($txt -replace '\s', '')))
        } else {
            $col.Import($raw)
        }
    } catch { throw "cannot parse $Path : $($_.Exception.Message)" }
    @($col)
}
function Build-CometBundle($Ctx) {
    $files = @(Get-CtxPath $Ctx 'cert.cer') + @(Get-ChildItem -Path $Ctx.Dir -Filter 'chain.*' | ForEach-Object FullName)
    if ($RootCA) { $files += (Resolve-Path $RootCA).Path }
    $all = @{}
    foreach ($f in $files) { foreach ($c in Read-Certs $f) { $all[$c.Thumbprint] = $c } }

    $rsa = Get-CometKey $Ctx
    $spki = [Convert]::ToBase64String($rsa.ExportSubjectPublicKeyInfo())
    $leaf = $all.Values | Where-Object { [Convert]::ToBase64String($_.PublicKey.ExportSubjectPublicKeyInfo()) -eq $spki } | Select-Object -First 1
    if (-not $leaf) { throw "no certificate matches the private key of $($Ctx.Fqdn) (key rotated after the CSR?)" }

    $others = @($all.Values | Where-Object Thumbprint -NE $leaf.Thumbprint)
    $roots = @($others | Where-Object { $_.Subject -eq $_.Issuer })
    $ch = [X509Chain]::new(); $p = $ch.ChainPolicy
    $p.RevocationMode = [X509RevocationMode]::NoCheck
    foreach ($c in $others) { [void]$p.ExtraStore.Add($c) }
    if ($roots.Count) {
        $p.TrustMode = [X509ChainTrustMode]::CustomRootTrust
        foreach ($r in $roots) { [void]$p.CustomTrustStore.Add($r) }
    }   # else: Windows trust store (only works when the root CA is already trusted on this host)
    if (-not $ch.Build($leaf)) {
        throw "chain does not verify ($(($ch.ChainStatus | ForEach-Object Status) -join ', ')) - if the root is missing: on the CA certutil -ca.cert root.cer, then -RootCA root.cer"
    }
    $els = @($ch.ChainElements | ForEach-Object Certificate)
    $root = $els[-1]
    if ($els.Count -lt 2 -or $root.Subject -ne $root.Issuer) { throw "root CA not found - pass -RootCA root.cer (certutil -ca.cert root.cer on the CA)" }
    $inter = @(if ($els.Count -gt 2) { $els[1..($els.Count - 2)] })      # @() keeps a single intermediate an array

    # nginx on the Comet: leaf first, then intermediates. Never the root.
    Write-Text (Get-CtxPath $Ctx 'leaf.pem') (Get-Pem $leaf)
    Write-Text (Get-CtxPath $Ctx 'server.crt') (Get-Pem (@($leaf) + $inter))
    Write-Text (Get-CtxPath $Ctx 'ca-chain.pem') (Get-Pem ($inter + @($root)))
    Write-Text (Get-CtxPath $Ctx 'root.pem') (Get-Pem $root)
    [IO.File]::WriteAllBytes((Get-CtxPath $Ctx 'root.cer'), $root.RawData)        # DER, for Import-Certificate
    [pscustomobject]@{ Leaf = $leaf; Intermediates = $inter; Root = $root }
}
function Test-CometBundle($Ctx, $B) {
    Write-Step "$($Ctx.Fqdn): checking certificate"
    $l = $B.Leaf
    Write-Host "    subject : $($l.Subject)"
    Write-Host "    issuer  : $($l.Issuer)"
    Write-Host "    expires : $($l.NotAfter.ToString('yyyy-MM-dd'))"
    $san = $l.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.17' }
    Write-Host "    SAN     : $(if ($san) { $san.Format($false) })"
    if (-not $l.MatchesHostname($Ctx.Fqdn, $false, $false)) { throw "SAN does not contain $($Ctx.Fqdn) (template must accept 'Supply in the request')" }
    $eku = $l.Extensions | Where-Object { $_ -is [X509EnhancedKeyUsageExtension] }
    if (-not ($eku -and ($eku.EnhancedKeyUsages | Where-Object Value -EQ $script:EkuServerAuth))) { throw 'no Server Authentication EKU - check the template' }
    if ($l.SignatureAlgorithm.Value -eq '1.2.840.113549.1.1.5') { Write-Warning 'certificate signed with SHA-1 - fix the CA hash algorithm' }
    if ($l.NotAfter -lt (Get-Date).AddDays($WarnDays)) { Write-Warning "certificate expires within $WarnDays days" }
    Write-Host "    chain   : OK ($($B.Intermediates.Count) intermediate(s))"
    Write-Host "    Root CA : $($B.Root.Subject)"
    Write-Host "    Root CA SHA-256: $(Get-Fp $B.Root)"
    Write-Host '    -> compare on the CA:  certutil -ca.cert root.cer ; certutil -hashfile root.cer SHA256'
}

# ---------------------------------------------------------------- TLS check against the Comet
function Get-CometTls($Ctx, [X509Certificate2]$Root, [string]$ConnectTo = $Ctx.Fqdn, [int]$Port = 443) {
    $tcp = [Net.Sockets.TcpClient]::new()
    try {
        if (-not $tcp.ConnectAsync($ConnectTo, $Port).Wait(8000)) { return $null }
        $sent = [Collections.Generic.List[X509Certificate2]]::new()
        $cb = [Net.Security.RemoteCertificateValidationCallback]({
                param($s, $cert, $chain, $errors)
                # .NET puts the certificates the server sent into ExtraStore
                if ($chain) { foreach ($x in $chain.ChainPolicy.ExtraStore) { $sent.Add([X509Certificate2]::new($x)) } }
                $true
            }.GetNewClosure())
        $ssl = [Net.Security.SslStream]::new($tcp.GetStream(), $false, $cb)
        $ssl.ReadTimeout = 8000; $ssl.WriteTimeout = 8000
        $ssl.AuthenticateAsClient($Ctx.Fqdn)
        $leaf = [X509Certificate2]::new($ssl.RemoteCertificate)
        $extra = @($sent | Where-Object Thumbprint -NE $leaf.Thumbprint)

        $ch = [X509Chain]::new(); $p = $ch.ChainPolicy
        $p.RevocationMode = [X509RevocationMode]::NoCheck
        $p.DisableCertificateDownloads = $true
        foreach ($c in $extra) { [void]$p.ExtraStore.Add($c) }
        if ($Root) { $p.TrustMode = [X509ChainTrustMode]::CustomRootTrust; [void]$p.CustomTrustStore.Add($Root) }
        $ok = $ch.Build($leaf)
        [pscustomobject]@{
            Leaf     = $leaf
            Sent     = $extra.Count
            ChainOk  = $ok
            Status   = (@($ch.ChainStatus | ForEach-Object Status) -join ', ')
            NameOk   = $leaf.MatchesHostname($Ctx.Fqdn, $false, $false)
        }
    } catch { return $null } finally { $tcp.Dispose() }
}

# ---------------------------------------------------------------- SSH to the Comet
function Invoke-CometSsh($Ctx, [string]$Command, [string]$Stdin) {
    $a = @('-o', 'StrictHostKeyChecking=accept-new', '-o', 'ConnectTimeout=10', '-o', 'LogLevel=ERROR')
    if ($SshKey) { $a += @('-i', $SshKey) }
    $a += @("$SshUser@$($Ctx.Fqdn)", $Command)
    if ($PSBoundParameters.ContainsKey('Stdin')) { $out = $Stdin | & ssh @a } else { $out = & ssh @a }
    if ($LASTEXITCODE -ne 0) { throw "ssh $SshUser@$($Ctx.Fqdn) failed (exit $LASTEXITCODE)" }
    , @($out)
}
function Get-InstallScript([string]$Crt, [string]$Key) {
    # sent on stdin to 'sh -s': no quoting problems, the key never appears on a command line
    $t = @'
set -e
D=__DIR__
umask 077
T=$D/.upload.$$
cat > $T <<'@@EOF@@'
__CRT__
@@KEY@@
__KEY__
@@EOF@@
tr -d '\r' < $T > $T.lf
sed '/^@@KEY@@$/,$d' $T.lf > $D/server.crt.new
sed '1,/^@@KEY@@$/d' $T.lf > $D/server.key.new
rm -f $T $T.lf
grep -q 'BEGIN CERTIFICATE' $D/server.crt.new
grep -q 'PRIVATE KEY' $D/server.key.new
chmod 644 $D/server.crt.new
chmod 600 $D/server.key.new
mv -f $D/server.crt.new $D/server.crt
mv -f $D/server.key.new $D/server.key
set +e
for s in /etc/init.d/S*kvmd-nginx*; do
  if [ -x "$s" ]; then "$s" reload >/dev/null 2>&1 || "$s" restart >/dev/null 2>&1; echo RELOAD-OK; exit 0; fi
done
if command -v systemctl >/dev/null 2>&1 && systemctl restart kvmd-nginx >/dev/null 2>&1; then echo RELOAD-OK; exit 0; fi
killall -HUP nginx >/dev/null 2>&1 && echo RELOAD-OK
exit 0
# end
'@
    $t = $t -replace "`r`n", "`n"
    $t.Replace('__DIR__', $CometSslDir).Replace('__CRT__', $Crt.Trim()).Replace('__KEY__', $Key.Trim())
}
function Install-CometFiles($Ctx, [string]$Crt, [string]$Key) {
    $out = Invoke-CometSsh $Ctx 'sh -s' (Get-InstallScript $Crt $Key)
    if (-not ($out -contains 'RELOAD-OK')) { Write-Warning "$($Ctx.Fqdn): nginx reload not confirmed" }
    Start-Sleep -Seconds 4
}
function Backup-Comet($Ctx) {
    $d = $CometSslDir
    try { $out = Invoke-CometSsh $Ctx "test -f $d/server.crt && cat $d/server.crt && echo @@KEY@@ && cat $d/server.key" }
    catch { throw "$_ - is $d/server.crt there? (firmware older than 1.8: upgrade the Comet first)" }
    $text = ($out -join "`n")
    $i = $text.IndexOf('@@KEY@@')
    if ($i -lt 0) { throw "unexpected output while backing up $($Ctx.Fqdn)" }
    $bk = Get-CtxPath $Ctx ('backup-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
    New-Item -ItemType Directory -Path $bk | Out-Null
    Write-Text (Join-Path $bk 'server.crt') ($text.Substring(0, $i).Trim() + "`n")
    Protect-Text ($text.Substring($i + 7).Trim() + "`n") (Join-Path $bk 'server.key.dpapi')
    $orig = Get-CtxPath $Ctx 'backup-original'
    if (-not (Test-Path $orig)) { Copy-Item -Recurse $bk $orig }       # the factory set, kept once
    Set-Content -LiteralPath (Get-CtxPath $Ctx 'backup-latest.txt') -Value $bk
    Write-Step "$($Ctx.Fqdn): current Comet certificate saved in $bk"
    $bk
}

# ---------------------------------------------------------------- actions per Comet
function Publish-Comet($Ctx) {
    $crtFile = Get-CtxPath $Ctx 'server.crt'
    if (-not (Test-Path $crtFile)) { throw "nothing built for $($Ctx.Fqdn) yet - run auto/fetch/import first" }
    if ($NoPush) { Export-CometFiles $Ctx; return }
    if (-not (Confirm-Change $Ctx.Fqdn 'Install the new certificate and reload the Comet web server')) { return }

    $crt = Get-Content -Raw $crtFile
    $key = Unprotect-Text (Get-CtxPath $Ctx 'server.key.dpapi')
    $leaf = [X509Certificate2]::CreateFromPem((Get-Content -Raw (Get-CtxPath $Ctx 'leaf.pem')))
    $root = [X509Certificate2]::CreateFromPem((Get-Content -Raw (Get-CtxPath $Ctx 'root.pem')))
    $expected = ([regex]::Matches($crt, 'BEGIN CERTIFICATE')).Count - 1

    Write-Step "$($Ctx.Fqdn): connecting as $SshUser over SSH"
    $bk = Backup-Comet $Ctx
    Install-CometFiles $Ctx $crt $key
    $t = Get-CometTls $Ctx $root
    $ok = $t -and $t.Leaf.Thumbprint -eq $leaf.Thumbprint -and $t.ChainOk -and $t.NameOk -and
          -not ($t.Sent -gt 0 -and $t.Sent -lt $expected)
    if ($ok) {
        if ($t.Sent -eq 0 -and $expected -gt 0) { Write-Warning "$($Ctx.Fqdn): could not confirm that the intermediates are served - check in a browser" }
        Write-Step "$($Ctx.Fqdn): new certificate active, chain + hostname verify OK"
        return
    }
    $why = if (-not $t) { 'no TLS answer on 443' }
           elseif ($t.Leaf.Thumbprint -ne $leaf.Thumbprint) { "presents another certificate ($(Get-Fp $t.Leaf))" }
           elseif (-not $t.NameOk) { 'hostname does not match the SAN' }
           elseif (-not $t.ChainOk) { "chain: $($t.Status)" }
           else { "only $($t.Sent) of $expected intermediate(s) served" }
    Write-Warning "$($Ctx.Fqdn): $why - rolling back"
    Install-CometFiles $Ctx (Get-Content -Raw (Join-Path $bk 'server.crt')) (Unprotect-Text (Join-Path $bk 'server.key.dpapi'))
    throw "$($Ctx.Fqdn): rolled back to the previous certificate"
}
function Show-Comet($Ctx) {
    $rootFile = Get-CtxPath $Ctx 'root.pem'
    $root = if (Test-Path $rootFile) { [X509Certificate2]::CreateFromPem((Get-Content -Raw $rootFile)) } else { $null }
    $t = Get-CometTls $Ctx $root
    if (-not $t) { Write-Warning "$($Ctx.Fqdn): no TLS answer on 443"; return }
    $san = $t.Leaf.Extensions | Where-Object { $_.Oid.Value -eq '2.5.29.17' }
    $days = [int]($t.Leaf.NotAfter - (Get-Date)).TotalDays
    Write-Host "  $($Ctx.Fqdn)"
    Write-Host "    subject  : $($t.Leaf.Subject)"
    Write-Host "    issuer   : $($t.Leaf.Issuer)"
    Write-Host "    SAN      : $(if ($san) { $san.Format($false) })"
    Write-Host "    expires  : $($t.Leaf.NotAfter.ToString('yyyy-MM-dd')) ($days days)" -ForegroundColor $(if ($days -lt $WarnDays) { 'Yellow' } else { 'Gray' })
    Write-Host "    verify   : chain $(if ($t.ChainOk) { 'OK' } else { "FAIL ($($t.Status))" }), hostname $(if ($t.NameOk) { 'OK' } else { 'FAIL' }), $($t.Sent) intermediate(s) served  [$(if ($root) { 'root CA from this tool' } else { 'Windows trust store' })]"
    $leafFile = Get-CtxPath $Ctx 'leaf.pem'
    if (Test-Path $leafFile) {
        $mine = [X509Certificate2]::CreateFromPem((Get-Content -Raw $leafFile))
        Write-Host "    built here: $(if ($mine.Thumbprint -eq $t.Leaf.Thumbprint) { 'matches' } else { "DIFFERENT - run: $PSCommandPath push $($Ctx.Fqdn)" })"
    }
}
function Export-CometFiles($Ctx) {
    $out = Get-CtxPath $Ctx 'export'
    New-Item -ItemType Directory -Force -Path $out | Out-Null
    Copy-Item (Get-CtxPath $Ctx 'server.crt') (Join-Path $out 'server.crt') -Force
    Write-Text (Join-Path $out 'server.key') (Unprotect-Text (Get-CtxPath $Ctx 'server.key.dpapi'))
    Write-Host @"
  Web UI upload for $($Ctx.Fqdn) (shield icon -> Security -> TLS Certificate -> Custom Certificate):
    Certificate : $out\server.crt   (leaf + intermediates, PEM)
    Private key : $out\server.key   (PEM, UNENCRYPTED)
  Delete the key afterwards:  Remove-Item '$out\server.key'
  Then check:                 $PSCommandPath show $($Ctx.Fqdn)
"@
}
function Restore-Comet($Ctx) {
    $bk = if ($Original) { Get-CtxPath $Ctx 'backup-original' }
          elseif (Test-Path (Get-CtxPath $Ctx 'backup-latest.txt')) { (Get-Content (Get-CtxPath $Ctx 'backup-latest.txt')).Trim() }
    if (-not $bk -or -not (Test-Path (Join-Path $bk 'server.crt'))) { throw "no backup for $($Ctx.Fqdn)" }
    if (-not (Confirm-Change $Ctx.Fqdn "Restore the certificate from $bk")) { return }
    Install-CometFiles $Ctx (Get-Content -Raw (Join-Path $bk 'server.crt')) (Unprotect-Text (Join-Path $bk 'server.key.dpapi'))
    Write-Step "$($Ctx.Fqdn): restored $bk"
    Show-Comet $Ctx
}
function Write-NextSteps {
    Write-Host @"

Next:
  - This (workgroup) host: trust the root CA once, as administrator - after comparing the fingerprint:
      Import-Certificate -FilePath '$WorkDir\<fqdn>\root.cer' -CertStoreLocation Cert:\LocalMachine\Root
    Browsers on this host then accept the Comets, and -SkipCaCheck is no longer needed.
  - After every Comet firmware upgrade: $PSCommandPath show <fqdn>   (re-push with: push <fqdn>)
"@
}

# ---------------------------------------------------------------- main
function Invoke-ForEachComet([scriptblock]$Body) {
    $failed = @()
    foreach ($n in $Comet) {
        try { & $Body (New-CometContext $n) }
        catch { Write-Fail "$n : $($_.Exception.Message)"; $failed += $n }
    }
    if ($failed) { throw "failed: $($failed -join ', ')" }
}
function Invoke-Main {
    Write-Host 'Set-CometKvmCertificate.ps1 version 1.0 (2026-12-07)' -ForegroundColor Cyan
    if (-not $Action) { Get-Help $PSCommandPath -Detailed; return }
    if (-not $IsWindows) { throw 'this script needs Windows (DPAPI key protection, certreq) - use comet-cert.sh on Linux' }
    if (-not $Comet) { throw "usage: $PSCommandPath $Action <comet-fqdn>[, <comet-fqdn> ...]" }
    if ($Action -in 'auto', 'fetch', 'import', 'push', 'rollback' -and -not $NoPush -and -not (Get-Command ssh -ErrorAction SilentlyContinue)) {
        throw 'OpenSSH client missing: Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0'
    }
    if ($Enroll -eq 'CertReq' -and $Action -in 'auto', 'fetch' -and -not $CAConfig -and
        -not (Get-CimInstance Win32_ComputerSystem).PartOfDomain) {
        throw "this host is not domain-joined: use the default -Enroll Web, or run under 'runas /netonly /user:AD\<admin> pwsh' with -CAConfig 'ca01.corp.local\<CA name>'"
    }
    New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
    $single = { if ($Comet.Count -ne 1) { throw "'$Action' takes exactly one Comet" } }

    switch ($Action) {
        'auto' {
            Invoke-ForEachComet { param($c) New-CometCsr $c; Request-CometCert $c; $b = Build-CometBundle $c; Test-CometBundle $c $b; Publish-Comet $c }
            Write-NextSteps
        }
        'fetch' {
            & $single; if (-not $RequestId) { throw 'fetch needs -RequestId' }
            Invoke-ForEachComet { param($c) Request-CometCert $c $RequestId; $b = Build-CometBundle $c; Test-CometBundle $c $b; Publish-Comet $c }
            Write-NextSteps
        }
        'csr' {
            & $single
            Invoke-ForEachComet {
                param($c) New-CometCsr $c
                Get-Content (Get-CtxPath $c 'server.csr')
                Write-Host "`nOn the CA: certreq -submit -attrib `"CertificateTemplate:$Template`" $($c.Short).csr $($c.Short).cer"
                Write-Host "Then:        $PSCommandPath import $($c.Fqdn) -CertFile $($c.Short).cer -ChainFile ca-chain.p7b"
            }
        }
        'import' {
            & $single; if (-not $CertFile -or -not (Test-Path $CertFile)) { throw 'import needs -CertFile <cert> [-ChainFile <p7b|pem>]' }
            Invoke-ForEachComet {
                param($c)
                if (-not (Test-Path (Get-CtxPath $c 'server.key.dpapi'))) { throw "no key for $($c.Fqdn) - the cert must belong to the CSR from 'csr'" }
                Remove-Item (Get-CtxPath $c 'chain.*') -ErrorAction SilentlyContinue
                Copy-Item $CertFile (Get-CtxPath $c 'cert.cer') -Force
                if ($ChainFile) { Copy-Item $ChainFile (Get-CtxPath $c ('chain' + [IO.Path]::GetExtension($ChainFile))) -Force }
                $b = Build-CometBundle $c; Test-CometBundle $c $b; Publish-Comet $c
            }
            Write-NextSteps
        }
        'push'     { Invoke-ForEachComet { param($c) Publish-Comet $c } }
        'show'     { Invoke-ForEachComet { param($c) Show-Comet $c } }
        'export'   { Invoke-ForEachComet { param($c) Export-CometFiles $c } }
        'rollback' { & $single; Invoke-ForEachComet { param($c) Restore-Comet $c } }
    }
}

if ($MyInvocation.InvocationName -ne '.') { Invoke-Main }
