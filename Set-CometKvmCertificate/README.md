# Set-CometKvmCertificate

Replaces the self-signed certificate on **GL.iNet Comet KVMs** with a certificate from your own **Active Directory
Certificate Services (AD CS)** root CA, so browsers and scripts can open the KVM console without a certificate
warning. Background and the manual steps: [Comet KVM certificate from your own root CA](https://www.v-consult.be/?p=225).

Per Comet the script:

1. creates an RSA 2048 key and a request, with the FQDN, the short name and the IP in the Subject Alternative Names (plus any `-ExtraSans`);
2. submits it to AD CS Web Enrollment (`/certsrv`, template `WebServer`), asking for your AD account once for all Comets;
3. checks key match, SAN, EKU and the full chain, and prints the root CA fingerprint so you can compare it with the CA;
4. backs up the certificate that's on the Comet now (the first run also keeps the factory set);
5. installs leaf + intermediates and the key in `/etc/kvmd/user/ssl` over SSH and reloads the web server;
6. connects to port 443 and checks fingerprint, served chain and hostname. If anything is off, it **rolls back automatically**.

```mermaid
flowchart TD
  a["Back up the current server.crt / server.key"] --> b["Write the new files, key 0600"]
  b --> c["Reload kvmd-nginx"]
  c --> d{"Does 443 present the new fingerprint,<br/>full chain and a matching hostname?"}
  d -- yes --> e["Done"]
  d -- no --> f["Automatic rollback to the backup"]
```

**This script changes the Comet's configuration.** Run it on one Comet first and check it with `show`.

## Requirements

- Windows with **PowerShell 7.4+** and the OpenSSH client (`Get-WindowsCapability -Online -Name OpenSSH.Client*`). The machine doesn't have to be in the domain.
- Comet firmware **1.8.0 or later** (custom TLS certificates). 1.7.2 and later also fix CVE-2026-32293.
- A DNS A and PTR record for every Comet.
- AD CS with Web Enrollment and the `WebServer` template (subject supplied in the request), and an account with *Enroll* on it.
- SSH to the Comet as root. A key saves three password prompts per Comet (Windows has no `ssh-copy-id`):

  ```powershell
  ssh-keygen -t ed25519
  Get-Content $env:USERPROFILE\.ssh\id_ed25519.pub | ssh root@kvm01.corp.local "mkdir -p ~/.ssh && cat >> ~/.ssh/authorized_keys"
  ```

- Ideally the root CA is already trusted on this machine (GPO, or `Import-Certificate -CertStoreLocation Cert:\LocalMachine\Root` after checking its fingerprint). Otherwise do the first run with `-SkipCaCheck`, compare the printed fingerprint and import the `root.cer` the script saves.

## Examples

```powershell
# One Comet, with an extra DNS alias in the SAN
.\Set-CometKvmCertificate.ps1 auto kvm01.corp.local -CAHost ca01.corp.local -ExtraSans kvm-host01.corp.local

# Check what the Comets present now
.\Set-CometKvmCertificate.ps1 show kvm01.corp.local, kvm02.corp.local

# Several Comets without a confirmation per Comet
.\Set-CometKvmCertificate.ps1 auto kvm01.corp.local, kvm02.corp.local -CAHost ca01.corp.local -Confirm:$false
```

## Actions

| Action | What it does |
|---|---|
| `auto` | Key + request, enrollment, checks, backup, install, verify (rollback on failure) |
| `csr` | Key + request only, for manual signing (`certreq -submit -attrib "CertificateTemplate:WebServer" kvm01.csr kvm01.cer`) |
| `import` | Install a manually signed certificate: `-CertFile kvm01.cer -ChainFile ca-chain.p7b` |
| `fetch` | A pending request was approved: `-RequestId 123` |
| `push` | Install the existing certificate again, for example after a firmware upgrade |
| `show` | What the Comet presents: subject, issuer, SAN, days left, chain and hostname check |
| `rollback` | Back to the certificate before the last push (`-Original` = factory set) |
| `export` | Write the key and certificate as files for the web UI upload (the key is unencrypted: delete it afterwards) |

## Parameters

| Parameter | Description |
|---|---|
| `-CAHost` | AD CS Web Enrollment server (FQDN) |
| `-CAScheme` | `https` (default) or `http` when `/certsrv` is only bound on HTTP |
| `-Template` | Template **name** (not display name). Default `WebServer` |
| `-Enroll` | `Web` (default, NTLM) or `CertReq` (Kerberos, domain-joined machine only) |
| `-Credential` | AD account for Web Enrollment. Asked once when omitted |
| `-ExtraSans` | Extra DNS names for the SAN |
| `-NoIP` | Leave the IP address out of the SAN |
| `-Organization` | O= in the subject. Default `Lab` |
| `-NewKey` | Renewal with a new key (recommended) |
| `-NoPush` | Build the files but don't touch the Comet |
| `-SshUser`, `-SshKey` | SSH account (default `root`) and key file |
| `-SkipCaCheck` | Don't validate the CA web server certificate. First run only |
| `-WarnDays` | `show` warns this many days before expiry. Default 30 |
| `-WhatIf` / `-Confirm` | Show what would change / ask per Comet |

Private keys are stored **DPAPI-encrypted** for your Windows account in `%LOCALAPPDATA%\comet-cert\<fqdn>\`. Only
the same account on the same machine can read them. Lose the machine and you simply renew with `-NewKey`.

## Linux

`comet-cert.sh` in this folder does the same on Linux (`openssl`, `curl`, `ssh`), as root. Settings are
environment variables (`CA_HOST`, `CA_TEMPLATE`, `EXTRA_SANS`, `NEW_KEY=yes`, `NO_PUSH=1`, ...); see the header.

```bash
sudo CA_HOST=ca01.corp.local comet-cert.sh auto kvm01.corp.local
sudo comet-cert.sh show kvm01.corp.local
```

## Web UI upload instead of SSH

Build with `-NoPush`, run `export`, then upload `server.crt` and `server.key` in the Comet web UI:

- firmware 1.10: gear icon → **Settings → Security → TLS Certificate → Custom**
- firmware 1.8–1.9: shield icon → **Security → TLS Certificate → Custom Certificate**

## Troubleshooting

| Symptom | Fix |
|---|---|
| 401 at `/certsrv` | Windows Authentication (NTLM) on CertSrv; use `user@domain`; try `-CAScheme http` |
| "CA did not issue" | Template name published on the CA, *Enroll* permission, subject *Supply in the request* |
| "root CA not found" | `certutil -ca.cert root.cer` on the CA, then `-RootCA root.cer` |
| "server.crt not found" | Firmware older than 1.8.0: upgrade the Comet first |
| Rolled back, chain failed | The Comet served no intermediates: re-run `fetch`/`import` with the full chain |
| Rolled back, hostname failed | The SAN lacks the name you connect to: add it with `-ExtraSans` |
| Browser still warns | The root CA isn't trusted on that client, or you used a name or IP that isn't in the SAN |
