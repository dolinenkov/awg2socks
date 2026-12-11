#!/usr/bin/env bash
#
# gen-awg31.sh - generate a server + client config pair for AmneziaWG 3.1
#
# Generates: server & client X25519 key pairs, a preshared key (PSK) and a
# HeaderProtectionKey (shared 32-byte secret, AmneziaWG 3.x), plus randomized
# obfuscation parameters (Jc/Jmin/Jmax, S1-S4, H1-H4, ContentPaddingAddition,
# RandomTrailers, DisableCookies).
#
# Key tooling: uses `awg` if present, else `wg`, else falls back to `openssl`.
#
set -euo pipefail
umask 077

OUTDIR="./awg-config"
IFNAME="awg0"
ENDPOINT_HOST=""
PORT=""
SERVER_ADDR=""
CLIENT_ADDR=""
CLIENT_DNS="1.1.1.1, 9.9.9.9"
MTU="1280"
WAN_IF=""
NAT=1
AWG2SOCKS=0
RANDOM_TRAILERS=1
CONTENT_PADDING="0-64"      # ContentPaddingAddition range (uint16, max 65535)

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]

  -e HOST   server public IP/hostname for the client's Endpoint
  -p PORT   server ListenPort (default: random 20000-60000)
  -o DIR    output directory (default: $OUTDIR)
  -n NAME   interface name used in the install hint (default: $IFNAME)
  -S ADDR   server tunnel address (default: 10.8.1.1/24; 10.8.0.1/24 with -s)
  -C ADDR   client tunnel address (default: 10.8.1.2/32; 10.8.0.2/32 with -s)
  -d DNS    client DNS (default: $CLIENT_DNS)
  -m MTU    client MTU (default: $MTU)
  -i IFACE  server WAN interface for NAT rules (default: auto-detect)
  -N        do not add iptables NAT/forward PostUp/PostDown rules
  -s        awg2socks mode (github.com/dolinenkov/awg2socks): server config in
            "awg setconf" format (no Address/PostUp/PostDown/DNS/MTU), awg2socks
            default subnet 10.8.0.0/24, prints the matching compose settings
  -t        disable RandomTrailers (then S1-S4 are generated as distinct values)
  -h        this help
EOF
}

while getopts "e:p:o:n:S:C:d:m:i:Nsth" opt; do
  case "$opt" in
    e) ENDPOINT_HOST=$OPTARG ;;
    p) PORT=$OPTARG ;;
    o) OUTDIR=$OPTARG ;;
    n) IFNAME=$OPTARG ;;
    S) SERVER_ADDR=$OPTARG ;;
    C) CLIENT_ADDR=$OPTARG ;;
    d) CLIENT_DNS=$OPTARG ;;
    m) MTU=$OPTARG ;;
    i) WAN_IF=$OPTARG ;;
    N) NAT=0 ;;
    s) AWG2SOCKS=1; NAT=0 ;;
    t) RANDOM_TRAILERS=0 ;;
    h) usage; exit 0 ;;
    *) usage; exit 1 ;;
  esac
done

if [[ -z "$SERVER_ADDR" ]]; then
  if [[ $AWG2SOCKS -eq 1 ]]; then SERVER_ADDR="10.8.0.1/24"; else SERVER_ADDR="10.8.1.1/24"; fi
fi
if [[ -z "$CLIENT_ADDR" ]]; then
  if [[ $AWG2SOCKS -eq 1 ]]; then CLIENT_ADDR="10.8.0.2/32"; else CLIENT_ADDR="10.8.1.2/32"; fi
fi

# ---------- helpers ----------

# network address (CIDR) of an IPv4 interface address, e.g. 10.8.0.1/24 -> 10.8.0.0/24
net_of() {
  local ip=${1%/*} len=${1#*/} a b c d mask n
  IFS=. read -r a b c d <<<"$ip"
  mask=$(( (0xFFFFFFFF << (32 - len)) & 0xFFFFFFFF ))
  n=$(( ((a << 24) | (b << 16) | (c << 8) | d) & mask ))
  echo "$(( (n >> 24) & 255 )).$(( (n >> 16) & 255 )).$(( (n >> 8) & 255 )).$(( n & 255 ))/$len"
}

# random integer in [lo, hi] from /dev/urandom
rnd() {
  local lo=$1 hi=$2 r
  r=$(od -An -N4 -tu4 /dev/urandom | tr -d ' ')
  echo $(( lo + r % (hi - lo + 1) ))
}

rand_b64_32() { head -c 32 /dev/urandom | base64; }

# --- key generation backends ---
if command -v awg >/dev/null 2>&1; then
  KEYTOOL="awg"
  genkey() { awg genkey; }
  pubkey() { awg pubkey; }
  genpsk() { awg genpsk; }
elif command -v wg >/dev/null 2>&1; then
  KEYTOOL="wg"
  genkey() { wg genkey; }
  pubkey() { wg pubkey; }
  genpsk() { wg genpsk; }
elif command -v openssl >/dev/null 2>&1; then
  KEYTOOL="openssl"
  genkey() {
    # raw 32-byte X25519 private key = last 32 bytes of the PKCS#8 DER
    openssl genpkey -algorithm X25519 -outform DER | tail -c 32 | base64
  }
  pubkey() {
    # stdin: base64 private key. Rebuild PKCS#8 DER around it, extract pubkey.
    { printf '\x30\x2e\x02\x01\x00\x30\x05\x06\x03\x2b\x65\x6e\x04\x22\x04\x20'
      base64 -d; } \
      | openssl pkey -inform DER -pubout -outform DER | tail -c 32 | base64
  }
  genpsk() { rand_b64_32; }
else
  echo "error: need one of: awg, wg, openssl" >&2
  exit 1
fi

# ---------- sanity ----------
if [[ -z "$PORT" ]]; then PORT=$(rnd 20000 60000); fi
if [[ -z "$ENDPOINT_HOST" ]]; then
  ENDPOINT_HOST="YOUR_SERVER_IP"
  echo "note: no -e given, Endpoint will be a placeholder you must edit" >&2
fi
ENDPOINT_FMT=$ENDPOINT_HOST
[[ "$ENDPOINT_HOST" == *:* && "$ENDPOINT_HOST" != \[* ]] && ENDPOINT_FMT="[$ENDPOINT_HOST]"
ENDPOINT="${ENDPOINT_FMT}:${PORT}"

if [[ $NAT -eq 1 && -z "$WAN_IF" ]]; then
  WAN_IF=$(ip -o route get 1.1.1.1 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1 || true)
  WAN_IF=${WAN_IF:-eth0}
fi

# ---------- keys ----------
SERVER_PRIV=$(genkey)
SERVER_PUB=$(printf '%s' "$SERVER_PRIV" | pubkey)
CLIENT_PRIV=$(genkey)
CLIENT_PUB=$(printf '%s' "$CLIENT_PRIV" | pubkey)
PSK=$(genpsk)
HPK=$(rand_b64_32)            # HeaderProtectionKey: must be identical on both sides

# ---------- obfuscation parameters ----------
JC=$(rnd 4 8)
JMIN=$(rnd 64 128)
JMAX=$(rnd 512 1000)

# S1-S4: must be >= 12 for Header Protection (nonce = first 12 bytes of the prefix).
if [[ $RANDOM_TRAILERS -eq 1 ]]; then
  # docs recommend identical S1-S4 when RandomTrailers is used
  S=$(rnd 12 64)
  S1=$S; S2=$S; S3=$S; S4=$S
  TRAILERS="on"
else
  while :; do
    S1=$(rnd 12 64); S2=$(rnd 12 64); S3=$(rnd 12 64); S4=$(rnd 12 64)
    # avoid S1+56==S2 (Init/Response size collision) and duplicate values
    [[ $((S1 + 56)) -ne $S2 ]] || continue
    [[ $S1 -ne $S2 && $S1 -ne $S3 && $S1 -ne $S4 && $S2 -ne $S3 && $S2 -ne $S4 && $S3 -ne $S4 ]] || continue
    break
  done
  TRAILERS="off"
fi

# With Header Protection the docs recommend leaving H1-H4 at compat values 1-4
H1=1; H2=2; H3=3; H4=4

# Parameters that must match on both ends
shared_params() {
  cat <<EOF
S1 = $S1
S2 = $S2
S3 = $S3
S4 = $S4
H1 = $H1
H2 = $H2
H3 = $H3
H4 = $H4
HeaderProtectionKey = $HPK
ContentPaddingAddition = $CONTENT_PADDING
RandomTrailers = $TRAILERS
DisableCookies = on
EOF
}

# ---------- write configs ----------
mkdir -p "$OUTDIR"
SERVER_CONF="$OUTDIR/awg-server.conf"
CLIENT_CONF="$OUTDIR/awg-client.conf"

{
  cat <<EOF
[Interface]
PrivateKey = $SERVER_PRIV
EOF
  if [[ $AWG2SOCKS -eq 0 ]]; then echo "Address = $SERVER_ADDR"; fi
  cat <<EOF
ListenPort = $PORT
Jc = $JC
Jmin = $JMIN
Jmax = $JMAX
EOF
  shared_params
  if [[ $NAT -eq 1 ]]; then
    cat <<EOF
PostUp = iptables -A FORWARD -i %i -j ACCEPT; iptables -A FORWARD -o %i -j ACCEPT; iptables -t nat -A POSTROUTING -s $SERVER_ADDR -o $WAN_IF -j MASQUERADE
PostDown = iptables -D FORWARD -i %i -j ACCEPT; iptables -D FORWARD -o %i -j ACCEPT; iptables -t nat -D POSTROUTING -s $SERVER_ADDR -o $WAN_IF -j MASQUERADE
EOF
  fi
  cat <<EOF

[Peer]
# client
PublicKey = $CLIENT_PUB
PresharedKey = $PSK
AllowedIPs = $CLIENT_ADDR
EOF
} > "$SERVER_CONF"

{
  cat <<EOF
[Interface]
PrivateKey = $CLIENT_PRIV
Address = $CLIENT_ADDR
DNS = $CLIENT_DNS
MTU = $MTU
Jc = $JC
Jmin = $JMIN
Jmax = $JMAX
EOF
  shared_params
  cat <<EOF
# Optional client-side signature packets (CPS format), e.g.:
# I1 = <b 0x...><r 20>
# Generate a real signature (don't reuse doc examples).

[Peer]
PublicKey = $SERVER_PUB
PresharedKey = $PSK
Endpoint = $ENDPOINT
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25
EOF
} > "$CLIENT_CONF"

chmod 600 "$SERVER_CONF" "$CLIENT_CONF"

cat <<EOF
Generated (key tool: $KEYTOOL):
  server: $SERVER_CONF
  client: $CLIENT_CONF
  endpoint: $ENDPOINT

EOF
if [[ $AWG2SOCKS -eq 1 ]]; then
  cat <<EOF
Mode: awg2socks. Server file is in "awg setconf" format (no Address/PostUp/DNS/MTU).
  compose volume:  ./awg-server.conf:/etc/awg/awg0.conf:ro
  compose env:     AWG_ADDR=$SERVER_ADDR
                   CLIENT_SUBNET=$(net_of "$SERVER_ADDR")
                   AWG_MTU=$MTU
  The client's DNS is only a dummy target: Mihomo's dns-out rule answers it.
  Build awg2socks with AWG_GO_REF / AWG_TOOLS_REF pinned to 3.1 tags, or
  "awg setconf" will reject HeaderProtectionKey and the other 3.1 keys.
EOF
else
  cat <<EOF
Server side:  copy awg-server.conf to /etc/amnezia/amneziawg/$IFNAME.conf, then
              sysctl -w net.ipv4.ip_forward=1 && awg-quick up $IFNAME
EOF
fi
cat <<EOF
Requires AmneziaWG 3.1-capable amneziawg-tools / amneziawg-go / kernel module
on the server AND a 3.1-capable client (older builds reject these keys).
EOF

