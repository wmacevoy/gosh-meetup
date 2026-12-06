#!/usr/bin/env bash
# meetup-doctor.sh: checks a gosh meetup made by bin/meetup, and this machine's setup for it. A
# stopped server is normal (it stops itself after an idle hour): the doctor starts it (bin/meetup
# PROFILE touch) to check it, and leaves it running; it stops itself again an hour after the
# doctor's last datagram or login. Otherwise it changes nothing.
#
# Usage: ./meetup-doctor.sh [--dryrun] PROFILE      (PROFILE: the AWS CLI profile, as for bin/meetup)
#   --dryrun   start nothing: with the server stopped, check only this machine, AWS and the waker
#
# Its ssh login and STUN datagrams count as use, so a running server's idle hour starts again.
# Each line is OK, WARN, FAIL or INFO. Exit status: 0 if no FAIL, 1 otherwise.
#
# MEETUP_DOCTOR_MORE=FILE: a bash file of your own checks, sourced at the end (after the server's),
# for what is yours and not the meetup's: the machines that use it, say. It may call section, ok,
# warn, fail, info and relay (reads "LEVEL message" lines, as a server's checks print them), and
# read PROFILE, STATE, ALIAS, PORT, JUMP_PORT, DRYRUN, SIGNED (1 if signed in to AWS), ACCOUNT,
# SRV (the server's state: running, stopped, ...), A6, A4 and STARTED (1 if this run started it).
# The doctor runs from its own directory, so its paths are best made from ${BASH_SOURCE[0]}.
set -uo pipefail
cd "$(dirname "$0")"

PROFILE= DRYRUN=0
for a in "$@"; do
  case $a in
    --dryrun) DRYRUN=1 ;;
    -h|--help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "unknown option: $a" >&2; exit 2 ;;
    *) PROFILE=$a ;;
  esac
done
[ -n "$PROFILE" ] || { sed -n '7,8p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

# What is expected; the same defaults as bin/meetup.
GOSH_VERSION=${GOSH_VERSION:-0.3.1}
STATE=${MEETUP_STATE:-$HOME/.config/gosh-cloud/$PROFILE}
PORT=${MEETUP_PORT:-3478}
JUMP_PORT=${MEETUP_JUMP_PORT:-2222}  # where a machine with no way in keeps its reverse tunnel
ALIAS=gosh-meetup                    # the ssh alias, as bin/meetup writes it
HOSTKEY=${MEETUP_HOSTKEY:-ed25519}  # the kind of the kept host key: ed25519 or rsa
KEY=$STATE/ssh_host_${HOSTKEY}_key
KTYPE=ssh-$HOSTKEY
export MEETUP_STATE=$STATE

fails=0 warns=0
if [ -t 1 ]; then G=$'\e[32m' Y=$'\e[33m' R=$'\e[31m' B=$'\e[1m' N=$'\e[0m'; else G= Y= R= B= N=; fi
ok()   { printf '%s  OK%s   %s\n' "$G" "$N" "$*"; }
warn() { printf '%s  WARN%s %s\n' "$Y" "$N" "$*"; warns=$((warns+1)); }
fail() { printf '%s  FAIL%s %s\n' "$R" "$N" "$*"; fails=$((fails+1)); }
info() { printf '  INFO %s\n' "$*"; }
section() { printf '\n%s%s%s\n' "$B" "$*" "$N"; }
relay() {  # "LEVEL message" lines on stdin, each as its own OK, WARN, FAIL or INFO
  local line lvl msg
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    lvl=${line%% *} msg=${line#* }
    case $lvl in OK) ok "$msg" ;; WARN) warn "$msg" ;; FAIL) fail "$msg" ;; *) info "$msg" ;; esac
  done
}
mode() { stat -f %Lp "$1" 2>/dev/null || stat -c %a "$1"; }

# stun <address>: one STUN binding request by UDP; prints the address the meetup saw, or fails.
stun() {
  python3 -I - "$1" "$PORT" <<'PY'
import os, socket, struct, sys, ipaddress
host, port = sys.argv[1], int(sys.argv[2])
fam = socket.AF_INET6 if ipaddress.ip_address(host).version == 6 else socket.AF_INET
s = socket.socket(fam, socket.SOCK_DGRAM); s.settimeout(3)
tid = os.urandom(12)
try:
    for _ in range(2):
        s.sendto(struct.pack('!HHI', 1, 0, 0x2112A442) + tid, (host, port))
        try: data, _ = s.recvfrom(2048); break
        except socket.timeout: data = b''
except OSError as e:
    print(f'cannot send: {e.strerror}'); sys.exit(2)
if len(data) < 20 or data[8:20] != tid or struct.unpack('!H', data[:2])[0] != 0x0101:
    print('no answer'); sys.exit(1)
i = 20
while i + 4 <= len(data):
    t, l = struct.unpack('!HH', data[i:i+4]); v = data[i+4:i+4+l]
    if t == 0x0020:  # XOR-MAPPED-ADDRESS
        p = struct.unpack('!H', v[2:4])[0] ^ 0x2112
        x = (0x2112A442).to_bytes(4, 'big') + tid
        a = bytes(b ^ x[k] for k, b in enumerate(v[4:]))
        print(f'{ipaddress.ip_address(a)} port {p}'); sys.exit(0)
    i += 4 + l + (-l % 4)
print('answered'); sys.exit(0)
PY
}

# ---------------------------------------------------------------- this machine
section "This machine (state $STATE)"

if v=$(gosh --version 2>/dev/null | head -1); then
  case $v in *"v$GOSH_VERSION"*) ok "gosh client: $v" ;; *) warn "gosh client is '$v', expected v$GOSH_VERSION" ;; esac
else
  warn "gosh is not on this PATH"
fi

LABEL=
if [ -f "$KEY" ] && [ -f "$KEY.pub" ]; then
  [ "$(mode "$KEY")" = 600 ] && ok "kept host key $KEY (mode 600)" || warn "kept host key $KEY is not mode 600"
  case $(mode "$STATE") in 700) ;; *) warn "$STATE is mode $(mode "$STATE"), not 700: it holds secrets" ;; esac
  head -c 10 "$KEY" | grep -q GITCRYPT && fail "$KEY is still encrypted: git-crypt unlock"
  i=$(cut -d' ' -f2 "$KEY.pub" | openssl base64 -d -A | openssl dgst -sha256 -binary | head -c 8 | xxd -p)
  LABEL="${i:0:4}-${i:4:4}-${i:8:4}-${i:12:4}"
  info "the key gives the host half $LABEL"
else
  fail "no kept host key at $KEY (bin/meetup $PROFILE key; or MEETUP_STATE is not where it is kept)"
fi

# The alias: bin/meetup's ssh_config through an Include, or one of your own, so long as ssh
# checks the server against the kept key.
cfg=$(ssh -G "$ALIAS" 2>/dev/null)
host=$(awk '$1=="hostname"{print $2}' <<<"$cfg")
hka=$(awk '$1=="hostkeyalias"{print $2}' <<<"$cfg")
if [ "$host" = "$ALIAS" ]; then
  fail "ssh has no alias $ALIAS: at the top of ~/.ssh/config, Include ~/.config/gosh-cloud/*/ssh_config (bin/meetup writes it at install and touch)"
else
  case $host in
    *:*) case $host in *":${LABEL//-/:}") ok "ssh alias $ALIAS: $host (IPv6; ends in the key's host half)" ;;
           *) fail "ssh alias $ALIAS: $host does not end in the key's host half $LABEL" ;; esac ;;
    *[a-z]*) case $host in "$LABEL".*) ok "ssh alias $ALIAS: $host (named after the key's host half)" ;;
           *) fail "ssh alias $ALIAS: $host is not named after the key's host half $LABEL" ;; esac ;;
    *) ok "ssh alias $ALIAS: $host (IPv4, the address that last answered here; a new one at each start)" ;;
  esac
  if [ -f "$KEY.pub" ]; then
    want=$(cut -d' ' -f2 "$KEY.pub") kh=
    for f in $(awk '$1=="userknownhostsfile"{$1=""; print}' <<<"$cfg"); do
      f=${f/#\~/$HOME}
      kh=$(ssh-keygen -F "${hka:-$host}" -f "$f" 2>/dev/null | grep -v '^#' | awk -v t="$KTYPE" '$2==t{print $3; exit}')
      [ -n "$kh" ] && break
    done
    if [ "$kh" = "$want" ]; then ok "known_hosts holds the kept key for ${hka:-$host}"
    elif [ -z "$kh" ]; then fail "no known_hosts has an $HOSTKEY key for ${hka:-$host}: ssh $ALIAS would ask"
    else fail "known_hosts has a different key for ${hka:-$host} than $KEY.pub"; fi
  fi
fi

# The waker: a POST without the secret gets 401, which shows it is there and starts nothing.
WAKE_NAME=
if [ -f "$STATE/wake.env" ] && [ -f "$STATE/wake-secret" ]; then
  wurl=$(sed -n 's/^MEETUP_WAKE_URL=//p' "$STATE/wake.env")
  WAKE_NAME=$(sed -n 's/^MEETUP_NAME=//p' "$STATE/wake.env")
  if head -c 10 "$STATE/wake-secret" | grep -q GITCRYPT; then fail "$STATE/wake-secret is still encrypted: git-crypt unlock"
  else
    wc=$(curl -s -o /dev/null -m 20 -X POST -w '%{http_code}' "$wurl")
    if [ "$wc" = 401 ]; then ok "the waker answers at its URL (401 without the secret): touch needs no AWS login"
    else fail "the waker at $wurl answered '$wc' to a POST without the secret, not 401"; fi
  fi
else
  warn "no waker set up ($STATE/wake.env): touch needs an AWS login (bin/meetup $PROFILE wake-setup)"
fi

# ---------------------------------------------------------------- AWS
section "AWS (profile $PROFILE)"

SRV= A6= A4= STARTED= SIGNED= ACCOUNT=
status() {
  if out=$(bin/meetup "$PROFILE" status 2>&1); then st=0; else st=$?; fi
  SRV=$(awk '$1=="server"{print $3}' <<<"$out")
  A6=$(awk '$1=="address"{print $2}' <<<"$out" | tr -d ,)
  A4=$(awk '$1=="IPv4"{print $3}' <<<"$out")
}
if acct=$(AWS_PROFILE=$PROFILE aws sts get-caller-identity --query Account --output text 2>/dev/null); then
  SIGNED=1 ACCOUNT=$acct
  ok "signed in: account $acct"
  status
  if [ "$SRV" = stopped ] && [ "$DRYRUN" = 0 ]; then
    info "server stopped (as it is after an idle hour): starting it to check it"
    while IFS= read -r l; do info "${l#meetup: }"; done < <(bin/meetup "$PROFILE" touch 2>&1)
    STARTED=1
    status
  fi
  while IFS= read -r l; do info "${l#meetup: }"; done <<<"$out"
  if [ "$st" = 0 ]; then ok "bin/meetup status: what exists is as the key gives"
  else fail "bin/meetup status found a fault (above)"; fi
  case $SRV in
    running) ok "server running${STARTED:+ (started by this doctor; it stops itself after an idle hour)}" ;;
    stopped) info "server stopped, as it is after an idle hour (--dryrun: not started)" ;;
    pending|stopping) warn "server $SRV: run this again in a minute" ;;
    *) fail "no server: bin/meetup $PROFILE up, then install" ;;
  esac
else
  fail "not signed in to AWS for profile $PROFILE (aws login): AWS and the waker's role not checked"
fi

# ---------------------------------------------------------------- the waker's role
# wake-check: the role may start this server and nothing else, and the waker names this server.
# A server made again by `up` has a new id, and a waker still naming the old one cannot start it:
# the "id drift" line.
if [ -n "$SIGNED" ] && [ -f "$STATE/wake.env" ]; then
  section "The waker's role (bin/meetup $PROFILE wake-check)"
  while IFS= read -r l; do
    case $l in
      "  OK   "*) ok "${l#  OK   }" ;;
      "  WARN "*) warn "${l#  WARN }" ;;
      "  FAIL "*) fail "${l#  FAIL }" ;;
      "meetup: "*" checks failed") ;;
      *) info "${l#meetup: }" ;;
    esac
  done < <(bin/meetup "$PROFILE" wake-check 2>&1)
fi

# ---------------------------------------------------------------- DNS, if it has a name
if [ -n "$WAKE_NAME" ]; then
  section "DNS ($WAKE_NAME)"
  # Asked of the zone's own name server, so a resolver's cached A from before a start does not count.
  ns=$(dig +short NS "${WAKE_NAME#*.}" @1.1.1.1 2>/dev/null | head -1)
  d6=$(dig +short AAAA "$WAKE_NAME" @"${ns:-1.1.1.1}" 2>/dev/null | head -1)
  d4=$(dig +short A "$WAKE_NAME" @"${ns:-1.1.1.1}" 2>/dev/null | head -1)
  if [ -z "$d6" ]; then fail "$WAKE_NAME has no AAAA (is its zone delegated?)"
  elif [ -n "$A6" ] && [ "$d6" != "$A6" ]; then fail "$WAKE_NAME AAAA $d6, but the server is at $A6: bin/meetup $PROFILE dns"
  else ok "$WAKE_NAME AAAA $d6"; fi
  if [ "$SRV" = running ] && [ -n "$A4" ] && [ "$d4" != "$A4" ]; then
    fail "$WAKE_NAME A ${d4:-none}, but the server's IPv4 address is $A4: bin/meetup $PROFILE dns"
  elif [ -n "$d4" ]; then ok "$WAKE_NAME A $d4${A4:+ (the IPv4 address the server has)}"; fi
fi

# ---------------------------------------------------------------- the server
if [ "$SRV" = running ]; then
  section "Server $ALIAS"

  if [ -n "$STARTED" ]; then  # sshd takes a few seconds after the meetup answers
    for _ in $(seq 1 20); do
      ssh -o ConnectTimeout=5 -o BatchMode=yes "$ALIAS" true 2>/dev/null && break
      sleep 3
    done
    # A reverse tunnel (bin/meetup jump) reconnects on its own after a start: give it a minute.
    for _ in $(seq 1 20); do
      ssh -o BatchMode=yes "$ALIAS" "id tunnel >/dev/null 2>&1 || exit 0; netstat -lnt 2>/dev/null | grep -qE '(127\.0\.0\.1|::1)[:.]$JUMP_PORT[[:space:]]'" 2>/dev/null && break
      sleep 3
    done
  fi

  for a in $A6 $A4; do
    if r=$(stun "$a"); then ok "STUN on $a:$PORT answers: it sees us as $r"
    else
      case $r in "cannot send"*) info "STUN on $a: $r (no IPv6 on this network?)" ;;
        *) fail "STUN on $a:$PORT: $r" ;; esac
    fi
  done

  if ! ssh -o ConnectTimeout=15 -o BatchMode=yes -o StrictHostKeyChecking=yes "$ALIAS" true 2>/dev/null; then
    fail "ssh $ALIAS does not log in against the kept host key"
  else
    ok "ssh $ALIAS logs in against the kept host key"
    out=$(ssh -o BatchMode=yes "$ALIAS" GOSH_VERSION="$GOSH_VERSION" PORT="$PORT" JUMP_PORT="$JUMP_PORT" sh -s <<'REMOTE'
PATH="$HOME/.local/bin:$PATH"
say() { printf '%s %s\n' "$1" "$2"; }
S=sudo; command -v sudo >/dev/null 2>&1 || S=doas
root() { $S -n "$@" 2>/dev/null; }

say INFO "$(. /etc/os-release; echo "$PRETTY_NAME"), up $(uptime | sed 's/.*up *//; s/, *load.*//')"
if v=$(gosh-server --version 2>/dev/null | head -1); then
  case $v in *"v$GOSH_VERSION"*) say OK "$v" ;; *) say WARN "$v, expected v$GOSH_VERSION" ;; esac
else
  say FAIL "gosh-server not found in ~/.local/bin"
fi

if command -v rc-service >/dev/null 2>&1; then
  rc-service gosh-meetup status >/dev/null 2>&1 || root rc-service gosh-meetup status >/dev/null \
    && say OK "service gosh-meetup started (OpenRC)" || say FAIL "service gosh-meetup is not started"
  rc-update show boot 2>/dev/null | grep -q ' gosh-meetup ' && say OK "gosh-meetup starts early, in the boot runlevel" \
    || say WARN "gosh-meetup is not in the boot runlevel: it waits for the network, ~8 s more at each start"
  t=$(sed -n 's/^GRUB_TIMEOUT=//p' /etc/default/grub 2>/dev/null)
  [ "$t" = 0 ] && say OK "no boot menu wait (GRUB_TIMEOUT=0)" || say WARN "the boot menu waits ${t:-?} s at each start (GRUB_TIMEOUT; see bin/meetup install)"
  grep -qx noarp /etc/dhcpcd.conf 2>/dev/null && say OK "dhcpcd does not ARP-probe its lease (noarp)" \
    || say WARN "dhcpcd ARP-probes its lease: IPv4 answers ~5 s later at each start (noarp in /etc/dhcpcd.conf)"
  if c=$(root crontab -l -u root); then
    printf '%s\n' "$c" | grep -q gosh-meetup-idle && say OK "idle check in root's crontab" \
      || say WARN "no idle check in root's crontab: the server will not stop itself"
    rc-service crond status >/dev/null 2>&1 || root rc-service crond status >/dev/null \
      && say OK "crond started" || say FAIL "crond is not started: the idle check never runs"
  else
    say INFO "cannot read root's crontab without a password: idle check not checked"
  fi
else
  systemctl is-active -q gosh-meetup.service && say OK "service gosh-meetup active (systemd)" || say FAIL "service gosh-meetup not active"
  systemctl is-active -q gosh-meetup-idle.timer && say OK "idle check timer active" || say WARN "idle check timer not active: the server will not stop itself"
fi
[ -r /run/gosh-meetup-idle/idle ] && say INFO "idle for $(cat /run/gosh-meetup-idle/idle) minutes (this login sets it back to 0 at the next check)"

if netstat -lnu 2>/dev/null | grep -qE "[:.]$PORT[[:space:]]"; then say OK "listening on UDP $PORT"
else say FAIL "nothing listening on UDP $PORT"; fi

if id tunnel >/dev/null 2>&1; then
  if netstat -lnt 2>/dev/null | grep -qE "(127\.0\.0\.1|::1)[:.]$JUMP_PORT[[:space:]]"; then
    say OK "a reverse tunnel is open on loopback port $JUMP_PORT"
  else
    say WARN "nothing on loopback port $JUMP_PORT: the machine behind it has not reconnected yet (or is set to another port)"
  fi
else
  say INFO "no user tunnel: bin/meetup ... jump has not been run (needed only for a machine with no way in)"
fi

use=$(df -P / | awk 'NR==2 {sub("%","",$5); print $5}')
if [ "$use" -ge 95 ]; then say FAIL "disk / is $use% full"
elif [ "$use" -ge 85 ]; then say WARN "disk / is $use% full"
else say OK "disk / is $use% full"; fi
REMOTE
    )
    relay <<<"$out"
  fi
fi

if [ -n "${MEETUP_DOCTOR_MORE:-}" ]; then
  # shellcheck disable=SC1090
  if [ -r "$MEETUP_DOCTOR_MORE" ]; then . "$MEETUP_DOCTOR_MORE"
  else fail "MEETUP_DOCTOR_MORE: cannot read $MEETUP_DOCTOR_MORE"; fi
fi

printf '\n%s%d FAIL, %d WARN%s\n' "$B" "$fails" "$warns" "$N"
[ "$fails" -eq 0 ]
