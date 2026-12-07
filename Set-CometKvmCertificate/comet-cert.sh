#!/usr/bin/env bash
# comet-cert.sh - put an AD CS signed certificate on GL.iNet Comet KVMs
#
# Runs on a Linux admin host on the management network (for example a small Ubuntu VM or WSL),
# NOT on the Comet. Per Comet:
#   RSA key + CSR (SAN = FQDN, short name, IP) -> AD CS web enrollment (template WebServer)
#   -> chain/SAN/EKU checks -> backup of the current Comet cert over SSH
#   -> install in /etc/kvmd/user/ssl -> reload kvmd-nginx -> verify the new cert + chain on :443
#   -> automatic rollback when the Comet does not present the new certificate.
#
# Usage (as root):
#   ./comet-cert.sh auto   <fqdn> [<fqdn> ...]       request + install (AD credentials asked once)
#   ./comet-cert.sh csr    <fqdn>                    key + CSR only (manual signing on the CA)
#   ./comet-cert.sh fetch  <fqdn> <ReqID>            pending request was approved -> install
#   ./comet-cert.sh import <fqdn> <cert> [chain]     manually signed cert + chain (.p7b or .pem)
#   ./comet-cert.sh push   <fqdn> [<fqdn> ...]       re-install the existing cert (after a reset/upgrade)
#   ./comet-cert.sh show   <fqdn> [<fqdn> ...]       what the Comet presents, chain check, days left
#   ./comet-cert.sh rollback <fqdn>                  put back the cert that was there before the last push
#   ./comet-cert.sh files  <fqdn>                    paths to upload via the web UI instead of SSH
#
# Environment overrides:
#   CA_HOST=ca01.corp.local CA_SCHEME=https|http CA_TEMPLATE=WebServer CA_BUNDLE=<pem>
#   ROOT_CA=<pem> (if the chain lacks the root)  KEY_BITS=2048  NEW_KEY=no|yes (rotate key)
#   ORG=<organization in the subject>  INCLUDE_IP=yes|no  EXTRA_SANS="a.b,c.d"  COMET_USER=root  COMET_SSL=/etc/kvmd/user/ssl
#   NO_PUSH=1 (build only, for the web UI)  TRUST_LOCAL=yes|no  WARN_DAYS=30  YES=1  WORK=/root/comet-cert
set -euo pipefail

CA_HOST=${CA_HOST:-ca01.corp.local}
CA_SCHEME=${CA_SCHEME:-https}
CA_TEMPLATE=${CA_TEMPLATE:-WebServer}
CA_BUNDLE=${CA_BUNDLE:-}
CA_NAME=${CA_NAME:-corp-root-ca}
KEY_BITS=${KEY_BITS:-2048}
NEW_KEY=${NEW_KEY:-no}
INCLUDE_IP=${INCLUDE_IP:-yes}
EXTRA_SANS=${EXTRA_SANS:-}
ORG=${ORG:-Lab}
COMET_USER=${COMET_USER:-root}
COMET_SSL=${COMET_SSL:-/etc/kvmd/user/ssl}
TRUST_LOCAL=${TRUST_LOCAL:-yes}
WARN_DAYS=${WARN_DAYS:-30}
BASEWORK=${WORK:-/root/comet-cert}
BASE="$CA_SCHEME://$CA_HOST/certsrv"

c_g='\e[32m'; c_y='\e[33m'; c_r='\e[31m'; c_0='\e[0m'
log()  { echo -e "${c_g}==>${c_0} $*"; }
warn() { echo -e "${c_y}WARN:${c_0} $*" >&2; }
die()  { echo -e "${c_r}ERROR:${c_0} $*" >&2; exit 1; }
need_root() { [[ $EUID -eq 0 ]] || die "run as root (sudo -i)"; }
need_tools() { local t; for t in openssl curl ssh timeout getent; do command -v "$t" >/dev/null || die "missing tool: $t"; done; }
fp() { openssl x509 -noout -fingerprint -sha256 -in "$1" | cut -d= -f2; }
confirm() { [[ ${YES:-0} == 1 ]] && return 0; read -rp "$1 [y/N] " a; [[ $a =~ ^[Yy] ]]; }

# ---------------------------------------------------------------- per-Comet context
use_host() {
  FQDN=${1,,}
  [[ $FQDN == *.* ]] || die "'$1' is not an FQDN – use e.g. kvm01.corp.local"
  SHORT=${FQDN%%.*}
  W=$BASEWORK/$FQDN
  mkdir -p "$W"; chmod 700 "$BASEWORK" "$W"
  IP=${COMET_IP:-$(getent ahostsv4 "$FQDN" 2>/dev/null | awk 'NR==1{print $1}')}
  [[ -n $IP ]] || die "$FQDN does not resolve – create the DNS A + PTR record on the CA first"
  local ptr; ptr=$(getent hosts "$IP" 2>/dev/null | awk '{print tolower($2)}' | sed 's/\.$//')
  [[ $ptr == "$FQDN" ]] || warn "PTR for $IP is '${ptr:-missing}', expected $FQDN"
  SSH_OPTS=(-o ControlMaster=auto -o "ControlPath=$BASEWORK/.ssh-%C" -o ControlPersist=120
            -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)
}
cssh() { ssh "${SSH_OPTS[@]}" "$COMET_USER@$FQDN" "$@"; }

# ---------------------------------------------------------------- key + CSR
make_csr() {
  if [[ -s $W/server.key && $NEW_KEY != yes ]]; then
    log "$FQDN: re-using key $W/server.key (NEW_KEY=yes rotates it)"
  else
    log "$FQDN: generating RSA $KEY_BITS key"
    (umask 077; openssl genrsa -out "$W/server.key.new" "$KEY_BITS" 2>/dev/null)
    mv -f "$W/server.key.new" "$W/server.key"
  fi
  local san="DNS:$FQDN,DNS:$SHORT" n
  [[ $INCLUDE_IP == yes ]] && san+=",IP:$IP"
  for n in ${EXTRA_SANS//,/ }; do san+=",DNS:$n"; done
  openssl req -new -sha256 -key "$W/server.key" -subj "/CN=$FQDN/O=$ORG" \
    -addext "subjectAltName=$san" \
    -addext "keyUsage=critical,digitalSignature,keyEncipherment" \
    -addext "extendedKeyUsage=serverAuth" \
    -out "$W/server.csr"
  log "$FQDN: CSR $W/server.csr  SAN: $san"
}

# ---------------------------------------------------------------- AD CS web enrollment
ask_creds() {
  [[ -n ${ADUSER:-} ]] || read -rp "AD user for $CA_HOST (user@corp.local): " ADUSER
  [[ -n ${ADPASS:-} ]] || { read -rsp "Password: " ADPASS; echo; }
}
curl_ca() {   # credentials via stdin, never on the command line / in ps
  local tls=(); [[ $CA_SCHEME == https ]] && { if [[ -n $CA_BUNDLE ]]; then tls=(--cacert "$CA_BUNDLE"); else tls=(-k); fi; }
  local cred; cred=$(printf '%s:%s' "$ADUSER" "$ADPASS" | sed 's/\\/\\\\/g; s/"/\\"/g')
  printf 'user = "%s"\n' "$cred" | curl -sS --fail --ntlm -K - "${tls[@]}" "$@"
}
submit() {
  [[ $CA_SCHEME == https && -z $CA_BUNDLE ]] && warn "CA web server not verified (-k) – compare the root fingerprint printed below with the CA"
  log "$FQDN: submitting CSR to $BASE (template $CA_TEMPLATE)"
  local resp
  resp=$(curl_ca -X POST "$BASE/certfnsh.asp" \
      --data-urlencode "Mode=newreq" \
      --data-urlencode "CertRequest@$W/server.csr" \
      --data-urlencode "CertAttrib=CertificateTemplate:$CA_TEMPLATE" \
      --data-urlencode "TargetStoreFlags=0" \
      --data-urlencode "SaveCert=yes") || die "submission failed (NTLM on CertSrv? DOMAIN\\user? try CA_SCHEME=http)"
  REQID=$(grep -oE 'certnew\.cer\?ReqID=[0-9]+' <<<"$resp" | head -1 | grep -oE '[0-9]+$' || true)
  if [[ -z $REQID ]]; then
    local pend; pend=$(grep -oiE 'Request Id is [0-9]+' <<<"$resp" | grep -oE '[0-9]+' | head -1 || true)
    [[ -n $pend ]] && { echo "$pend" > "$W/reqid"; die "request $pend is PENDING – approve it on the CA, then: $0 fetch $FQDN $pend"; }
    sed -e 's/<[^>]*>//g' <<<"$resp" | grep -iE 'denied|error|0x[0-9a-f]{8}|template' | head -5 >&2 || true
    die "CA did not issue the certificate (template NAME published? Enroll permission? Supply in the request?)"
  fi
  echo "$REQID" > "$W/reqid"; log "$FQDN: issued, request ID $REQID"
}
fetch() {
  local id=$1
  rm -f "$W"/chain.*
  curl_ca -o "$W/cert.cer"  "$BASE/certnew.cer?ReqID=$id&Enc=b64" || die "download of cert $id failed"
  curl_ca -o "$W/chain.p7b" "$BASE/certnew.p7b?ReqID=$id&Enc=b64" || die "download of chain $id failed"
}

# ---------------------------------------------------------------- bundle building
to_pem() {   # cert / chain in PEM, AD CS base64, PKCS#7 (PEM/DER/b64) or DER -> PEM certs
  local in=$1 out=$2
  if openssl pkcs7 -in "$in" -print_certs -out "$out" 2>/dev/null && grep -q 'BEGIN CERT' "$out"; then return; fi
  if openssl pkcs7 -inform DER -in "$in" -print_certs -out "$out" 2>/dev/null && grep -q 'BEGIN CERT' "$out"; then return; fi
  if grep -q 'BEGIN CERTIFICATE' "$in" && openssl x509 -in "$in" -noout 2>/dev/null; then
    awk '/BEGIN CERT/,/END CERT/' "$in" > "$out"; return
  fi
  if openssl x509 -inform DER -in "$in" -out "$out" 2>/dev/null; then return; fi
  # AD CS "b64" p7b carries a CERTIFICATE label around PKCS#7 data -> decode it ourselves
  grep -v -- '-----' "$in" | tr -d '\r\n ' | base64 -d > "$W/.tmp.der" 2>/dev/null || true
  if openssl pkcs7 -inform DER -in "$W/.tmp.der" -print_certs -out "$out" 2>/dev/null && grep -q 'BEGIN CERT' "$out"; then return; fi
  if openssl x509 -inform DER -in "$W/.tmp.der" -out "$out" 2>/dev/null; then return; fi
  die "cannot parse $in"
}
build() {   # cert.cer (+ chain.*) + server.key -> leaf.pem, intermediates.pem, root.pem, server.crt
  local split=$W/split c f; rm -rf "$split"; mkdir -p "$split"
  : > "$W/all.pem"
  to_pem "$W/cert.cer" "$W/.p.pem"; cat "$W/.p.pem" >> "$W/all.pem"
  for c in "$W"/chain.*; do [[ -f $c ]] && { to_pem "$c" "$W/.p.pem"; cat "$W/.p.pem" >> "$W/all.pem"; }; done
  [[ -n ${ROOT_CA:-} ]] && { to_pem "$ROOT_CA" "$W/.p.pem"; cat "$W/.p.pem" >> "$W/all.pem"; }
  awk -v d="$split" '/BEGIN CERT/{n++; f=sprintf("%s/c%02d.pem",d,n); on=1} on{print > f} /END CERT/{on=0; close(f)}' "$W/all.pem"

  local keypub leaf="" subj; keypub=$(openssl pkey -in "$W/server.key" -pubout | sha256sum)
  declare -A by_subj=()
  for f in "$split"/*.pem; do
    if [[ $(openssl x509 -in "$f" -noout -pubkey | sha256sum) == "$keypub" ]]; then leaf=$f; continue; fi
    subj=$(openssl x509 -in "$f" -noout -subject -nameopt RFC2253 | sed 's/^subject=//')
    by_subj["$subj"]=$f
  done
  [[ -n $leaf ]] || die "no certificate matches the private key $W/server.key (was the key rotated after the CSR?)"
  cp "$leaf" "$W/leaf.pem"
  : > "$W/intermediates.pem"; rm -f "$W/root.pem"
  local cur=$leaf iss sub i
  for i in 1 2 3 4 5 6; do
    iss=$(openssl x509 -in "$cur" -noout -issuer  -nameopt RFC2253 | sed 's/^issuer=//')
    [[ -n ${by_subj[$iss]:-} ]] || break
    cur=${by_subj[$iss]}
    iss=$(openssl x509 -in "$cur" -noout -issuer  -nameopt RFC2253 | sed 's/^issuer=//')
    sub=$(openssl x509 -in "$cur" -noout -subject -nameopt RFC2253 | sed 's/^subject=//')
    if [[ $iss == "$sub" ]]; then cp "$cur" "$W/root.pem"; break; fi
    cat "$cur" >> "$W/intermediates.pem"
  done
  [[ -s $W/root.pem ]] || die "root CA not in the chain – on the CA: certutil -ca.cert root.cer, copy it here, rerun with ROOT_CA=root.cer"
  # nginx on the Comet: leaf first, then intermediates. Never the root.
  cat "$W/leaf.pem" "$W/intermediates.pem" > "$W/server.crt"
  cat "$W/intermediates.pem" "$W/root.pem" > "$W/ca-chain.pem"
  rm -f "$W/.p.pem" "$W/.tmp.der"
}
check() {
  log "$FQDN: checking certificate"
  openssl x509 -in "$W/leaf.pem" -noout -subject -issuer -enddate | sed 's/^/    /'
  local san; san=$(openssl x509 -in "$W/leaf.pem" -noout -ext subjectAltName 2>/dev/null | tail -n +2 | xargs)
  echo "    SAN: $san"
  grep -qF "DNS:$FQDN" <<<"$san" || die "SAN does not contain $FQDN (template must accept 'Supply in the request')"
  openssl x509 -in "$W/leaf.pem" -noout -ext extendedKeyUsage 2>/dev/null | grep -q 'Server Authentication' \
    || die "no Server Authentication EKU – check the template"
  openssl x509 -in "$W/leaf.pem" -noout -text | grep -q 'sha1WithRSA' && warn "certificate signed with SHA-1 – fix the CA hash algorithm"
  local args=(-CAfile "$W/root.pem"); [[ -s $W/intermediates.pem ]] && args+=(-untrusted "$W/intermediates.pem")
  openssl verify "${args[@]}" "$W/leaf.pem" >/dev/null || die "chain does not verify"
  openssl x509 -in "$W/leaf.pem" -noout -checkend $((WARN_DAYS*86400)) >/dev/null || warn "certificate expires within $WARN_DAYS days"
  echo "    chain: OK ($(grep -c 'BEGIN CERT' "$W/intermediates.pem" || true) intermediate(s))"
  echo "    Root CA SHA-256: $(fp "$W/root.pem")"
  echo "    -> compare on the CA:  certutil -ca.cert root.cer ; certutil -hashfile root.cer SHA256"
}

# ---------------------------------------------------------------- Comet side
presented() {   # SHA-256 fingerprint of the cert on :443
  timeout 10 openssl s_client -connect "$FQDN:443" -servername "$FQDN" </dev/null 2>/dev/null \
    | openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2 || true
}
verify_code() {   # 0 = chain sent by the Comet + hostname validate against the root CA
  timeout 10 openssl s_client -connect "$FQDN:443" -servername "$FQDN" -verify_hostname "$FQDN" \
    -CAfile "$1" </dev/null 2>/dev/null | sed -n 's/.*Verify return code: \([0-9]*\).*/\1/p' | head -1 || true
}
reload_comet() {
  # firmware 1.x: BusyBox init script S99kvmd-nginx; fall back to systemd or a HUP to nginx
  cssh 'for s in /etc/init.d/S*kvmd-nginx*; do
          [ -x "$s" ] && { "$s" reload || "$s" restart; } && exit 0
        done
        command -v systemctl >/dev/null 2>&1 && systemctl restart kvmd-nginx 2>/dev/null && exit 0
        killall -HUP nginx' >/dev/null 2>&1 || warn "$FQDN: nginx reload returned an error"
  sleep "${WAIT:-4}"
}
put() {   # local-file remote-path mode  (cat over SSH: no scp/sftp needed on the Comet)
  cssh "umask 077; cat > '$2.new' && chmod $3 '$2.new' && mv -f '$2.new' '$2'" < "$1"
}
backup_comet() {
  local bk; bk=$W/backup-$(date +%Y%m%d-%H%M%S); mkdir -p "$bk"; chmod 700 "$bk"
  cssh "test -f $COMET_SSL/server.crt" || die "$COMET_SSL/server.crt not found on $FQDN (old firmware? update to >= 1.8)"
  cssh "cat $COMET_SSL/server.crt" > "$bk/server.crt"
  (umask 077; cssh "cat $COMET_SSL/server.key" > "$bk/server.key")
  # keep the factory/self-signed set once, separately
  if [[ ! -e $W/backup-original ]]; then cp -a "$bk" "$W/backup-original"; fi
  ln -sfn "$bk" "$W/backup-latest"
  log "$FQDN: current Comet certificate saved in $bk"
}
install_files() {   # dir-with-server.crt/server.key
  put "$1/server.crt" "$COMET_SSL/server.crt" 644
  put "$1/server.key" "$COMET_SSL/server.key" 600
  reload_comet
}
push() {
  [[ -s $W/server.crt && -s $W/server.key ]] || die "nothing built for $FQDN yet – run auto/fetch/import first"
  if [[ -n ${NO_PUSH:-} ]]; then files; return; fi
  confirm "Install the new certificate on $FQDN and reload its web server?" || die "aborted"
  log "$FQDN: connecting as $COMET_USER over SSH"
  backup_comet
  install_files "$W"
  local want got rc; want=$(fp "$W/leaf.pem"); got=$(presented); rc=$(verify_code "$W/root.pem")
  if [[ $got == "$want" && $rc == 0 ]]; then
    log "$FQDN: new certificate active, chain + hostname verify OK"
  else
    warn "$FQDN: presented ${got:-nothing}, verify code ${rc:-n/a} – rolling back"
    install_files "$(readlink -f "$W/backup-latest")"
    die "$FQDN: rolled back to the previous certificate"
  fi
  trust_local
}
trust_local() {   # lets this host (curl, scripts) validate the Comets
  [[ $TRUST_LOCAL == yes ]] || return 0
  [[ -s $W/ca-chain.pem ]] || return 0
  if ! cmp -s "$W/ca-chain.pem" "/usr/local/share/ca-certificates/$CA_NAME.crt" 2>/dev/null; then
    cp "$W/ca-chain.pem" "/usr/local/share/ca-certificates/$CA_NAME.crt"
    update-ca-certificates >/dev/null 2>&1 && log "root CA added to this host's trust store" || true
  fi
}
show() {
  local got; got=$(presented)
  [[ -n $got ]] || { warn "$FQDN: no TLS answer on 443"; return 0; }
  echo "  $FQDN"
  timeout 10 openssl s_client -connect "$FQDN:443" -servername "$FQDN" </dev/null 2>/dev/null \
    | openssl x509 -noout -subject -issuer -enddate -ext subjectAltName 2>/dev/null | sed 's/^/    /'
  local ca=/etc/ssl/certs/ca-certificates.crt; [[ -s $W/root.pem ]] && ca=$W/root.pem
  echo "    verify against root CA: $(verify_code "$ca" | sed 's/^0$/0 (ok)/')"
  [[ -s $W/leaf.pem ]] && echo "    matches cert built here:   $([[ $got == "$(fp "$W/leaf.pem")" ]] && echo yes || echo NO – run: $0 push $FQDN)"
  timeout 10 openssl s_client -connect "$FQDN:443" -servername "$FQDN" </dev/null 2>/dev/null \
    | openssl x509 -noout -checkend $((WARN_DAYS*86400)) >/dev/null 2>&1 \
    || echo -e "    ${c_y}expires within $WARN_DAYS days – renew${c_0}"
}
files() {
  cat <<EOF
  Web UI upload for $FQDN (shield icon -> Security -> TLS Certificate -> Custom Certificate):
    Certificate : $W/server.crt   (leaf + intermediates, PEM)
    Private key : $W/server.key   (PEM, unencrypted – delete any copy on your workstation afterwards)
  Check afterwards: $0 show $FQDN
EOF
}
rollback() {
  local bk; bk=$(readlink -f "$W/backup-latest" 2>/dev/null || true)
  [[ ${ORIGINAL:-} == 1 ]] && bk=$W/backup-original
  [[ -s $bk/server.crt ]] || die "no backup for $FQDN"
  confirm "Restore $bk on $FQDN?" || die "aborted"
  install_files "$bk"; log "$FQDN: restored $bk"; show
}
next_steps() {
  cat <<EOF

Next:
  - Browsers: nothing to do where the root CA is already trusted. Open https://<comet-fqdn>/
  - Scripts on this host (curl, Python) can now validate the Comets: the root CA is in its trust store.
  - After every Comet firmware upgrade: $0 show <fqdn>   (re-push with: $0 push <fqdn>)
EOF
}

# ---------------------------------------------------------------- per-host flows
do_auto()   { use_host "$1"; make_csr; submit; fetch "$REQID"; build; check; push; }
do_fetch()  { use_host "$1"; fetch "$2"; build; check; push; }
run_each() {   # fn host... ; one failing Comet does not stop the others
  local fn=$1 h failed=(); shift
  for h in "$@"; do ( "$fn" "$h" ) || failed+=("$h"); done
  ((${#failed[@]} == 0)) || die "failed: ${failed[*]}"
}

main() {
  local cmd=${1:-}; shift || true
  case $cmd in
    auto)    need_root; need_tools; (($#)) || die "usage: $0 auto <fqdn> [...]"
             ask_creds; export ADUSER ADPASS; run_each do_auto "$@"; next_steps ;;
    csr)     need_root; need_tools; use_host "${1:?usage: $0 csr <fqdn>}"; make_csr; echo; cat "$W/server.csr"; echo
             echo "On the CA: certreq -submit -attrib \"CertificateTemplate:$CA_TEMPLATE\" $SHORT.csr $SHORT.cer"
             echo "Then:        $0 import $FQDN $SHORT.cer ca-chain.p7b" ;;
    fetch)   need_root; need_tools; [[ -n ${2:-} ]] || die "usage: $0 fetch <fqdn> <ReqID>"
             ask_creds; do_fetch "$1" "$2"; next_steps ;;
    import)  need_root; need_tools; [[ -n ${1:-} && -f ${2:-} ]] || die "usage: $0 import <fqdn> <cert> [chain]"
             use_host "$1"; [[ -s $W/server.key ]] || die "no key for $FQDN – the cert must belong to the CSR from '$0 csr $FQDN'"
             rm -f "$W"/chain.*; cp "$2" "$W/cert.cer"; [[ -n ${3:-} ]] && cp "$3" "$W/chain.${3##*.}"
             build; check; push; next_steps ;;
    push)    need_root; need_tools; (($#)) || die "usage: $0 push <fqdn> [...]"
             do_push() { use_host "$1"; push; }; run_each do_push "$@" ;;
    show)    need_tools; (($#)) || die "usage: $0 show <fqdn> [...]"
             for h in "$@"; do use_host "$h"; show; done ;;
    rollback) need_root; need_tools; use_host "${1:?usage: $0 rollback <fqdn>}"; rollback ;;
    files)   use_host "${1:?usage: $0 files <fqdn>}"; files ;;
    *) sed -n '2,30p' "$0"; exit 1 ;;
  esac
}
[[ ${BASH_SOURCE[0]} == "$0" ]] && main "$@"
