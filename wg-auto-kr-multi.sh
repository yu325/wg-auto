cat >/root/wg-auto-kr-multi.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

BASE_PORT=51820
MTU_VALUE=1420
CLIENT_DNS="1.1.1.1,1.0.0.1"
MAX_NODES=5

green(){ echo -e "\033[32m$*\033[0m"; }
yellow(){ echo -e "\033[33m$*\033[0m"; }
red(){ echo -e "\033[31m$*\033[0m"; }

[[ "$(id -u)" = "0" ]] || { red "请用 root 运行"; exit 1; }

apt-get update -y
apt-get install -y wireguard wireguard-tools qrencode curl iptables ca-certificates

cat >/etc/sysctl.d/99-wireguard-multi.conf <<SYSCTL
net.ipv4.ip_forward=1
net.ipv6.conf.all.forwarding=1
net.ipv4.conf.all.rp_filter=2
SYSCTL
sysctl --system >/dev/null

PUB_NIC="$(ip route get 1.1.1.1 2>/dev/null | awk '/dev/ {for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
[[ -n "${PUB_NIC:-}" ]] || { red "自动识别默认出口网卡失败"; exit 1; }

green "默认出口网卡: $PUB_NIC"

mapfile -t SRC_IPS < <(
  ip -4 -o addr show dev "$PUB_NIC" scope global \
  | awk '{print $4}' \
  | cut -d/ -f1 \
  | sort -V
)

[[ "${#SRC_IPS[@]}" -gt 0 ]] || { red "在网卡 $PUB_NIC 上没有检测到可用 IPv4 地址"; exit 1; }

if [[ "${#SRC_IPS[@]}" -gt "$MAX_NODES" ]]; then
  SRC_IPS=("${SRC_IPS[@]:0:$MAX_NODES}")
fi

green "检测到的源地址:"
printf '  %s\n' "${SRC_IPS[@]}"
echo

probe_public_ip() {
  local src_ip="$1"
  local out=""
  local urls=(
    "https://api.ipify.org"
    "https://ipv4.icanhazip.com"
    "https://ifconfig.me/ip"
    "https://ip.sb"
  )

  for url in "${urls[@]}"; do
    out="$(curl -4 --noproxy '*' --interface "$src_ip" --connect-timeout 6 --max-time 12 -fsS "$url" 2>/dev/null | tr -d '\r\n ' || true)"
    if [[ "$out" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      echo "$out"
      return 0
    fi
  done
  return 1
}

declare -a ENDPOINT_IPS=()
for src in "${SRC_IPS[@]}"; do
  green "正在探测源地址 $src 对应的真实公网 IP ..."
  ep="$(probe_public_ip "$src" || true)"
  if [[ -z "${ep:-}" ]]; then
    red "探测失败：$src 没有拿到对应公网 IP"
    echo "这种情况一般有两种："
    echo "1. 这个地址没有单独映射公网"
    echo "2. 机房不是 1:1 出口，或者限制了源地址探测"
    exit 1
  fi
  ENDPOINT_IPS+=("$ep")
  echo "  $src  ->  $ep"
done
echo

if [[ "${#ENDPOINT_IPS[@]}" -ne "${#SRC_IPS[@]}" ]]; then
  red "源地址和探测到的公网 IP 数量不一致"
  exit 1
fi

uniq_count="$(printf '%s\n' "${ENDPOINT_IPS[@]}" | sort -u | wc -l)"
if [[ "$uniq_count" -lt "${#ENDPOINT_IPS[@]}" ]]; then
  yellow "警告：有多个源地址探测到了相同公网 IP"
  yellow "这说明机房未必是 1:1 独立公网映射，或者这些地址共用同一个出口"
  yellow "脚本仍会继续生成，但节点可能不是独立公网出口"
  echo
fi

if command -v ufw >/dev/null 2>&1; then
  if ufw status 2>/dev/null | grep -q "Status: active"; then
    ufw allow ${BASE_PORT}:$((BASE_PORT+${#SRC_IPS[@]}-1))/udp >/dev/null 2>&1 || true
  fi
fi

mkdir -p /etc/wireguard
chmod 700 /etc/wireguard

SUMMARY_FILE="/root/wg-node-summary.txt"
ALL_CLIENTS_FILE="/root/wg-all-clients.txt"
: > "$SUMMARY_FILE"
: > "$ALL_CLIENTS_FILE"

for ((i=1; i<=${#SRC_IPS[@]}; i++)); do
  iface="wg${i}"
  port=$((BASE_PORT+i-1))
  src_ip="${SRC_IPS[$((i-1))]}"
  endpoint_ip="${ENDPOINT_IPS[$((i-1))]}"

  net2=$((65+i))
  server_ip="10.${net2}.0.1/24"
  client_ip="10.${net2}.0.2/32"
  subnet="10.${net2}.0.0/24"

  server_key="/etc/wireguard/${iface}_server.key"
  server_pub="/etc/wireguard/${iface}_server.pub"
  client_key="/root/${iface}_client.key"
  client_pub="/root/${iface}_client.pub"
  psk_file="/etc/wireguard/${iface}.psk"
  server_conf="/etc/wireguard/${iface}.conf"
  client_conf="/root/${iface}-client.conf"
  qr_png="/root/${iface}-client.png"

  systemctl stop "wg-quick@${iface}" 2>/dev/null || true

  umask 077
  wg genkey | tee "$server_key" | wg pubkey > "$server_pub"
  wg genkey | tee "$client_key" | wg pubkey > "$client_pub"
  wg genpsk > "$psk_file"

  SERVER_PRIV="$(cat "$server_key")"
  SERVER_PUB="$(cat "$server_pub")"
  CLIENT_PRIV="$(cat "$client_key")"
  CLIENT_PUB="$(cat "$client_pub")"
  PSK_VAL="$(cat "$psk_file")"

  cat > "$server_conf" <<CONF
[Interface]
Address = ${server_ip}
ListenPort = ${port}
PrivateKey = ${SERVER_PRIV}
MTU = ${MTU_VALUE}
PostUp = iptables -A FORWARD -i %i -j ACCEPT; iptables -A FORWARD -o %i -j ACCEPT; iptables -t nat -A POSTROUTING -s ${subnet} -o ${PUB_NIC} -j SNAT --to-source ${src_ip}
PostDown = iptables -D FORWARD -i %i -j ACCEPT; iptables -D FORWARD -o %i -j ACCEPT; iptables -t nat -D POSTROUTING -s ${subnet} -o ${PUB_NIC} -j SNAT --to-source ${src_ip}

[Peer]
PublicKey = ${CLIENT_PUB}
PresharedKey = ${PSK_VAL}
AllowedIPs = ${client_ip}
CONF

  cat > "$client_conf" <<CONF
[Interface]
PrivateKey = ${CLIENT_PRIV}
Address = ${client_ip}
DNS = ${CLIENT_DNS}
MTU = ${MTU_VALUE}

[Peer]
PublicKey = ${SERVER_PUB}
PresharedKey = ${PSK_VAL}
Endpoint = ${endpoint_ip}:${port}
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
CONF

  chmod 600 "$server_conf" "$client_conf"

  qrencode -o "$qr_png" -r "$client_conf" >/dev/null 2>&1 || true

  systemctl enable "wg-quick@${iface}" >/dev/null 2>&1
  systemctl restart "wg-quick@${iface}"

  {
    echo "========================================"
    echo "节点名称: ${iface}"
    echo "服务器源地址: ${src_ip}"
    echo "客户端连接公网IP: ${endpoint_ip}"
    echo "端口: ${port}"
    echo "服务端配置: ${server_conf}"
    echo "客户端配置: ${client_conf}"
    echo "二维码: ${qr_png}"
    echo "========================================"
    echo
  } >> "$SUMMARY_FILE"

  {
    echo "########## ${iface} ##########"
    echo "服务器源地址: ${src_ip}"
    echo "客户端连接公网IP: ${endpoint_ip}"
    echo "端口: ${port}"
    cat "$client_conf"
    echo
  } >> "$ALL_CLIENTS_FILE"
done

green "安装完成"
echo
green "===== 节点汇总 ====="
cat "$SUMMARY_FILE"
echo
green "===== 客户端配置全文 ====="
cat "$ALL_CLIENTS_FILE"
echo
green "汇总文件: $SUMMARY_FILE"
green "配置总文件: $ALL_CLIENTS_FILE"
green "单独配置文件: /root/wg1-client.conf ~ /root/wg${#SRC_IPS[@]}-client.conf"
echo
green "===== 当前 WireGuard 状态 ====="
wg || true
EOF

chmod +x /root/wg-auto-kr-multi.sh
bash /root/wg-auto-kr-multi.sh
