#!/usr/bin/env bash
# caddy-setup.sh - puts Caddy in front of ControlYard: a trusted certificate and a name of its own.
# A standalone tool - copy it anywhere and run it with sudo. It finds ControlYard by itself
# (/opt/controlyard, or /opt/ics-ranges on kits not yet renamed), or give its folder with --kit.
#
# On the ControlYard host (Caddy on the same machine - the usual case):
#   sudo ./caddy-setup.sh                       asks for the name, sets everything up, checks it
#   sudo ./caddy-setup.sh --name controlyard.lab.example --direct close
#
# Caddy on ANOTHER machine:
#   1. on the ControlYard host:   cd /opt/controlyard && sudo docker compose cp controlyard:/data/tls/cert.pem controlyard.pem
#   2. copy caddy-setup.sh and controlyard.pem to the Caddy machine, there:
#        sudo ./caddy-setup.sh --remote 192.168.77.99 --ca controlyard.pem --name controlyard.lab.example
#   3. back on the ControlYard host:   sudo ./caddy-setup.sh --trust <the Caddy machine's IP>
#
# Other commands:   --status   what is set up now        --remove   undo it (Caddy itself stays)
#
# It also opens Caddy's ports (443 and 80) in the host's firewall (firewalld on Rocky, or ufw) and,
# where SELinux is enforcing, lets Caddy connect on to ControlYard. --remove closes only what it opened.
#
# Options:
#   --name NAME        the address people open: a DNS name, or this host's IP (asked if not given)
#   --kit DIR          ControlYard's folder, if it isn't /opt/controlyard or /opt/ics-ranges
#   --cert internal    Caddy's own certificate authority (default) - install its root on your PCs once
#   --cert CERT.pem,KEY.pem   your organization's certificate and key
#   --cert acme:EMAIL  Let's Encrypt - only for a name that is reachable from the internet
#   --direct keep      ControlYard stays reachable directly too, at https://<host>:<port> (default)
#   --direct close     only through Caddy (same-host setup)
#   --https-port N     Caddy's port (default 443)
#   --remote-port N    with --remote: ControlYard's port on its host (default 8443)
#   --hsts             tell browsers to use HTTPS only - only once every PC trusts the certificate
#   --no-install       don't install Caddy (it is there already)
#   --dry-run          show what it would do, change nothing
#   --yes              don't ask before changing things
set -u
KIT="" MODE=local NAME="" CERT=internal DIRECT=keep HPORT=443 HSTS=0 INSTALL=1 DRY=0 YES=0 REMOTE="" CA="" TRUST="" RPORT=8443
usage() { awk 'NR == 1 {next} /^#/ {sub(/^# ?/, ""); print; next} {exit}' "$0"; exit 2; }
while (($#)); do
    case $1 in
        --name) NAME=${2:-}; shift ;; --kit) KIT=${2:-}; shift ;; --cert) CERT=${2:-}; shift ;; --direct) DIRECT=${2:-}; shift ;;
        --https-port) HPORT=${2:-}; shift ;; --hsts) HSTS=1 ;; --no-install) INSTALL=0 ;;
        --dry-run) DRY=1 ;; --yes) YES=1 ;;
        --remote) MODE=remote; REMOTE=${2:-}; shift ;; --ca) CA=${2:-}; shift ;; --remote-port) RPORT=${2:-}; shift ;;
        --trust) MODE=trust; TRUST=${2:-}; shift ;;
        --status) MODE=status ;; --remove) MODE=remove ;;
        -h|--help) usage ;;
        *) echo "unknown option: $1 (see: $0 --help)"; exit 2 ;;
    esac
    shift
done
B=$'\e[1m' G=$'\e[32m' R=$'\e[31m' Y=$'\e[33m' Z=$'\e[0m'
[[ -t 1 ]] || B="" G="" R="" Y="" Z=""
die() { echo "${R}$*${Z}"; exit 1; }
ok() { echo "  ${G}OK${Z}  $*"; }
warn() { echo "  ${Y}!${Z}   $*"; }
((EUID == 0)) || die "Run it with sudo: sudo $0 $*"
[[ $DIRECT =~ ^(keep|close)$ ]] || die "--direct: keep or close"
[[ $HPORT =~ ^[0-9]+$ ]] || die "--https-port: a number"

# Paths - the two overrides exist for testing; leave them alone
CADDYFILE=${CADDYFILE:-/etc/caddy/Caddyfile}
CADDY_DATA=${CADDY_DATA:-/var/lib/caddy/.local/share/caddy}
BEGIN="# BEGIN ControlYard - made by caddy-setup.sh; this block is replaced when it runs again"
END="# END ControlYard"
# ------------------------------------------------------------------ the kit (on the ControlYard host)
is_kit() { [[ -n $1 && -f $1/.env && -f $1/compose.yaml ]]; }
if [[ -n $KIT ]]; then
    is_kit "$KIT" || die "--kit $KIT: no ControlYard there (it needs .env and compose.yaml)"
else
    for d in /opt/controlyard /opt/ics-ranges "$PWD"; do is_kit "$d" && { KIT=$d; break; }; done
fi
[[ -n $KIT ]] && KIT=$(cd "$KIT" && pwd -P)
ENVF=${KIT:-/nonexistent}/.env
getv() { grep -m1 "^$1=" "$ENVF" 2>/dev/null | cut -d= -f2-; }
setv() {   # key value - value "" removes the line
    local tmp; tmp=$(mktemp)
    awk -v k="$1" -v v="$2" 'index($0, k "=") == 1 {if (v != "") print k "=" v; d = 1; next} {print}
        END {if (!d && v != "") print k "=" v}' "$ENVF" >"$tmp" && cat "$tmp" >"$ENVF"
    rm -f "$tmp"; chmod 600 "$ENVF"
}
in_kit() { [[ -n $KIT ]]; }
kit_name() { local n; n=$(getv CY_NAME); echo "${n:-ics-ranges}"; }
kit_port() { local p; p=$(getv PORT); echo "${p:-8443}"; }
compose() {
    if docker compose version >/dev/null 2>&1; then (cd "$KIT" && docker compose "$@")
    elif command -v podman >/dev/null && podman compose version >/dev/null 2>&1; then (cd "$KIT" && podman compose "$@")
    else (cd "$KIT" && docker-compose "$@"); fi
}
restart_kit() {   # apply .env changes and wait until ControlYard answers again
    echo "  restarting ControlYard with the new settings ..."
    ((DRY)) && return 0
    compose up -d >/dev/null 2>&1 || { compose up -d; die "ControlYard didn't start - see above"; }
    for _ in $(seq 1 40); do
        curl -sk --noproxy "*" -o /dev/null --max-time 3 "https://127.0.0.1:$(kit_port)/api/session" && return 0
        sleep 2
    done
    die "ControlYard doesn't answer on port $(kit_port) - look at: sudo docker compose logs $(kit_name)"
}
audit_tail() { compose exec -T "$(kit_name)" sh -c 'tail -n 300 /data/audit.log' 2>/dev/null; }

# ------------------------------------------------------------------ Caddy
have_caddy() { command -v caddy >/dev/null; }
install_caddy() {
    have_caddy && { ok "Caddy is installed ($(caddy version | awk '{print $1}'))"; return 0; }
    ((INSTALL)) || die "Caddy isn't installed - leave out --no-install, or install it first"
    echo "Installing Caddy from its official repository ..."
    ((DRY)) && { echo "  [dry-run] would install caddy"; return 0; }
    if command -v apt-get >/dev/null; then
        apt-get install -y debian-keyring debian-archive-keyring apt-transport-https curl gnupg >/dev/null || die "apt-get failed"
        curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' |
            gpg --batch --yes --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg || die "couldn't get Caddy's signing key"
        curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' >/etc/apt/sources.list.d/caddy-stable.list ||
            die "couldn't get Caddy's repository list"
        chmod o+r /usr/share/keyrings/caddy-stable-archive-keyring.gpg /etc/apt/sources.list.d/caddy-stable.list
        apt-get update -q >/dev/null && apt-get install -y caddy >/dev/null || die "installing caddy failed"
    elif command -v dnf >/dev/null; then
        dnf install -y dnf-plugins-core >/dev/null 2>&1 || dnf install -y dnf5-plugins >/dev/null 2>&1
        dnf copr enable -y @caddy/caddy >/dev/null && dnf install -y caddy >/dev/null || die "installing caddy failed"
    else
        die "No apt-get or dnf here - install Caddy yourself (caddyserver.com/docs/install), then run this with --no-install"
    fi
    systemctl enable --now caddy >/dev/null 2>&1   # Rocky/RHEL: the package doesn't start it by itself
    ok "Caddy installed ($(caddy version | awk '{print $1}'))"
}
port_taken_by_other() {   # port - something other than Caddy listens there (needs ss; without it: not checked)
    local who
    command -v ss >/dev/null || return 1
    who=$(ss -ltnpH "sport = :$1" 2>/dev/null | grep -o 'users:(("[^"]*' | cut -d'"' -f2 | sort -u | tr '\n' ' ')
    [[ -n $who && $who != "caddy " ]] && { echo "$who"; return 0; }
    return 1
}
site_address() {   # NAME and the port -> what goes in front of the block
    local a=$NAME
    [[ $a =~ ^[0-9.]+$ || $a == *:*:* ]] && a="https://$a" || true
    [[ $HPORT != 443 ]] && a="$a:$HPORT"
    echo "$a"
}
tls_line() {
    case $CERT in
        internal) echo "	tls internal" ;;
        acme:*) echo "	tls ${CERT#acme:}" ;;
        *,*) echo "	tls /etc/caddy/controlyard/cert.pem /etc/caddy/controlyard/key.pem" ;;
    esac
}
make_block() {   # upstream, transport lines
    echo "$BEGIN"
    echo "$(site_address) {"
    tls_line
    ((HSTS)) && echo '	header Strict-Transport-Security "max-age=31536000"'
    echo "	reverse_proxy $1 {"
    echo "		transport http {"
    echo "$2"
    echo "		}"
    echo "	}"
    echo "}"
    echo "$END"
}
write_caddyfile() {   # block - replaces our block (or the package's welcome page), keeps everything else
    local block=$1 new bak
    new=$(mktemp)
    if [[ -f $CADDYFILE ]] && grep -qF "$BEGIN" "$CADDYFILE"; then
        awk -v b="$BEGIN" -v e="$END" '$0 == b {skip = 1} !skip {print} $0 == e {skip = 0}' "$CADDYFILE" >"$new"
    elif [[ -f $CADDYFILE ]] && ! grep -q 'root \* /usr/share/caddy' "$CADDYFILE"; then
        cat "$CADDYFILE" >"$new"   # someone else's sites: kept as they are
    else
        : >"$new"                  # missing, or only the package's welcome page
    fi
    if ! grep -q '^{' "$new" && [[ $CERT == internal ]]; then
        # Caddy runs as its own user and can't add its root to this host's trust store - don't let it try
        printf '{\n\tskip_install_trust\n}\n\n' | cat - "$new" >"$new.2" && mv "$new.2" "$new"
    fi
    sed -i -e :a -e '/^\n*$/{$d;N;ba' -e '}' "$new"
    printf '\n%s\n' "$block" >>"$new"
    if ((DRY)); then echo "  [dry-run] $CADDYFILE would end with:"; sed 's/^/      /' <<<"$block"; rm -f "$new"; return 0; fi
    caddy validate --adapter caddyfile --config "$new" >"$new.log" 2>&1 || { cat "$new.log"; rm -f "$new" "$new.log"; die "Caddy refused the new configuration - nothing changed"; }
    mkdir -p "$(dirname "$CADDYFILE")"
    if [[ -f $CADDYFILE ]] && cmp -s "$new" "$CADDYFILE"; then
        rm -f "$new" "$new.log"; ok "Caddy's configuration: $CADDYFILE (already as it should be)"; return 0
    fi
    if [[ -f $CADDYFILE ]]; then bak="$CADDYFILE.before-controlyard-$(date +%Y%m%d-%H%M%S)"; cp -p "$CADDYFILE" "$bak"; fi
    cat "$new" >"$CADDYFILE"; rm -f "$new" "$new.log"
    ok "Caddy's configuration: $CADDYFILE${bak:+ (the previous one kept as $(basename "$bak"))}"
}
reload_caddy() {
    ((DRY)) && return 0
    if systemctl is-active --quiet caddy 2>/dev/null; then systemctl reload caddy || systemctl restart caddy
    else systemctl enable --now caddy >/dev/null 2>&1 || systemctl start caddy; fi
    for _ in $(seq 1 15); do
        if command -v ss >/dev/null; then ss -ltnpH "sport = :$HPORT" 2>/dev/null | grep -q '"caddy"' && return 0
        else (exec 3<>"/dev/tcp/127.0.0.1/$HPORT") 2>/dev/null && return 0; fi
        sleep 1
    done
    die "Caddy isn't listening on port $HPORT - look at: sudo journalctl -u caddy -n 30"
}
put_cert_files() {   # --cert CERT,KEY: copied where Caddy (its own user) may read them
    [[ $CERT == *,* ]] || return 0
    local c=${CERT%%,*} k=${CERT#*,}
    [[ -f $c && -f $k ]] || die "--cert: $c or $k not found"
    ((DRY)) && return 0
    mkdir -p /etc/caddy/controlyard && cp "$c" /etc/caddy/controlyard/cert.pem && cp "$k" /etc/caddy/controlyard/key.pem
    chown -R caddy: /etc/caddy/controlyard 2>/dev/null; chmod 700 /etc/caddy/controlyard; chmod 600 /etc/caddy/controlyard/*.pem
}
# ------------------------------------------------------------------ firewall and SELinux (Rocky, RHEL, or ufw)
# What this script opens is written down, so --remove closes exactly that and nothing else.
STATE="$(dirname "$CADDYFILE")/controlyard-opened"
noted() { [[ -f $STATE ]] && grep -qxF "$1" "$STATE"; }
note() { noted "$1" || { mkdir -p "$(dirname "$STATE")"; echo "$1" >>"$STATE"; }; }
fw_kind() {   # which firewall is active on this host
    if command -v firewall-cmd >/dev/null && firewall-cmd --state >/dev/null 2>&1; then echo firewalld
    elif command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then echo ufw
    else echo none; fi
}
open_firewall() {   # Caddy is an ordinary program: the host's firewall applies to it (unlike Docker's ports)
    local fw p; fw=$(fw_kind)
    [[ $fw == none ]] && { ok "no active firewall on this host - ports $HPORT and 80 are reachable"; return 0; }
    for p in "$HPORT" 80; do
        if ((DRY)); then echo "  [dry-run] $fw: would allow $p/tcp"; continue; fi
        case $fw in
            firewalld)
                firewall-cmd --query-port="$p/tcp" >/dev/null 2>&1 && continue
                if [[ $p == 443 ]] && firewall-cmd --query-service=https >/dev/null 2>&1; then continue; fi
                if [[ $p == 80 ]] && firewall-cmd --query-service=http >/dev/null 2>&1; then continue; fi
                firewall-cmd --permanent --add-port="$p/tcp" >/dev/null && firewall-cmd --add-port="$p/tcp" >/dev/null &&
                    note "firewalld $p/tcp" ;;
            ufw)
                ufw status | grep -qE "^$p(/tcp)? +ALLOW" && continue
                ufw allow "$p/tcp" >/dev/null && note "ufw $p/tcp" ;;
        esac
    done
    ((DRY)) || ok "$fw: ports $HPORT and 80 open for Caddy (80 only sends people on to https)"
    warn "If the Proxmox firewall is on for this VM/CT, allow tcp $HPORT and 80 there too (VM -> Firewall -> Add)."
}
close_firewall() {   # only what this script opened
    [[ -f $STATE ]] || return 0
    local kind p
    while read -r kind p; do
        case $kind in
            firewalld) firewall-cmd --permanent --remove-port="$p" >/dev/null 2>&1; firewall-cmd --remove-port="$p" >/dev/null 2>&1
                       ok "firewalld: closed $p again" ;;
            ufw) ufw delete allow "$p" >/dev/null 2>&1; ok "ufw: closed $p again" ;;
            selinux) setsebool -P "$p" off 2>/dev/null; ok "SELinux: $p off again" ;;
        esac
    done <"$STATE"
    rm -f "$STATE"
}
selinux_allow() {   # Rocky/RHEL: SELinux stops a web server from connecting on to ControlYard unless allowed
    command -v getenforce >/dev/null || return 0
    [[ $(getenforce 2>/dev/null) == Enforcing ]] || return 0
    local b=httpd_can_network_connect
    getsebool "$b" 2>/dev/null | grep -q ' on$' && { ok "SELinux: Caddy may connect on to ControlYard ($b is on)"; return 0; }
    if ((DRY)); then echo "  [dry-run] SELinux: would turn $b on"; return 0; fi
    setsebool -P "$b" on && note "selinux $b" && ok "SELinux: $b turned on - Caddy may connect on to ControlYard"
    command -v restorecon >/dev/null && restorecon -R "$(dirname "$CADDYFILE")" 2>/dev/null
    return 0
}
# ------------------------------------------------------------------ ControlYard's certificate (Caddy elsewhere)
cert_names() {   # the names and IPs written in a certificate, one per line: "DNS:x" / "IP:y"
    command -v openssl >/dev/null || return 0
    openssl x509 -in "$1" -noout -ext subjectAltName 2>/dev/null | tail -n +2 | tr ',' '\n' |
        sed 's/^ *//; s/IP Address:/IP:/' | grep -E '^(DNS|IP):'
}
server_name_for() {   # cert remote - "" when the remote address is in the certificate, else a name that is
    local names; names=$(cert_names "$1")
    [[ -z $names ]] && return 0                         # couldn't read it: let Caddy check the address
    grep -qxF "IP:$2" <<<"$names" && return 0
    grep -qxF "DNS:$2" <<<"$names" && return 0
    grep -qx 'DNS:localhost' <<<"$names" && { echo localhost; return 0; }
    grep -m1 '^DNS:[^*]' <<<"$names" | cut -d: -f2
}
diagnose_remote() {   # why Caddy got no good answer from ControlYard - one clear reason
    local code names
    code=$(curl -sk --noproxy "*" --max-time 8 -o /dev/null -w '%{http_code}' "https://$REMOTE:$rport/api/session")
    if [[ $code != 200 ]]; then
        echo "${R}This machine can't reach ControlYard at https://$REMOTE:$rport${Z} (it answered: ${code/000/nothing})."
        echo "  - Is the Proxmox firewall of the ControlYard VM allowing tcp $rport from this machine?"
        echo "  - On the ControlYard host: grep CY_BIND /opt/controlyard/.env - CY_BIND=127.0.0.1 lets only that host in."
        echo "  - Is it the right address and port (--remote-port if the kit doesn't use 8443)?"
        return
    fi
    if ! curl -s --noproxy "*" --max-time 8 --cacert "$CA" -o /dev/null --resolve "${SNI:-$REMOTE}:$rport:$REMOTE" \
            "https://${SNI:-$REMOTE}:$rport/api/session" 2>/dev/null; then
        names=$(cert_names "$CA" | tr '\n' ' ')
        echo "${R}ControlYard answers, but not with the certificate in $CA${Z} (it names: ${names:-?})."
        echo "  Copy it again from that ControlYard host - its certificate may have been made anew:"
        echo "    sudo docker compose cp controlyard:/data/tls/cert.pem controlyard.pem   (in /opt/controlyard)"
        return
    fi
    echo "${R}ControlYard and its certificate are fine from here, but Caddy still can't get through.${Z}"
    echo "  Caddy's own reason: sudo journalctl -u caddy -n 30 --no-pager | grep -iE 'error|x509|dial'"
    [[ $(getenforce 2>/dev/null) == Enforcing ]] && echo "  SELinux: sudo ausearch -m avc -ts recent | grep caddy"
}
root_crt() { echo "$CADDY_DATA/pki/authorities/local/root.crt"; }
via_caddy() {   # [--from ADDR] curl through Caddy to NAME (at ADDR, default 127.0.0.1), checking its certificate where we can
    local at=127.0.0.1
    [[ ${1:-} == --from ]] && { at=$2; shift 2; }
    local -a v=(-k)
    if [[ $CERT == internal && -f $(root_crt) ]]; then v=(--cacert "$(root_crt)"); fi
    curl -s --noproxy "*" "${v[@]}" --max-time 15 --resolve "$NAME:$HPORT:$at" "$@"
}
own_address() {   # this host's own network address - a check signs in from it, so it differs from Caddy's
    local a; a=$(getv KEY_FROM)
    [[ -n $a ]] || a=$(hostname -I 2>/dev/null | awk '{print $1}')
    echo "${a:-127.0.0.1}"
}
check_through_caddy() {
    local code
    ((DRY)) && return 0
    for _ in $(seq 1 20); do
        code=$(via_caddy -o /dev/null -w '%{http_code}' "https://$NAME:$HPORT/api/session")
        [[ $code == 200 ]] && break
        sleep 2   # a new certificate can take a moment
    done
    if [[ $code != 200 ]]; then
        [[ $code == 502 && $(getenforce 2>/dev/null) == Enforcing ]] &&
            warn "SELinux is enforcing - see what it blocked: sudo ausearch -m avc -ts recent | grep caddy"
        die "Through Caddy: HTTP ${code:-no answer} - look at: sudo journalctl -u caddy -n 30"
    fi
    if [[ $CERT == internal && -f $(root_crt) ]]; then ok "https://$NAME$([[ $HPORT != 443 ]] && echo ":$HPORT") answers through Caddy, its certificate checked"
    else ok "https://$NAME$([[ $HPORT != 443 ]] && echo ":$HPORT") answers through Caddy"; fi
}
check_real_address() {   # a sign-in through Caddy with a made-up name: whose address does ControlYard record?
    ((DRY)) && return 0
    local from seen
    from=$(own_address)   # Caddy forwards this; Caddy itself reaches ControlYard from another address
    probe() {
        local tag="caddy-check-$RANDOM"
        via_caddy --from "$from" -o /dev/null -H 'X-PVR: 1' -H 'Content-Type: application/json' -X POST \
            -d "{\"user\":\"$tag\",\"password\":\"-\"}" "https://$NAME:$HPORT/api/login"
        sleep 1
        audit_tail | grep -F " $tag " | tail -1 | sed -n 's/.* from \([0-9a-fA-F.:]*\).*/\1/p'
    }
    seen=$(probe)
    if [[ -z $seen ]]; then
        warn "couldn't read ControlYard's activity log to check the client address - after your first"
        warn "sign-in through Caddy, open Activity: 'signed in from' must show your PC's address, not Caddy's."
        return 0
    fi
    if [[ $seen == "$from" ]]; then
        ok "ControlYard sees each person's own address (a test sign-in from $from was recorded as $seen)"
        return 0
    fi
    warn "A test sign-in from $from was recorded as coming from $seen - that is Caddy, not the person."
    if [[ $DIRECT == close ]]; then   # only this host can reach ControlYard, so trusting that address is safe
        warn "Trusting $seen instead (with direct access closed, only this host can reach ControlYard) ..."
        setv CY_TRUSTED_PROXY "$seen"; restart_kit
        seen=$(probe)
        [[ $seen == "$from" ]] && { ok "now ControlYard sees each person's own address"; return 0; }
    fi
    warn "To fix: put CY_TRUSTED_PROXY=$seen in $ENVF and run: sudo docker compose up -d"
    warn "Safe with --direct close; with direct access open, only if visitors don't also arrive as $seen."
}
show_root_ca() {
    [[ $CERT == internal ]] || return 0
    ((DRY)) && return 0
    local r; r=$(root_crt)
    [[ -f $r ]] || { warn "Caddy's root certificate isn't there yet: $r"; return 0; }
    cp "$r" "$PWD/caddy-root.crt" 2>/dev/null && chmod 644 "$PWD/caddy-root.crt"
    echo
    echo "${B}Install Caddy's root certificate on every PC once${Z} - then browsers trust the page:"
    echo "  the file: $PWD/caddy-root.crt   (public - safe to copy around)"
    echo "  Windows:  double-click it -> Install Certificate -> Local Machine -> Trusted Root Certification Authorities"
    echo "  macOS:    double-click it -> Keychain Access -> the certificate -> Trust -> Always Trust"
    echo "  Linux:    sudo cp caddy-root.crt /usr/local/share/ca-certificates/ && sudo update-ca-certificates"
    echo "  Firefox uses its own list: Settings -> Certificates -> View Certificates -> Authorities -> Import"
}
ask_name() {
    [[ -n $NAME ]] && return 0
    local ip; ip=$(getv KEY_FROM); ip=${ip:-$(hostname -I 2>/dev/null | awk '{print $1}')}
    if ((YES)) || [[ ! -t 0 ]]; then NAME=$ip; return 0; fi
    echo "The address people will open - a DNS name (e.g. controlyard.lab.example), or this host's IP."
    echo "A name needs a DNS record (or a line in the PCs' hosts file) pointing at this host."
    read -rp "Address [$ip]: " NAME; NAME=${NAME:-$ip}
}
check_name() {
    [[ $NAME =~ ^[A-Za-z0-9.:-]+$ ]] || die "--name: letters, digits, dots and dashes only (no https://, no path)"
    if [[ $CERT == internal && $HSTS == 1 ]]; then
        warn "--hsts with Caddy's own certificate: only if every PC has caddy-root.crt installed -"
        warn "a browser without it then refuses the page outright, with no way past the warning."
    fi
    if [[ $CERT == acme:* && $NAME =~ ^[0-9.]+$ ]]; then die "Let's Encrypt needs a name reachable from the internet, not an IP"; fi
}
confirm() {
    ((DRY || YES)) && return 0
    [[ -t 0 ]] || return 0
    read -rp "Go ahead? [Y/n] " a; [[ $a != [nN]* ]] || { echo "Nothing changed."; exit 0; }
}

# ------------------------------------------------------------------ the modes
case $MODE in
local)
    in_kit || die "No ControlYard here (looked in /opt/controlyard and /opt/ics-ranges) - give its folder with --kit, or on another machine use --remote"
    ask_name; check_name
    if who=$(port_taken_by_other "$HPORT"); then die "Port $HPORT is in use by: $who- choose another with --https-port"; fi
    echo "${B}Caddy in front of ControlYard${Z}"
    echo "  address:        https://$NAME$([[ $HPORT != 443 ]] && echo ":$HPORT")"
    echo "  certificate:    $CERT"
    echo "  direct access:  $([[ $DIRECT == keep ]] && echo "stays on - https://$(getv KEY_FROM || true):$(kit_port) still works" || echo "closed - only through Caddy")"
    confirm
    install_caddy
    put_cert_files
    write_caddyfile "$(make_block "https://127.0.0.1:$(kit_port)" '			tls_insecure_skip_verify')"
    selinux_allow
    reload_caddy
    open_firewall
    if ((DRY)); then
        echo "  [dry-run] .env: CY_TRUSTED_PROXY=host$([[ $DIRECT == close ]] && echo ", CY_BIND=127.0.0.1" || echo ", CY_BIND removed")"
    else
        setv CY_TRUSTED_PROXY host
        if [[ $DIRECT == close ]]; then setv CY_BIND 127.0.0.1; else setv CY_BIND ""; fi
        ok ".env: CY_TRUSTED_PROXY=host$([[ $DIRECT == close ]] && echo ", CY_BIND=127.0.0.1")"
    fi
    restart_kit
    check_through_caddy
    check_real_address
    show_root_ca
    ((DRY)) && { echo; echo "Dry run - nothing was changed."; exit 0; }
    echo
    echo "${G}Done.${Z} Open https://$NAME$([[ $HPORT != 443 ]] && echo ":$HPORT")"
    [[ $NAME =~ ^[0-9.]+$ ]] || echo "  (the PCs must find the name: a DNS record, or a hosts-file line, pointing at this host)"
    [[ $DIRECT == keep ]] && echo "  Direct access still works for testing. Close it later: sudo $0 --name $NAME --direct close"
    ;;
remote)
    [[ $REMOTE =~ ^[0-9.]+$|^[A-Za-z0-9.-]+$ ]] || die "--remote: the ControlYard host's IP (the one in its certificate)"
    [[ -f $CA ]] || die "--ca: ControlYard's certificate - on the ControlYard host: sudo docker compose cp controlyard:/data/tls/cert.pem controlyard.pem"
    DIRECT=keep
    ask_name; check_name
    if who=$(port_taken_by_other "$HPORT"); then die "Port $HPORT is in use by: $who- choose another with --https-port"; fi
    [[ $RPORT =~ ^[0-9]+$ ]] || die "--remote-port: a number"
    rport=$RPORT
    echo "${B}Caddy here, in front of ControlYard at $REMOTE:$rport${Z}"
    echo "  address:      https://$NAME$([[ $HPORT != 443 ]] && echo ":$HPORT")      certificate: $CERT"
    confirm
    install_caddy
    put_cert_files
    if ((!DRY)); then
        mkdir -p /etc/caddy/controlyard && cp "$CA" /etc/caddy/controlyard/upstream.pem && chmod 644 /etc/caddy/controlyard/upstream.pem
    fi
    SNI=$(server_name_for "$CA" "$REMOTE")
    transport='			tls_trusted_ca_certs /etc/caddy/controlyard/upstream.pem'
    if [[ -n $SNI ]]; then
        transport+=$'\n'"			tls_server_name $SNI"
        ok "ControlYard's certificate names $(cert_names "$CA" | tr '\n' ' ')- not $REMOTE: Caddy checks it as \"$SNI\""
    fi
    write_caddyfile "$(make_block "https://$REMOTE:$rport" "$transport")"
    selinux_allow
    reload_caddy
    open_firewall
    if ((!DRY)); then
        code=""
        for _ in $(seq 1 20); do
            code=$(via_caddy -o /dev/null -w '%{http_code}' "https://$NAME:$HPORT/api/session"); [[ $code == 200 ]] && break; sleep 2
        done
        case $code in
            200) ok "ControlYard answers through Caddy - Caddy checked ControlYard's certificate" ;;
            502) diagnose_remote; exit 1 ;;
            *) die "Through Caddy: HTTP ${code:-no answer} - look at: sudo journalctl -u caddy -n 30" ;;
        esac
        show_root_ca
    fi
    me=$(ip -4 route get "$REMOTE" 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')
    [[ -n $me ]] || me=$(hostname -I 2>/dev/null | awk '{print $1}')
    echo
    echo "${B}Last step, on the ControlYard host${Z} - so ControlYard sees each person's own address:"
    echo "  sudo ./caddy-setup.sh --trust ${me:-<the IP of this machine>}"
    ;;
trust)
    in_kit || die "--trust: run it on the ControlYard host (no ControlYard found - give its folder with --kit)"
    [[ $TRUST =~ ^[0-9a-fA-F.:/,]+$ ]] || die "--trust: the Caddy machine's IP (or several, comma-separated)"
    echo "ControlYard will take the client's address from $TRUST (and from nowhere else)."
    confirm
    ((DRY)) && { echo "  [dry-run] .env: CY_TRUSTED_PROXY=$TRUST"; exit 0; }
    setv CY_TRUSTED_PROXY "$TRUST"; ok ".env: CY_TRUSTED_PROXY=$TRUST"
    restart_kit
    compose logs --tail 40 "$(kit_name)" 2>/dev/null | grep 'Behind a proxy' | tail -1 | sed 's/^.*| */  /'
    echo "${G}Done.${Z} Check: sign in through Caddy, then Activity shows your PC's address."
    echo "Allow port $(kit_port) on this host only from $TRUST and your own machines in the Proxmox firewall"
    echo "of this VM - a firewall inside the host (ufw, firewalld) doesn't filter Docker's ports."
    ;;
status)
    echo "${B}Caddy${Z}"
    if have_caddy; then
        ok "installed: $(caddy version | awk '{print $1}'), service $(systemctl is-active caddy 2>/dev/null || echo unknown)"
    else warn "not installed"; fi
    if [[ -f $CADDYFILE ]] && grep -qF "$BEGIN" "$CADDYFILE"; then
        ok "ControlYard's block in $CADDYFILE:"
        awk -v b="$BEGIN" -v e="$END" '$0 == b {on = 1; next} $0 == e {on = 0} on' "$CADDYFILE" | sed 's/^/        /'
    else warn "no ControlYard block in $CADDYFILE"; fi
    echo "  firewall on this host: $(fw_kind)$([[ -f $STATE ]] && echo " - opened by this script: $(tr '\n' ' ' <"$STATE")")"
    if in_kit; then
        echo "${B}ControlYard${Z} ($KIT)"
        echo "  CY_TRUSTED_PROXY=$(getv CY_TRUSTED_PROXY)   CY_BIND=$(getv CY_BIND)   PORT=$(kit_port)"
        compose logs --tail 60 "$(kit_name)" 2>/dev/null | grep 'Behind a proxy' | tail -1 | sed 's/^.*| */  /'
    fi
    ;;
remove)
    echo "This takes ControlYard out of Caddy's configuration (Caddy itself and other sites stay)$(in_kit && echo ",
and ControlYard goes back to being reached directly, as before")."
    confirm
    if [[ -f $CADDYFILE ]] && grep -qF "$BEGIN" "$CADDYFILE"; then
        if ((DRY)); then echo "  [dry-run] would remove the block from $CADDYFILE"
        else
            cp -p "$CADDYFILE" "$CADDYFILE.before-remove-$(date +%Y%m%d-%H%M%S)"
            awk -v b="$BEGIN" -v e="$END" '$0 == b {skip = 1} !skip {print} $0 == e {skip = 0}' "$CADDYFILE" >"$CADDYFILE.new" &&
                cat "$CADDYFILE.new" >"$CADDYFILE" && rm -f "$CADDYFILE.new"
            if grep -q '[^[:space:]]' <(grep -v '^[[:space:]]*#' "$CADDYFILE" | grep -v 'skip_install_trust' | tr -d '{}'); then
                systemctl reload caddy 2>/dev/null || true
            else
                systemctl stop caddy 2>/dev/null || true   # nothing left for it to serve
            fi
            ok "removed from $CADDYFILE"
        fi
    else warn "no ControlYard block in $CADDYFILE"; fi
    ((DRY)) || close_firewall
    if in_kit && ((!DRY)); then
        setv CY_TRUSTED_PROXY ""; setv CY_BIND ""
        ok ".env: CY_TRUSTED_PROXY and CY_BIND removed"
        restart_kit
    fi
    echo "${G}Done.${Z}"
    ;;
esac
