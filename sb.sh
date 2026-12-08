#!/usr/bin/env bash
# sb - 轻量 sing-box (Hysteria2 + VLESS-REALITY) + Cloudflare Argo 管理脚本
# Author: flyto23
# License: GPL-3.0

SB_VER="v1.2.0"
SB_REPO="flyto23/sb"
SB_RAW="https://raw.githubusercontent.com/${SB_REPO}/main/sb.sh"
SB_API="https://api.github.com/repos/${SB_REPO}/contents/sb.sh?ref=main"
SB_CORE_FALLBACK="v1.14.8"

SB_DIR="${SB_DIR:-/etc/sb}"
SB_CORE="$SB_DIR/bin/sing-box"
SB_CONFIG="$SB_DIR/config.json"
SB_META="$SB_DIR/meta.conf"
SB_CERT="$SB_DIR/tls/cert.pem"
SB_KEY="$SB_DIR/tls/key.pem"
SB_LINKS="$SB_DIR/links.txt"
SB_CLASH="$SB_DIR/clash.yaml"
SB_THRONE="$SB_DIR/throne.json"
SB_LOG="/var/log/sb"
SB_BIN="/usr/local/bin/sb"

ARGO_BIN="$SB_DIR/bin/cloudflared"
ARGO_CFG="$SB_DIR/argo.yml"
ARGO_LOG="$SB_DIR/argo.log"
ARGO_PID="$SB_DIR/argo.pid"

HY2_PORT=55201
VLESS_PORT=55202
HY2_SNI="www.bing.com"
REALITY_SNI="www.microsoft.com"

if [[ -t 1 ]]; then
    C_RED=$'\033[31m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_CYAN=$'\033[36m'
    C_GREY=$'\033[90m'
    C_BOLD=$'\033[1m'
    C_END=$'\033[0m'
else
    C_RED='' C_GREEN='' C_YELLOW='' C_CYAN='' C_GREY='' C_BOLD='' C_END=''
fi

err() {
    echo -e "${C_RED}错误:${C_END} $*" >&2
    exit 1
}

info() { echo -e "${C_CYAN}$*${C_END}"; }
ok() { echo -e "${C_GREEN}$*${C_END}"; }
warn() { echo -e "${C_YELLOW}$*${C_END}"; }

pause() {
    echo
    read -rp "按回车继续..." _
}

clear_screen() {
    [[ -t 1 ]] && clear 2>/dev/null
    return 0
}

confirm() {
    local a
    read -rp "$1 [y/N]: " a
    [[ $a == [yY] || $a == yes ]]
}

check_root() {
    [[ ${EUID:-$(id -u)} -eq 0 ]] || err "请使用 root 运行"
}

# ---------------------------------------------------------------- 基础环境
detect_pm() {
    PM=""
    local c
    for c in apt-get dnf yum zypper apk; do
        if command -v "$c" >/dev/null 2>&1; then
            PM=$c
            break
        fi
    done
}

pkg_install() {
    [[ $PM ]] || err "未找到可用的包管理器"
    case $PM in
    apt-get)
        apt-get update -qq >/dev/null 2>&1
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" >/dev/null 2>&1
        ;;
    dnf | yum)
        "$PM" install -y "$@" >/dev/null 2>&1
        ;;
    zypper)
        zypper --non-interactive install -y "$@" >/dev/null 2>&1
        ;;
    apk)
        apk update >/dev/null 2>&1
        apk add "$@" >/dev/null 2>&1
        ;;
    esac
}

ensure_deps() {
    local need=() c
    for c in curl tar; do
        command -v "$c" >/dev/null 2>&1 || need+=("$c")
    done
    if [[ ! -f /etc/ssl/certs/ca-certificates.crt && ! -f /etc/pki/tls/certs/ca-bundle.crt ]]; then
        need+=(ca-certificates)
    fi
    if [[ ${#need[@]} -gt 0 ]]; then
        info "安装依赖: ${need[*]}"
        pkg_install "${need[@]}" || err "依赖安装失败，请手动安装: ${need[*]}"
    fi
    command -v curl >/dev/null 2>&1 || err "缺少 curl"
    command -v tar >/dev/null 2>&1 || err "缺少 tar"
}

detect_arch() {
    case $(uname -m) in
    x86_64 | amd64) ARCH=amd64 ;;
    aarch64 | arm64 | armv8*) ARCH=arm64 ;;
    armv7l | armv7) ARCH=armv7 ;;
    *) err "暂不支持此架构: $(uname -m)（仅支持 amd64 / arm64 / armv7）" ;;
    esac
}

detect_init() {
    if command -v systemctl >/dev/null 2>&1; then
        INIT=systemd
    elif command -v rc-service >/dev/null 2>&1; then
        INIT=openrc
    else
        err "需要 systemd 或 OpenRC"
    fi
}

# ---------------------------------------------------------------- 下载 / 安装
http_get() {
    # http_get URL [输出文件]
    local url=$1 out=${2:-}
    if [[ $out ]]; then
        curl -fsSL --retry 3 --connect-timeout 15 -o "$out" "$url"
    else
        curl -fsSL --retry 3 --connect-timeout 15 "$url"
    fi
}

fetch_script() {
    # 优先走 GitHub API 原始内容，避免 raw 分支缓存；失败时回退 raw
    local out=$1
    if curl -fsSL --retry 2 --connect-timeout 15 \
        -H "Accept: application/vnd.github.raw" \
        -H "User-Agent: sb-script" \
        "$SB_API" -o "$out"; then
        return 0
    fi
    curl -fsSL --retry 3 --connect-timeout 15 -o "$out" "${SB_RAW}?v=$(date +%s)"
}

latest_core_ver() {
    local v
    v=$(http_get "https://api.github.com/repos/SagerNet/sing-box/releases/latest" 2>/dev/null |
        sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1)
    [[ $v ]] || v=$SB_CORE_FALLBACK
    printf '%s\n' "$v"
}

install_core() {
    local ver tmp url libc=""
    ver=$(latest_core_ver)
    tmp=$(mktemp -d) || err "mktemp 失败"
    [[ $PM == apk ]] && libc="-musl"
    url="https://github.com/SagerNet/sing-box/releases/download/${ver}/sing-box-${ver#v}-linux-${ARCH}${libc}.tar.gz"
    info "下载 sing-box ${ver} ..."
    if ! http_get "$url" "$tmp/core.tar.gz"; then
        rm -rf "$tmp"
        err "下载失败: $url"
    fi
    tar -xzf "$tmp/core.tar.gz" -C "$tmp" --strip-components=1 || {
        rm -rf "$tmp"
        err "解压 sing-box 失败"
    }
    mkdir -p "$SB_DIR/bin"
    mv -f "$tmp/sing-box" "$SB_CORE" || {
        rm -rf "$tmp"
        err "安装 sing-box 失败"
    }
    chmod 755 "$SB_CORE"
    rm -rf "$tmp"
    "$SB_CORE" version >/dev/null 2>&1 || err "sing-box 无法运行"
    ok "sing-box ${ver} 安装完成"
}

core_ver() {
    [[ -x $SB_CORE ]] || {
        echo "未安装"
        return
    }
    "$SB_CORE" version 2>/dev/null | head -n1 | awk '{print $3}'
}

install_self() {
    local src="" tmp="" real
    if [[ -f $0 && $0 != /dev/fd/* && $0 != /proc/*/fd/* ]]; then
        src=$(readlink -f "$0" 2>/dev/null || echo "$0")
    else
        tmp=$(mktemp) || err "mktemp 失败"
        fetch_script "$tmp" || {
            rm -f "$tmp"
            err "下载脚本失败: $SB_RAW"
        }
        src=$tmp
    fi
    real=$(readlink -f "$SB_DIR/sb.sh" 2>/dev/null || echo "$SB_DIR/sb.sh")
    if [[ $src != "$real" && $src != "$SB_DIR/sb.sh" ]]; then
        cp -f "$src" "$SB_DIR/sb.sh" || err "写入脚本失败"
    fi
    chmod 755 "$SB_DIR/sb.sh"
    mkdir -p /usr/local/bin
    [[ -d $SB_BIN && ! -L $SB_BIN ]] && err "$SB_BIN 是目录，请先处理"
    rm -f "$SB_BIN"
    ln -sf "$SB_DIR/sb.sh" "$SB_BIN"
    [[ -n $tmp ]] && rm -f "$tmp"
    return 0
}

clean_alias_file() {
    local f=$1
    [[ -f $f ]] || return 0
    sed -i \
        -e '/^[[:space:]]*alias[[:space:]]\+sb=/d' \
        -e '/^[[:space:]]*alias[[:space:]]\+sing-box=/d' \
        -e '/^[[:space:]]*alias[[:space:]]\+suoha=/d' \
        "$f" 2>/dev/null
}

remove_old_shortcuts() {
    local f
    for f in /usr/local/bin/sing-box /usr/bin/sing-box /usr/local/bin/suoha /usr/bin/suoha /usr/bin/sb; do
        [[ -L $f ]] && rm -f "$f" && continue
        if [[ -f $f ]] && head -c 2 "$f" 2>/dev/null | grep -q '^#!'; then
            rm -f "$f"
        fi
    done
    for f in /root/.bashrc /root/.bash_profile /root/.bash_login /root/.profile /root/.zshrc; do
        clean_alias_file "$f"
    done
}

# ---------------------------------------------------------------- 公网 IP
valid_ipv4() {
    [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS=. a
    for a in $1; do
        ((10#$a >= 0 && 10#$a <= 255)) || return 1
    done
    return 0
}

valid_ipv6() {
    [[ $1 == *:* ]] || return 1
    [[ $1 =~ ^[0-9a-fA-F:]+$ ]] || return 1
    [[ $1 == fe80* || $1 == ::1 ]] && return 1
    return 0
}

fetch_ip() {
    local v=$1 ip u
    local -a urls
    if [[ $v == 4 ]]; then
        urls=(https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip)
    else
        urls=(https://ipv6.icanhazip.com https://ifconfig.co/ip)
    fi
    for u in "${urls[@]}"; do
        ip=$(curl -"$v" -fsS --max-time 8 "$u" 2>/dev/null | tr -d '[:space:]')
        if [[ $v == 4 ]] && valid_ipv4 "$ip"; then
            printf '%s\n' "$ip"
            return 0
        fi
        if [[ $v == 6 ]] && valid_ipv6 "$ip"; then
            printf '%s\n' "${ip%%\%*}"
            return 0
        fi
    done
    ip=$(curl -"$v" -fsS --max-time 8 https://one.one.one.one/cdn-cgi/trace 2>/dev/null |
        sed -n 's/^ip=//p' | tr -d '[:space:]')
    if [[ $v == 4 ]] && valid_ipv4 "$ip"; then
        printf '%s\n' "$ip"
        return 0
    fi
    if [[ $v == 6 ]] && valid_ipv6 "$ip"; then
        printf '%s\n' "${ip%%\%*}"
        return 0
    fi
    return 1
}

refresh_ips() {
    local v4 v6
    v4=$(fetch_ip 4) || v4=""
    v6=$(fetch_ip 6) || v6=""
    [[ -n $v4 ]] && IPV4=$v4
    [[ -n $v6 ]] && IPV6=$v6
    [[ -z $IPV4 && -z $IPV6 ]] && return 1
    return 0
}

# ---------------------------------------------------------------- 配置
gen_uuid() {
    if [[ -r /proc/sys/kernel/random/uuid ]]; then
        cat /proc/sys/kernel/random/uuid
    else
        "$SB_CORE" generate uuid
    fi
}

gen_pass() {
    "$SB_CORE" generate rand 32 --base64 2>/dev/null |
        tr -dc 'A-Za-z0-9' | cut -c1-32
}

gen_cert() {
    local tmp="$SB_DIR/tls/.keypair.$$"
    mkdir -p "$SB_DIR/tls"
    if "$SB_CORE" generate tls-keypair "$HY2_SNI" -m 120 >"$tmp" 2>/dev/null; then
        awk '/-----BEGIN .*PRIVATE KEY-----/,/-----END .*PRIVATE KEY-----/' "$tmp" >"$SB_KEY"
        awk '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/' "$tmp" >"$SB_CERT"
    fi
    rm -f "$tmp"
    if [[ ! -s $SB_KEY || ! -s $SB_CERT ]]; then
        if command -v openssl >/dev/null 2>&1; then
            openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
                -keyout "$SB_KEY" -out "$SB_CERT" -days 3650 \
                -subj "/CN=$HY2_SNI" -addext "subjectAltName=DNS:$HY2_SNI" >/dev/null 2>&1
        fi
    fi
    [[ -s $SB_KEY && -s $SB_CERT ]] || err "生成 TLS 证书失败"
    chmod 600 "$SB_KEY" "$SB_CERT"
}

gen_reality() {
    local out
    out=$("$SB_CORE" generate reality-keypair) || err "生成 REALITY 密钥失败"
    REALITY_PVK=$(sed -n 's/^PrivateKey:[[:space:]]*//p' <<<"$out")
    REALITY_PBK=$(sed -n 's/^PublicKey:[[:space:]]*//p' <<<"$out")
    [[ -n $REALITY_PVK && -n $REALITY_PBK ]] || err "解析 REALITY 密钥失败"
}

save_meta() {
    umask 077
    {
        printf 'HY2_PORT=%q\n' "$HY2_PORT"
        printf 'VLESS_PORT=%q\n' "$VLESS_PORT"
        printf 'HY2_PASS=%q\n' "$HY2_PASS"
        printf 'VLESS_UUID=%q\n' "$VLESS_UUID"
        printf 'HY2_SNI=%q\n' "$HY2_SNI"
        printf 'REALITY_SNI=%q\n' "$REALITY_SNI"
        printf 'REALITY_PVK=%q\n' "$REALITY_PVK"
        printf 'REALITY_PBK=%q\n' "$REALITY_PBK"
        printf 'IPV4=%q\n' "$IPV4"
        printf 'IPV6=%q\n' "$IPV6"
    } >"$SB_META.tmp"
    mv -f "$SB_META.tmp" "$SB_META"
    chmod 600 "$SB_META"
}

load_meta() {
    [[ -f $SB_META ]] || err "配置文件不存在: $SB_META"
    # shellcheck disable=SC1090
    . "$SB_META"
    : "${HY2_PORT:=55201}" "${VLESS_PORT:=55202}"
    : "${HY2_SNI:=www.bing.com}" "${REALITY_SNI:=www.microsoft.com}"
    : "${HY2_PASS:=}" "${VLESS_UUID:=}" "${REALITY_PVK:=}" "${REALITY_PBK:=}"
    : "${IPV4:=}" "${IPV6:=}"
}

write_config() {
    local tmp="$SB_CONFIG.tmp"
    mkdir -p "$SB_LOG"
    cat >"$tmp" <<EOF
{
  "log": {
    "level": "info",
    "timestamp": true,
    "output": "$SB_LOG/access.log"
  },
  "inbounds": [
    {
      "type": "hysteria2",
      "tag": "hy2",
      "listen": "::",
      "listen_port": $HY2_PORT,
      "users": [
        {
          "password": "$HY2_PASS"
        }
      ],
      "tls": {
        "enabled": true,
        "alpn": ["h3"],
        "key_path": "$SB_KEY",
        "certificate_path": "$SB_CERT"
      }
    },
    {
      "type": "vless",
      "tag": "vless",
      "listen": "::",
      "listen_port": $VLESS_PORT,
      "users": [
        {
          "uuid": "$VLESS_UUID",
          "flow": "xtls-rprx-vision"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "$REALITY_SNI",
        "reality": {
          "enabled": true,
          "handshake": {
            "server": "$REALITY_SNI",
            "server_port": 443
          },
          "private_key": "$REALITY_PVK",
          "short_id": [""]
        }
      }
    }
  ],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ]
}
EOF
    if [[ ${SB_SKIP_CHECK:-0} != 1 ]]; then
        if ! "$SB_CORE" check -c "$tmp" >"$SB_DIR/.check.log" 2>&1; then
            cat "$SB_DIR/.check.log" >&2
            rm -f "$tmp" "$SB_DIR/.check.log"
            err "sing-box 配置校验失败"
        fi
        rm -f "$SB_DIR/.check.log"
    fi
    mv -f "$tmp" "$SB_CONFIG"
    chmod 600 "$SB_CONFIG"
}

urlenc() {
    printf '%s' "$1" | sed 's/+/%2B/g;s/\//%2F/g;s/=/%3D/g'
}

hy2_link() {
    # hy2_link 地址 标签后缀
    printf 'hysteria2://%s@%s:%s/?sni=%s&alpn=h3&insecure=1#Hysteria2-%s\n' \
        "$HY2_PASS" "$1" "$HY2_PORT" "$HY2_SNI" "$2"
}

vless_link() {
    # vless_link 地址 标签后缀
    printf 'vless://%s@%s:%s?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=chrome&pbk=%s&type=tcp#VLESS-REALITY-%s\n' \
        "$VLESS_UUID" "$1" "$VLESS_PORT" "$REALITY_SNI" "$(urlenc "$REALITY_PBK")" "$2"
}

write_links() {
    local tmp="$SB_LINKS.tmp"
    : >"$tmp"
    if [[ -n $IPV4 ]]; then
        {
            echo "#V4"
            hy2_link "$IPV4" V4
            vless_link "$IPV4" V4
        } >>"$tmp"
    fi
    if [[ -n $IPV6 ]]; then
        [[ -n $IPV4 ]] && echo >>"$tmp"
        {
            echo "#V6"
            hy2_link "[$IPV6]" V6
            vless_link "[$IPV6]" V6
        } >>"$tmp"
    fi
    mv -f "$tmp" "$SB_LINKS"
    chmod 600 "$SB_LINKS"
}

yaml_hy2() {
    cat <<EOF
  - name: "$1"
    type: hysteria2
    server: "$2"
    port: $HY2_PORT
    password: "$HY2_PASS"
    sni: "$HY2_SNI"
    skip-cert-verify: true
    alpn:
      - h3
EOF
}

yaml_vless() {
    cat <<EOF
  - name: "$1"
    type: vless
    server: "$2"
    port: $VLESS_PORT
    uuid: "$VLESS_UUID"
    network: tcp
    udp: true
    tls: true
    flow: xtls-rprx-vision
    servername: "$REALITY_SNI"
    client-fingerprint: chrome
    reality-opts:
      public-key: "$REALITY_PBK"
      short-id: ""
EOF
}

write_clash() {
    local tmp="$SB_CLASH.tmp"
    local names=()
    {
        echo "# generated by sb"
        echo "mixed-port: 7890"
        echo "allow-lan: false"
        echo "mode: rule"
        echo "log-level: info"
        echo "ipv6: true"
        echo "proxies:"
        if [[ -n $IPV4 ]]; then
            yaml_hy2 Hysteria2-V4 "$IPV4"
            yaml_vless VLESS-REALITY-V4 "$IPV4"
            names+=(Hysteria2-V4 VLESS-REALITY-V4)
        fi
        if [[ -n $IPV6 ]]; then
            yaml_hy2 Hysteria2-V6 "$IPV6"
            yaml_vless VLESS-REALITY-V6 "$IPV6"
            names+=(Hysteria2-V6 VLESS-REALITY-V6)
        fi
        echo "proxy-groups:"
        echo "  - name: PROXY"
        echo "    type: select"
        echo "    proxies:"
        local n
        for n in "${names[@]}"; do
            echo "      - \"$n\""
        done
        echo "rules:"
        echo "  - MATCH,PROXY"
    } >"$tmp"
    mv -f "$tmp" "$SB_CLASH"
    chmod 600 "$SB_CLASH"
}

json_hy2() {
    cat <<EOF
  {
    "type": "hysteria2",
    "tag": "$1",
    "server": "$2",
    "server_port": $HY2_PORT,
    "password": "$HY2_PASS",
    "tls": {
      "enabled": true,
      "server_name": "$HY2_SNI",
      "insecure": true,
      "alpn": ["h3"]
    }
  }
EOF
}

json_vless() {
    cat <<EOF
  {
    "type": "vless",
    "tag": "$1",
    "server": "$2",
    "server_port": $VLESS_PORT,
    "uuid": "$VLESS_UUID",
    "flow": "xtls-rprx-vision",
    "tls": {
      "enabled": true,
      "server_name": "$REALITY_SNI",
      "utls": {
        "enabled": true,
        "fingerprint": "chrome"
      },
      "reality": {
        "enabled": true,
        "public_key": "$REALITY_PBK",
        "short_id": ""
      }
    }
  }
EOF
}

write_throne() {
    local tmp="$SB_THRONE.tmp"
    local objs=() joined="" obj
    if [[ -n $IPV4 ]]; then
        objs+=("$(json_hy2 Hysteria2-V4 "$IPV4")")
        objs+=("$(json_vless VLESS-REALITY-V4 "$IPV4")")
    fi
    if [[ -n $IPV6 ]]; then
        objs+=("$(json_hy2 Hysteria2-V6 "$IPV6")")
        objs+=("$(json_vless VLESS-REALITY-V6 "$IPV6")")
    fi
    for obj in "${objs[@]}"; do
        [[ -n $joined ]] && joined+=$',\n'
        joined+=$obj
    done
    printf '[\n%s\n]\n' "$joined" >"$tmp"
    mv -f "$tmp" "$SB_THRONE"
    chmod 600 "$SB_THRONE"
}

write_outputs() {
    write_links
    write_clash
    write_throne
}

show_result() {
    echo
    echo "========== 分享链接 =========="
    cat "$SB_LINKS"
    echo
    echo "========== 文件位置 =========="
    echo "分享链接: $SB_LINKS"
    echo "Clash YAML: $SB_CLASH"
    echo "Throne JSON: $SB_THRONE"
    echo "=============================="
    echo
}

# ---------------------------------------------------------------- 服务
is_running() {
    pgrep -f "$SB_CORE run -c $SB_CONFIG" >/dev/null 2>&1
}

wait_running() {
    local i
    for ((i = 0; i < 5; i++)); do
        is_running && return 0
        sleep 1
    done
    return 1
}

wait_ports() {
    local i
    for ((i = 0; i < 10; i++)); do
        if command -v ss >/dev/null 2>&1; then
            ss -lun >/dev/null 2>&1 || return 0
            if ss -lun 2>/dev/null | awk '{print $4}' | grep -q ":$HY2_PORT\$" &&
                ss -ltn 2>/dev/null | awk '{print $4}' | grep -q ":$VLESS_PORT\$"; then
                return 0
            fi
        elif command -v netstat >/dev/null 2>&1; then
            netstat -lun >/dev/null 2>&1 || return 0
            if netstat -lun 2>/dev/null | awk '{print $4}' | grep -q ":$HY2_PORT\$" &&
                netstat -ltn 2>/dev/null | awk '{print $4}' | grep -q ":$VLESS_PORT\$"; then
                return 0
            fi
        else
            return 0
        fi
        sleep 1
    done
    return 1
}

install_service() {
    case $INIT in
    systemd)
        cat >/etc/systemd/system/sb.service <<EOF
[Unit]
Description=sb (sing-box)
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
User=root
ExecStart=$SB_CORE run -c $SB_CONFIG
Restart=on-failure
RestartSec=3
LimitNOFILE=1048576
NoNewPrivileges=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable sb.service >/dev/null 2>&1
        ;;
    openrc)
        cat >/etc/init.d/sb <<EOF
#!/sbin/openrc-run

name="sb"
description="sb (sing-box)"

command="$SB_CORE"
command_args="run -c $SB_CONFIG"
command_background=true
pidfile="/run/sb.pid"
output_log="$SB_LOG/access.log"
error_log="$SB_LOG/error.log"

supervisor=supervise-daemon

depend() {
    need net
    after firewall
}
EOF
        chmod +x /etc/init.d/sb
        rc-update add sb default >/dev/null 2>&1
        ;;
    esac
}

svc_start() {
    case $INIT in
    systemd) systemctl start sb.service >/dev/null 2>&1 ;;
    openrc) rc-service sb start >/dev/null 2>&1 ;;
    esac
    if ! wait_running || ! wait_ports; then
        warn "sing-box 启动未就绪"
        [[ -f $SB_LOG/access.log ]] && tail -n 20 "$SB_LOG/access.log"
        [[ $INIT == systemd ]] && journalctl -u sb.service -n 20 --no-pager 2>/dev/null
        return 1
    fi
}

svc_restart() {
    if is_running; then
        case $INIT in
        systemd) systemctl restart sb.service >/dev/null 2>&1 ;;
        openrc) rc-service sb restart >/dev/null 2>&1 ;;
        esac
    else
        svc_start
        return
    fi
    if ! wait_running || ! wait_ports; then
        warn "sing-box 重启未就绪"
        [[ -f $SB_LOG/access.log ]] && tail -n 20 "$SB_LOG/access.log"
        return 1
    fi
}

apply_config() {
    write_config || return 1
    write_outputs || return 1
    svc_restart
}

# ---------------------------------------------------------------- 安装流程
do_install() {
    check_root
    detect_pm
    detect_arch
    detect_init
    ensure_deps

    mkdir -p "$SB_DIR/bin" "$SB_DIR/tls" "$SB_LOG"
    chmod 700 "$SB_DIR"

    install_self
    [[ -x $SB_CORE ]] || install_core

    if [[ -f $SB_META ]]; then
        load_meta
        refresh_ips || true
        [[ -z $IPV4 && -z $IPV6 ]] && err "无法获取公网 IP，请检查网络"
        [[ -s $SB_KEY && -s $SB_CERT ]] || gen_cert
        [[ -n $REALITY_PVK && -n $REALITY_PBK ]] || gen_reality
        save_meta
    else
        IPV4="" IPV6=""
        refresh_ips || err "无法获取公网 IP，请检查网络"
        HY2_PASS=$(gen_pass)
        VLESS_UUID=$(gen_uuid)
        [[ -n $HY2_PASS && -n $VLESS_UUID ]] || err "生成节点凭据失败"
        gen_cert
        gen_reality
        save_meta
    fi

    write_config
    write_outputs
    install_service
    svc_start || err "服务启动失败，请检查配置"
    remove_old_shortcuts

    ok "安装完成"
    show_result
}

# ---------------------------------------------------------------- 菜单功能
update_script() {
    local tmp="$SB_DIR/.sb.new"
    info "检查更新..."
    if ! fetch_script "$tmp"; then
        rm -f "$tmp"
        warn "下载失败，请检查网络"
        return 1
    fi
    if ! bash -n "$tmp" 2>/dev/null; then
        rm -f "$tmp"
        warn "新脚本语法校验失败，已取消更新"
        return 1
    fi
    if cmp -s "$tmp" "$SB_DIR/sb.sh"; then
        rm -f "$tmp"
        ok "当前已是最新版本"
        return 0
    fi
    chmod 755 "$tmp"
    mv -f "$tmp" "$SB_DIR/sb.sh"
    rm -f "$SB_BIN"
    ln -sf "$SB_DIR/sb.sh" "$SB_BIN"
    remove_old_shortcuts
    ok "脚本已更新，重新输入 sb 生效"
}

show_info() {
    local st
    if is_running; then st="${C_GREEN}运行中${C_END}"; else st="${C_RED}已停止${C_END}"; fi
    echo "服务状态: $st"
    echo "sing-box: $(core_ver)"
    echo
    [[ -f $SB_LINKS ]] || write_outputs
    show_result
}

valid_port() {
    [[ $1 =~ ^[0-9]+$ ]] && ((10#$1 >= 1 && 10#$1 <= 65535))
}

valid_domain() {
    [[ $1 =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ && $1 == *.* ]]
}

valid_uuid() {
    [[ $1 =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]
}

valid_pass() {
    [[ $1 =~ ^[A-Za-z0-9._~-]{8,64}$ ]]
}

port_in_use() {
    if command -v ss >/dev/null 2>&1; then
        ss -ltn 2>/dev/null | awk '{print $4}' | grep -q ":$1$"
    elif command -v netstat >/dev/null 2>&1; then
        netstat -ltn 2>/dev/null | awk '{print $4}' | grep -q ":$1$"
    else
        return 1
    fi
}

change_port() {
    local var=$1 other=$2 v
    read -rp "新端口: " v
    if ! valid_port "$v"; then
        warn "端口无效"; pause; return
    fi
    v=$((10#$v))
    if [[ $v == "${!var}" ]]; then
        ok "端口未改变"; pause; return
    fi
    if [[ $v == "$other" ]]; then
        warn "两个端口不能相同"; pause; return
    fi
    if port_in_use "$v"; then
        warn "端口 $v 已被占用"; pause; return
    fi
    printf -v "$var" '%s' "$v"
    save_meta
    if apply_config; then ok "已修改并重启"; else warn "应用失败"; fi
    pause
}

change_pass() {
    local v
    read -rp "新密码（8-64 位字母数字/._~-）: " v
    if ! valid_pass "$v"; then
        warn "密码格式不正确"; pause; return
    fi
    HY2_PASS=$v
    save_meta
    if apply_config; then ok "已修改并重启"; else warn "应用失败"; fi
    pause
}

change_uuid() {
    local v
    read -rp "新 UUID: " v
    if ! valid_uuid "$v"; then
        warn "UUID 格式不正确"; pause; return
    fi
    VLESS_UUID=$v
    save_meta
    if apply_config; then ok "已修改并重启"; else warn "应用失败"; fi
    pause
}

change_sni() {
    local var=$1 label=$2 need_cert=$3 v
    read -rp "新 $label: " v
    if ! valid_domain "$v"; then
        warn "域名格式不正确"; pause; return
    fi
    printf -v "$var" '%s' "$v"
    [[ $need_cert == 1 ]] && gen_cert
    save_meta
    if apply_config; then ok "已修改并重启"; else warn "应用失败"; fi
    pause
}

modify_hy2() {
    local c
    while :; do
        clear_screen
        section_header "Hysteria2" "配置"
        printf '  %s[1]%s 端口  %s/udp\n' "$C_GREEN" "$C_END" "$HY2_PORT"
        printf '  %s[2]%s 密码\n' "$C_GREEN" "$C_END"
        printf '  %s[3]%s SNI   %s\n' "$C_GREEN" "$C_END" "$HY2_SNI"
        printf '%s------------------------------------------------%s\n' "$C_GREY" "$C_END"
        printf '  %s[0]%s 返回\n\n' "$C_GREEN" "$C_END"
        read -rp "请选择: " c
        case $c in
        1) change_port HY2_PORT "$VLESS_PORT" ;;
        2) change_pass ;;
        3) change_sni HY2_SNI SNI 1 ;;
        0 | "") return ;;
        esac
    done
}

modify_vless() {
    local c
    while :; do
        clear_screen
        section_header "VLESS-REALITY" "配置"
        printf '  %s[1]%s 端口  %s/tcp\n' "$C_GREEN" "$C_END" "$VLESS_PORT"
        printf '  %s[2]%s UUID\n' "$C_GREEN" "$C_END"
        printf '  %s[3]%s SNI   %s\n' "$C_GREEN" "$C_END" "$REALITY_SNI"
        printf '%s------------------------------------------------%s\n' "$C_GREY" "$C_END"
        printf '  %s[0]%s 返回\n\n' "$C_GREEN" "$C_END"
        read -rp "请选择: " c
        case $c in
        1) change_port VLESS_PORT "$HY2_PORT" ;;
        2) change_uuid ;;
        3) change_sni REALITY_SNI SNI 0 ;;
        0 | "") return ;;
        esac
    done
}

modify_menu() {
    local c
    while :; do
        clear_screen
        section_header "修改配置"
        printf '  %s[1]%s Hysteria2      %s/udp\n' "$C_GREEN" "$C_END" "$HY2_PORT"
        printf '  %s[2]%s VLESS-REALITY  %s/tcp\n' "$C_GREEN" "$C_END" "$VLESS_PORT"
        printf '%s------------------------------------------------%s\n' "$C_GREY" "$C_END"
        printf '  %s[0]%s 返回\n\n' "$C_GREEN" "$C_END"
        read -rp "请选择: " c
        case $c in
        1) modify_hy2 ;;
        2) modify_vless ;;
        0 | "") return ;;
        esac
    done
}

regenerate() {
    if ! confirm "将重新生成密码/UUID/密钥并重启，端口保持不变，继续？"; then
        return
    fi
    info "重新生成节点..."
    refresh_ips || true
    HY2_PASS=$(gen_pass)
    VLESS_UUID=$(gen_uuid)
    [[ -n $HY2_PASS && -n $VLESS_UUID ]] || {
        warn "生成凭据失败"
        return 1
    }
    gen_cert
    gen_reality
    save_meta
    if apply_config; then
        ok "已重新生成"
        show_result
    else
        warn "应用失败"
    fi
    pause
}

# ---------------------------------------------------------------- Argo
argo_install() {
    [[ -x $ARGO_BIN ]] && return 0
    local a
    case $ARCH in
    amd64) a=amd64 ;;
    arm64) a=arm64 ;;
    armv7) a=arm ;;
    *) warn "Argo 不支持此架构"; return 1 ;;
    esac
    mkdir -p "$SB_DIR/bin"
    info "下载 cloudflared..."
    http_get "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${a}" "$ARGO_BIN" || {
        rm -f "$ARGO_BIN"
        warn "cloudflared 下载失败"
        return 1
    }
    chmod 755 "$ARGO_BIN"
    "$ARGO_BIN" --version >/dev/null 2>&1 || {
        warn "cloudflared 无法运行"
        return 1
    }
}

argo_running() {
    pgrep -f "$ARGO_BIN.*tunnel" >/dev/null 2>&1
}

argo_state() {
    if [[ ! -x $ARGO_BIN ]]; then
        printf '%s○ 未安装%s' "$C_GREY" "$C_END"
    elif argo_running; then
        printf '%s● 运行中%s' "$C_GREEN" "$C_END"
    else
        printf '%s● 未运行%s' "$C_RED" "$C_END"
    fi
}

argo_domain() {
    local d
    if [[ -f $ARGO_CFG ]]; then
        d=$(awk '/^[[:space:]]*-[[:space:]]*hostname:/{print $3; exit}' "$ARGO_CFG")
        if [[ -n $d ]]; then
            printf '%s' "$d"
            return
        fi
    fi
    printf '未配置'
}

argo_header() {
    printf '\n%s================================================%s\n' "$C_CYAN" "$C_END"
    printf '  %s%sArgo 管理%s  %s·%s  Cloudflare Tunnel\n' \
        "$C_BOLD" "$C_CYAN" "$C_END" "$C_GREY" "$C_END"
    printf '  cloudflared: %s\n' "$(argo_state)"
    printf '  固定隧道: %s\n' "$(argo_domain)"
    printf '%s================================================%s\n' "$C_CYAN" "$C_END"
}

argo_service() {
    case $INIT in
    systemd)
        cat >/etc/systemd/system/sb-argo.service <<EOF
[Unit]
Description=sb argo tunnel
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
ExecStart=$ARGO_BIN tunnel --config $ARGO_CFG run
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable sb-argo.service >/dev/null 2>&1
        ;;
    openrc)
        cat >/etc/init.d/sb-argo <<EOF
#!/sbin/openrc-run

name="sb-argo"
description="sb argo tunnel"

command="$ARGO_BIN"
command_args="tunnel --config $ARGO_CFG run"
command_background=true
pidfile="/run/sb-argo.pid"

supervisor=supervise-daemon

depend() {
    need net
    after firewall
}
EOF
        chmod +x /etc/init.d/sb-argo
        rc-update add sb-argo default >/dev/null 2>&1
        ;;
    esac
}

argo_svc_start() {
    case $INIT in
    systemd) systemctl start sb-argo.service >/dev/null 2>&1 ;;
    openrc) rc-service sb-argo start >/dev/null 2>&1 ;;
    esac
    sleep 2
    if ! argo_running; then
        warn "cloudflared 启动失败"
        [[ -f $ARGO_LOG ]] && tail -n 20 "$ARGO_LOG"
        return 1
    fi
}

argo_svc_stop() {
    case $INIT in
    systemd) systemctl stop sb-argo.service >/dev/null 2>&1 ;;
    openrc) rc-service sb-argo stop >/dev/null 2>&1 ;;
    esac
}

argo_quick() {
    section_header "快速隧道"
    argo_install || return 1
    local p url i
    read -rp "本地 HTTP 端口 [8080]: " p
    p=${p:-8080}
    valid_port "$p" || {
        warn "端口无效"
        return 1
    }
    if [[ -f $ARGO_PID ]]; then
        kill "$(cat "$ARGO_PID")" 2>/dev/null
        rm -f "$ARGO_PID"
    fi
    nohup "$ARGO_BIN" tunnel --url "http://localhost:$p" --no-autoupdate \
        >"$ARGO_LOG" 2>&1 &
    echo $! >"$ARGO_PID"
    info "等待 Argo 分配地址..."
    for ((i = 0; i < 20; i++)); do
        url=$(grep -Eo 'https://[a-z0-9-]+\.trycloudflare\.com' "$ARGO_LOG" 2>/dev/null | head -n1)
        [[ $url ]] && break
        sleep 1
    done
    if [[ $url ]]; then
        ok "临时地址: $url"
        echo "本地端口: $p"
    else
        warn "获取地址失败，查看日志: $ARGO_LOG"
    fi
}

argo_fixed() {
    section_header "固定隧道"
    argo_install || return 1
    local domain service name uuid
    [[ -f /root/.cloudflared/cert.pem ]] || {
        info "首次使用，请按提示登录 Cloudflare..."
        "$ARGO_BIN" tunnel login || {
            warn "登录失败"
            return 1
        }
    }
    "$ARGO_BIN" tunnel list 2>/dev/null
    echo
    read -rp "绑定域名（如 sb.example.com）: " domain
    valid_domain "$domain" || {
        warn "域名格式不正确"
        return 1
    }
    read -rp "本地服务 [http://localhost:8080]: " service
    service=${service:-http://localhost:8080}
    [[ $service == *://* ]] || service="http://localhost:$service"
    name="sb-$(tr '[:upper:]' '[:lower:]' <<<"$domain" | tr '.' '-')"
    name=${name:0:40}
    name=${name%-}
    if ! "$ARGO_BIN" tunnel list 2>/dev/null | awk '{print $2}' | grep -qx "$name"; then
        "$ARGO_BIN" tunnel create "$name" >/dev/null || {
            warn "创建隧道失败"
            return 1
        }
    fi
    uuid=$("$ARGO_BIN" tunnel list 2>/dev/null | awk -v n="$name" '$2==n{print $1; exit}')
    [[ $uuid ]] || {
        warn "未找到隧道"
        return 1
    }
    if [[ ! -f /root/.cloudflared/$uuid.json ]]; then
        "$ARGO_BIN" tunnel cleanup "$name" >/dev/null 2>&1
        "$ARGO_BIN" tunnel delete "$name" >/dev/null 2>&1
        "$ARGO_BIN" tunnel create "$name" >/dev/null || {
            warn "重建隧道失败"
            return 1
        }
        uuid=$("$ARGO_BIN" tunnel list 2>/dev/null | awk -v n="$name" '$2==n{print $1; exit}')
        [[ $uuid ]] || {
            warn "重建隧道失败"
            return 1
        }
        [[ -f /root/.cloudflared/$uuid.json ]] || {
            warn "隧道凭据缺失"
            return 1
        }
    fi
    "$ARGO_BIN" tunnel route dns --overwrite-dns "$name" "$domain" >/dev/null 2>&1 || {
        warn "绑定域名失败"
        return 1
    }
    cat >"$ARGO_CFG" <<EOF
tunnel: $uuid
credentials-file: /root/.cloudflared/$uuid.json

ingress:
  - hostname: $domain
    service: $service
  - service: http_status:404
EOF
    chmod 600 "$ARGO_CFG"
    argo_service
    if argo_svc_start; then
        ok "固定隧道已启动: https://$domain"
    else
        warn "固定隧道启动失败"
        return 1
    fi
}

argo_status() {
    clear_screen
    section_header "Argo 状态"
    if [[ ! -x $ARGO_BIN ]]; then
        warn "cloudflared 未安装"
        pause
        return
    fi
    printf '  cloudflared: %s\n' "$(argo_state)"
    printf '  固定隧道: %s\n\n' "$(argo_domain)"
    "$ARGO_BIN" tunnel list 2>/dev/null
    printf '\n%s------------------------------------------------%s\n' "$C_GREY" "$C_END"
    printf '  %s[1]%s 启动   %s[2]%s 停止   %s[3]%s 重启\n' \
        "$C_GREEN" "$C_END" "$C_GREEN" "$C_END" "$C_GREEN" "$C_END"
    printf '  %s[0]%s 返回\n\n' "$C_GREEN" "$C_END"
    local a
    read -rp "请选择: " a
    case $a in
    1)
        if argo_svc_start; then ok "已启动"; fi
        ;;
    2)
        argo_svc_stop
        ok "已停止"
        ;;
    3)
        argo_svc_stop
        sleep 1
        if argo_svc_start; then ok "已重启"; fi
        ;;
    0 | "") return ;;
    esac
    [[ $a != 0 && $a != "" ]] && pause
}

argo_delete_tunnel() {
    clear_screen
    section_header "删除 Argo 隧道"
    if [[ ! -x $ARGO_BIN ]]; then
        warn "cloudflared 未安装"
        return
    fi
    "$ARGO_BIN" tunnel list 2>/dev/null
    local name
    read -rp "要删除的隧道名称: " name
    [[ -n $name ]] || return
    confirm "确认删除隧道 $name？" || return
    argo_svc_stop
    "$ARGO_BIN" tunnel cleanup "$name" >/dev/null 2>&1
    "$ARGO_BIN" tunnel delete "$name" >/dev/null 2>&1
    rm -f "$ARGO_CFG"
    ok "已删除隧道: $name"
}

argo_uninstall() {
    clear_screen
    section_header "卸载 Argo"
    confirm "卸载 Argo（保留节点）？" || return
    argo_svc_stop
    case $INIT in
    systemd)
        systemctl disable sb-argo.service >/dev/null 2>&1
        rm -f /etc/systemd/system/sb-argo.service
        systemctl daemon-reload >/dev/null 2>&1
        ;;
    openrc)
        rc-update del sb-argo default >/dev/null 2>&1
        rm -f /etc/init.d/sb-argo
        ;;
    esac
    [[ -f $ARGO_PID ]] && kill "$(cat "$ARGO_PID")" 2>/dev/null
    pkill -f "$ARGO_BIN" 2>/dev/null
    rm -f "$ARGO_BIN" "$ARGO_CFG" "$ARGO_LOG" "$ARGO_PID" /run/sb-argo.pid
    rm -rf /root/.cloudflared /etc/cloudflared
    ok "Argo 已卸载"
}

argo_menu() {
    local c
    while :; do
        clear_screen
        argo_header
        printf '  %s[1]%s 快速隧道      %s[2]%s 固定隧道\n' \
            "$C_GREEN" "$C_END" "$C_GREEN" "$C_END"
        printf '  %s[3]%s 状态/启停     %s[4]%s 删除隧道\n' \
            "$C_GREEN" "$C_END" "$C_GREEN" "$C_END"
        printf '  %s[5]%s 卸载 Argo\n' "$C_GREEN" "$C_END"
        printf '%s------------------------------------------------%s\n' "$C_GREY" "$C_END"
        printf '  %s[0]%s 返回主菜单\n\n' "$C_GREEN" "$C_END"
        read -rp "请选择: " c
        case $c in
        1) argo_quick; pause ;;
        2) argo_fixed; pause ;;
        3) argo_status ;;
        4) argo_delete_tunnel; pause ;;
        5) argo_uninstall; pause ;;
        0 | "") return ;;
        esac
    done
}

# ---------------------------------------------------------------- 删除
delete_all() {
    local ans i
    echo -e "${C_RED}${C_BOLD}警告: 将删除脚本、节点配置、证书、服务、日志和 Argo 文件，且不可恢复。${C_END}"
    read -rp "确认删除? [y/N]: " ans
    [[ $ans == [yY] ]] || {
        echo "已取消"
        return
    }

    case $INIT in
    systemd)
        systemctl stop sb.service sb-argo.service >/dev/null 2>&1
        systemctl disable sb.service sb-argo.service >/dev/null 2>&1
        rm -f /etc/systemd/system/sb.service /etc/systemd/system/sb-argo.service
        systemctl daemon-reload >/dev/null 2>&1
        ;;
    openrc)
        rc-service sb stop >/dev/null 2>&1
        rc-service sb-argo stop >/dev/null 2>&1
        rc-update del sb default >/dev/null 2>&1
        rc-update del sb-argo default >/dev/null 2>&1
        rm -f /etc/init.d/sb /etc/init.d/sb-argo
        ;;
    esac

    pkill -f "$SB_CORE" 2>/dev/null
    pkill -f "$ARGO_BIN" 2>/dev/null
    for ((i = 0; i < 5; i++)); do
        pgrep -f "$SB_CORE" >/dev/null 2>&1 || break
        sleep 1
    done
    pkill -9 -f "$SB_CORE" 2>/dev/null
    pkill -9 -f "$ARGO_BIN" 2>/dev/null
    sleep 1

    remove_old_shortcuts
    rm -f "$SB_BIN" /usr/bin/sb /run/sb.pid /run/sb-argo.pid
    rm -rf "$SB_DIR" "$SB_LOG" /root/.cloudflared /etc/cloudflared
    rm -rf /root/.cache/cloudflared

    echo
    ok "已彻底删除脚本及所有相关文件"
    exit 0
}

# ---------------------------------------------------------------- 主菜单
service_state() {
    if is_running; then
        printf '%s● 运行中%s' "$C_GREEN" "$C_END"
    else
        printf '%s● 已停止%s' "$C_RED" "$C_END"
    fi
}

menu_header() {
    printf '\n%s================================================%s\n' "$C_CYAN" "$C_END"
    printf '  %s%ssb%s  %s·%s  sing-box %s\n' \
        "$C_BOLD" "$C_CYAN" "$C_END" "$C_GREY" "$C_END" "$(core_ver)"
    printf '  %sHysteria2%s %s/udp    %sVLESS-REALITY%s %s/tcp\n' \
        "$C_GREEN" "$C_END" "$HY2_PORT" "$C_GREEN" "$C_END" "$VLESS_PORT"
    printf '  服务: %s\n' "$(service_state)"
    printf '%s================================================%s\n' "$C_CYAN" "$C_END"
}

section_header() {
    local title=$1 sub=${2:-}
    printf '\n%s------------------------------------------------%s\n' "$C_CYAN" "$C_END"
    printf '  %s%s%s' "$C_BOLD" "$title" "$C_END"
    [[ -n $sub ]] && printf '  %s%s%s' "$C_GREY" "$sub" "$C_END"
    printf '\n%s------------------------------------------------%s\n' "$C_CYAN" "$C_END"
}

menu() {
    local c
    while :; do
        clear_screen
        menu_header
        printf '  %s[1]%s 更新脚本        %s[4]%s 重新生成配置\n' \
            "$C_GREEN" "$C_END" "$C_GREEN" "$C_END"
        printf '  %s[2]%s 配置信息        %s[5]%s Argo 管理\n' \
            "$C_GREEN" "$C_END" "$C_GREEN" "$C_END"
        printf '  %s[3]%s 修改配置\n' "$C_GREEN" "$C_END"
        printf '%s------------------------------------------------%s\n' "$C_GREY" "$C_END"
        printf '  %s[88]%s 删除脚本      %s[0]%s 退出脚本\n\n' \
            "$C_RED" "$C_END" "$C_GREEN" "$C_END"
        read -rp "请选择: " c
        case $c in
        1) update_script; pause ;;
        2) show_info; pause ;;
        3) modify_menu ;;
        4) regenerate ;;
        5) argo_menu ;;
        88) delete_all ;;
        0 | "") echo "已退出"; return ;;
        esac
    done
}

# ---------------------------------------------------------------- 入口
main() {
    check_root
    case ${1:-} in
    -v | --version)
        echo "sb $SB_VER"
        return
        ;;
    install | --install)
        do_install
        return
        ;;
    esac
    if [[ ! -f $SB_META || ! -x $SB_CORE ]]; then
        do_install
        return
    fi
    detect_pm
    detect_arch
    detect_init
    load_meta
    menu
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
