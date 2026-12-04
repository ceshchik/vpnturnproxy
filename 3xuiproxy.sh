#!/usr/bin/env bash
#
# vk-turn-proxy + 3x-ui (WireGuard Inbound) — установка и управление клиентами.
# Скрипт НЕ устанавливает 3x-ui: предполагается, что панель 3x-ui уже установлена на VPS.
#
# Использование:
#   ./turnproxy-3xui.sh install
#   ./turnproxy-3xui.sh add-client ["<ссылка на VK-звонок>"] [номер_ip] [имя_клиента]
#   ./turnproxy-3xui.sh uninstall
#
# Пример:
#   ./turnproxy-3xui.sh install
#   ./turnproxy-3xui.sh add-client "https://vk.ru/call/join/xxxxxxxx"
#   ./turnproxy-3xui.sh add-client "https://vk.ru/call/join/xxxxxxxx" 10 iphone
#   ./turnproxy-3xui.sh add-client
#
# Опциональные переменные окружения:
#   WG_PORT=51820          Локальный UDP-порт WireGuard inbound в 3x-ui
#   WG_SUBNET=192.168.200  Подсеть /24 для туннеля (первые 3 октета)
#   WG_REMARK=vk-turn-wg   Имя (remark) inbound в 3x-ui
#   VKT_PORT=56000         Публичный порт vk-turn-proxy (TCP/UDP)
#   XUI_BIN=...            Путь к бинарнику x-ui (по умолчанию /usr/local/x-ui/x-ui)
#   XUI_URL=...            Явный URL панели 3x-ui (если автоопределение не подходит)
#   XUI_USER / XUI_PASS    Логин/пароль панели (нужны только для старых 3x-ui v2.x без -getApiToken)
#
# Запускать от root на самом VPS.

set -euo pipefail

WG_SUBNET="${WG_SUBNET:-192.168.200}"
WG_PORT="${WG_PORT:-51820}"
WG_REMARK="${WG_REMARK:-vk-turn-wg}"
VKT_PORT="${VKT_PORT:-56000}"
VKT_DIR="/opt/vk-turn-proxy"
STATE_FILE="${VKT_DIR}/3xui.env"
COOKIE_FILE="${VKT_DIR}/cookies.txt"

log() { echo -e "\n== $* =="; }

require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        echo "Запусти от root (sudo -i, затем повторно запусти скрипт)." >&2
        exit 1
    fi
}

detect_pubip() {
    curl -4 -fsS ifconfig.me || curl -4 -fsS api.ipify.org
}

detect_arch() {
    case "$(uname -m)" in
        x86_64) echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        *) echo "unsupported" ;;
    esac
}

detect_xui_bin() {
    if [ -n "${XUI_BIN:-}" ] && [ -x "${XUI_BIN}" ]; then
        echo "$XUI_BIN"
        return 0
    fi
    if [ -x /usr/local/x-ui/x-ui ]; then
        echo "/usr/local/x-ui/x-ui"
        return 0
    fi
    if command -v x-ui >/dev/null 2>&1; then
        local p
        p=$(command -v x-ui)
        # /usr/bin/x-ui обычно bash-обёртка, а реальный Go-бинарник лежит рядом в /usr/local/x-ui/x-ui
        if file "$p" 2>/dev/null | grep -qi "ELF"; then
            echo "$p"
            return 0
        fi
    fi
    return 1
}

detect_xui_url() {
    if [ -n "${XUI_URL:-}" ]; then
        echo "${XUI_URL%/}"
        return 0
    fi

    local show_out port base_path proto host listen_out listen_ip
    show_out=$("$XUI_BIN_PATH" setting -show 2>/dev/null) || {
        echo "Не удалось прочитать настройки 3x-ui через '${XUI_BIN_PATH} setting -show'." >&2
        return 1
    }

    port=$(echo "$show_out" | awk -F': ' '/^port:/ {print $2}' | tr -d '\r\n ')
    base_path=$(echo "$show_out" | awk -F': ' '/^webBasePath:/ {print $2}' | tr -d '\r\n ')

    if echo "$show_out" | grep -q "Panel is secure with SSL"; then
        proto="https"
    else
        proto="http"
    fi

    listen_out=$("$XUI_BIN_PATH" setting -getListen 2>/dev/null || true)
    listen_ip=$(echo "$listen_out" | awk -F': ' '/^listenIP:/ {print $2}' | tr -d '\r\n ')
    if [ -z "$listen_ip" ] || [ "$listen_ip" = "0.0.0.0" ] || [ "$listen_ip" = "::" ]; then
        host="127.0.0.1"
    else
        host="$listen_ip"
    fi

    if [ -z "$port" ]; then
        echo "Не удалось определить порт панели 3x-ui." >&2
        return 1
    fi

    # Нормализуем webBasePath: "" или "/prefix" без завершающего слэша
    base_path="/${base_path#/}"
    base_path="${base_path%/}"
    if [ "$base_path" = "/" ]; then
        base_path=""
    fi

    echo "${proto}://${host}:${port}${base_path}"
}

xui_authenticate() {
    # 1) Если уже есть рабочий XUI_TOKEN, проверяем его
    if [ -n "${XUI_TOKEN:-}" ]; then
        if python3 - "$PANEL_URL" "$XUI_TOKEN" <<'PY' >/dev/null 2>&1
import ssl, sys, urllib.request
url, token = sys.argv[1], sys.argv[2]
req = urllib.request.Request(f"{url}/panel/api/inbounds/list", headers={"Authorization": f"Bearer {token}"})
ctx = ssl._create_unverified_context()
with urllib.request.urlopen(req, context=ctx, timeout=10) as r:
    if r.status != 200:
        sys.exit(1)
PY
        then
            XUI_AUTH_MODE="token"
            return 0
        fi
        XUI_TOKEN=""
    fi

    # 1b) Если уже есть валидная cookie-сессия (для 3x-ui v2.x), переиспользуем её
    if [ "${XUI_AUTH_MODE:-}" = "cookie" ] && [ -f "$COOKIE_FILE" ]; then
        if python3 - "$PANEL_URL" "$COOKIE_FILE" <<'PY' >/dev/null 2>&1
import http.cookiejar, ssl, sys, urllib.request
url, cookie_file = sys.argv[1], sys.argv[2]
cj = http.cookiejar.MozillaCookieJar(cookie_file)
cj.load(ignore_discard=True, ignore_expires=True)
ctx = ssl._create_unverified_context()
opener = urllib.request.build_opener(urllib.request.HTTPSHandler(context=ctx), urllib.request.HTTPCookieProcessor(cj))
with opener.open(urllib.request.Request(f"{url}/panel/api/inbounds/list"), timeout=10) as r:
    if r.status != 200:
        sys.exit(1)
PY
        then
            return 0
        fi
    fi

    # 2) Пробуем получить API-токен через CLI 3x-ui v3.x (-getApiToken)
    if [ -n "${XUI_BIN_PATH:-}" ] && [ -x "${XUI_BIN_PATH}" ]; then
        local tok_out tok
        tok_out=$("$XUI_BIN_PATH" setting -getApiToken -tokenName "vk-turn-proxy" 2>/dev/null || true)
        tok=$(echo "$tok_out" | awk -F': ' '/^apiToken:/ {print $2}' | tr -d '\r\n ')
        if [ -z "$tok" ]; then
            tok_out=$("$XUI_BIN_PATH" setting -getApiToken 2>/dev/null || true)
            tok=$(echo "$tok_out" | awk -F': ' '/^apiToken:/ {print $2}' | tr -d '\r\n ')
        fi
        if [ -n "$tok" ]; then
            XUI_TOKEN="$tok"
            XUI_AUTH_MODE="token"
            return 0
        fi
    fi

    # 3) Fallback для старых версий 3x-ui (v2.x) без -getApiToken: вход по логину/паролю
    local user="${XUI_USER:-}"
    local pass="${XUI_PASS:-}"
    if [ -z "$user" ]; then
        read -r -p "Логин панели 3x-ui: " user
    fi
    if [ -z "$pass" ]; then
        read -r -s -p "Пароль панели 3x-ui: " pass
        echo
    fi

    python3 - "$PANEL_URL" "$user" "$pass" "$COOKIE_FILE" <<'PY'
import http.cookiejar, json, ssl, sys, urllib.parse, urllib.request

url, user, passw, cookie_file = sys.argv[1:5]
cj = http.cookiejar.MozillaCookieJar(cookie_file)
ctx = ssl._create_unverified_context()
opener = urllib.request.build_opener(
    urllib.request.HTTPSHandler(context=ctx),
    urllib.request.HTTPCookieProcessor(cj),
)
data = urllib.parse.urlencode({"username": user, "password": passw}).encode()
req = urllib.request.Request(f"{url}/login", data=data, method="POST")
with opener.open(req, timeout=15) as resp:
    body = json.loads(resp.read().decode())
    if not body.get("success"):
        raise SystemExit(f"Ошибка авторизации 3x-ui: {body.get('msg')}")
cj.save(ignore_discard=True, ignore_expires=True)
PY
    chmod 600 "$COOKIE_FILE"
    XUI_AUTH_MODE="cookie"
}

save_state() {
    mkdir -p "$VKT_DIR"
    umask 077
    cat > "$STATE_FILE" <<EOF
PANEL_URL=$(printf '%q' "$PANEL_URL")
XUI_BIN_PATH=$(printf '%q' "${XUI_BIN_PATH:-}")
XUI_AUTH_MODE=$(printf '%q' "${XUI_AUTH_MODE:-token}")
XUI_TOKEN=$(printf '%q' "${XUI_TOKEN:-}")
INBOUND_ID=$(printf '%q' "$INBOUND_ID")
WG_PORT=$(printf '%q' "$WG_PORT")
WG_SUBNET=$(printf '%q' "$WG_SUBNET")
WG_REMARK=$(printf '%q' "$WG_REMARK")
VKT_PORT=$(printf '%q' "$VKT_PORT")
SERVER_PUB_KEY=$(printf '%q' "$SERVER_PUB_KEY")
EOF
    chmod 600 "$STATE_FILE"
}

load_state() {
    [ -f "$STATE_FILE" ] || { echo "Не найден $STATE_FILE — сначала выполни: $0 install" >&2; exit 1; }
    # shellcheck disable=SC1090
    source "$STATE_FILE"
}

cmd_install() {
    require_root

    log "Проверка окружения и наличия 3x-ui"
    ARCH=$(detect_arch)
    [ "$ARCH" = "unsupported" ] && { echo "Неизвестная архитектура: $(uname -m)" >&2; exit 1; }
    echo "Архитектура: $ARCH"

    XUI_BIN_PATH=$(detect_xui_bin) || {
        echo "Ошибка: 3x-ui не найден на сервере." >&2
        echo "Этот скрипт не устанавливает 3x-ui — сначала установите 3x-ui, затем повторите запуск." >&2
        exit 1
    }
    echo "Найден 3x-ui: $XUI_BIN_PATH"

    if ! systemctl is-active --quiet x-ui 2>/dev/null; then
        echo "Предупреждение: сервис x-ui не активен. Пробую запустить/проверить доступность панели..." >&2
    fi

    log "Проверка зависимостей (curl, python3)"
    if ! command -v curl >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
        apt update
        apt install -y curl python3
    fi

    log "Скачивание vk-turn-proxy (server-linux-${ARCH}) и quick_link.py"
    mkdir -p "$VKT_DIR"
    curl -fsSL -o "${VKT_DIR}/server-linux-${ARCH}" \
        "https://github.com/anton48/vk-turn-proxy/releases/latest/download/server-linux-${ARCH}"
    chmod +x "${VKT_DIR}/server-linux-${ARCH}"

    curl -fsSL -o "${VKT_DIR}/quick_link.py" \
        "https://raw.githubusercontent.com/anton48/vk-turn-proxy-ios/main/quick_link.py"

    log "Подключение к API 3x-ui"
    PANEL_URL=$(detect_xui_url)
    echo "URL панели: $PANEL_URL"
    XUI_TOKEN=""
    XUI_AUTH_MODE=""
    xui_authenticate
    echo "Авторизация в 3x-ui выполнена (режим: $XUI_AUTH_MODE)."

    log "Создание или проверка WireGuard Inbound в 3x-ui (${WG_REMARK}, 127.0.0.1:${WG_PORT})"
    local wg_setup_out
    wg_setup_out=$(python3 - "$PANEL_URL" "$XUI_AUTH_MODE" "${XUI_TOKEN:-}" "$COOKIE_FILE" "$VKT_DIR" "$WG_PORT" "$WG_SUBNET" "$WG_REMARK" <<'PY'
import base64, http.cookiejar, json, ssl, sys, urllib.error, urllib.request

panel_url, auth_mode, token, cookie_file, vkt_dir, wg_port, wg_subnet, wg_remark = sys.argv[1:9]
wg_port = int(wg_port)
sys.path.insert(0, vkt_dir)
import quick_link

ctx = ssl._create_unverified_context()
if auth_mode == "cookie":
    cj = http.cookiejar.MozillaCookieJar(cookie_file)
    cj.load(ignore_discard=True, ignore_expires=True)
    opener = urllib.request.build_opener(
        urllib.request.HTTPSHandler(context=ctx),
        urllib.request.HTTPCookieProcessor(cj),
    )
else:
    opener = urllib.request.build_opener(urllib.request.HTTPSHandler(context=ctx))

def api_call(method, path, payload=None):
    headers = {"Accept": "application/json"}
    data = None
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    if auth_mode == "token":
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(f"{panel_url}{path}", data=data, headers=headers, method=method)
    with opener.open(req, timeout=20) as resp:
        res = json.loads(resp.read().decode("utf-8"))
    if not res.get("success"):
        raise SystemExit(f"Ошибка API 3x-ui ({path}): {res.get('msg')}")
    return res

def pub_from_priv(priv_b64):
    raw = bytearray(base64.b64decode(priv_b64))
    raw[0] &= 248
    raw[31] &= 127
    raw[31] |= 64
    pub = quick_link._x25519(int.from_bytes(raw, "little"), 9).to_bytes(32, "little")
    return base64.b64encode(pub).decode("ascii")

inbounds = api_call("GET", "/panel/api/inbounds/list").get("obj") or []
existing = None
port_busy = None
for ib in inbounds:
    if ib.get("remark") == wg_remark and ib.get("protocol") == "wireguard":
        existing = ib
        break
    if ib.get("port") == wg_port:
        port_busy = ib

if existing is not None:
    settings = existing.get("settings")
    if isinstance(settings, str):
        settings = json.loads(settings)
    secret_key = settings.get("secretKey", "")
    if not secret_key:
        raise SystemExit(f"Найден inbound '{wg_remark}' (id={existing['id']}), но у него пустой secretKey.")
    server_pub = pub_from_priv(secret_key)
    print(f"INBOUND_ID={existing['id']}")
    print(f"SERVER_PUB_KEY={server_pub}")
    print(f"WG_PORT={existing['port']}")
    print("REUSED=1", file=sys.stderr)
    sys.exit(0)

if port_busy is not None:
    raise SystemExit(
        f"Порт {wg_port} в 3x-ui уже занят другим inbound (id={port_busy.get('id')}, "
        f"remark={port_busy.get('remark')!r}, protocol={port_busy.get('protocol')}).\n"
        f"Задайте другой порт: WG_PORT=51821 {sys.argv[0]} install"
    )

server_priv, server_pub = quick_link.gen_wg_keypair()
wg_settings = {
    "mtu": 1280,
    "secretKey": server_priv,
    "peers": [],
    "clients": [],
    "noKernelTun": True,
    "subnetIp": f"{wg_subnet}.0",
    "subnetCidr": 24,
    "dns": "1.1.1.1",
    "clientAllowedIPs": "0.0.0.0/0",
}
sniffing = {
    "enabled": False,
    "destOverride": ["http", "tls", "quic", "fakedns"],
    "metadataOnly": False,
    "routeOnly": False,
}
payload = {
    "up": 0,
    "down": 0,
    "total": 0,
    "remark": wg_remark,
    "enable": True,
    "expiryTime": 0,
    "listen": "127.0.0.1",
    "port": wg_port,
    "protocol": "wireguard",
    "settings": json.dumps(wg_settings),
    "streamSettings": "",
    "sniffing": json.dumps(sniffing),
}
created = api_call("POST", "/panel/api/inbounds/add", payload).get("obj") or {}
inbound_id = created.get("id")
if not inbound_id:
    raise SystemExit("3x-ui не вернул id созданного inbound.")

# Перезапускаем Xray внутри 3x-ui, чтобы порт поднялся немедленно
api_call("POST", "/panel/api/server/restartXrayService", {})

print(f"INBOUND_ID={inbound_id}")
print(f"SERVER_PUB_KEY={server_pub}")
print(f"WG_PORT={wg_port}")
PY
)
    eval "$wg_setup_out"
    echo "WireGuard Inbound готов: id=${INBOUND_ID}, listen=127.0.0.1:${WG_PORT}"

    PUBIP=$(detect_pubip)
    echo "Публичный IP сервера: $PUBIP"

    log "Настройка systemd-сервиса vk-turn-proxy"
    cat > /etc/systemd/system/vk-turn-proxy.service <<EOF
[Unit]
Description=vk-turn-proxy server
After=network.target x-ui.service

[Service]
ExecStart=${VKT_DIR}/server-linux-${ARCH} -listen 0.0.0.0:${VKT_PORT} -connect 127.0.0.1:${WG_PORT} -srtp -logfile /var/log/srtp.server.log
Restart=always

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable --now vk-turn-proxy

    save_state

    cat <<EOF

====================================================================
Готово!

  Публичный адрес vk-turn-proxy: ${PUBIP}:${VKT_PORT}
  Бэкенд в 3x-ui: WireGuard Inbound #${INBOUND_ID} (127.0.0.1:${WG_PORT})

Не забудь открыть порт ${VKT_PORT} (TCP и UDP) в firewall/security group.
Локальный порт ${WG_PORT} наружу открывать НЕ нужно.

Дальше добавляй клиентов:
  $0 add-client ["<ссылка на VK-звонок>"] [номер_ip] [имя_клиента]
====================================================================
EOF
}

cmd_add_client() {
    require_root
    load_state

    [ -f "${VKT_DIR}/quick_link.py" ] || { echo "Не найден quick_link.py — сначала выполни: $0 install" >&2; exit 1; }

    local VK_LINK=""
    local SUFFIX=""
    local CLIENT_NAME=""

    if [[ "${1:-}" =~ ^[0-9]+$ ]]; then
        SUFFIX="$1"
        CLIENT_NAME="${2:-}"
        VK_LINK=""
    else
        VK_LINK="${1:-}"
        SUFFIX="${2:-}"
        CLIENT_NAME="${3:-}"
    fi

    # Проверяем / обновляем сессию (для cookie-режима при необходимости перелогинимся)
    xui_authenticate

    local PUBIP
    PUBIP=$(detect_pubip)

    local DEFAULT_VK_LINK="https://vk.me/join/placeholder"
    local ACTUAL_VK_LINK="${VK_LINK:-$DEFAULT_VK_LINK}"

    if [ -n "$VK_LINK" ]; then
        echo "Используется переданная ссылка на VK-звонок."
    else
        echo "Ссылка на VK-звонок не указана — используется временная заглушка для генерации."
    fi

    log "Добавление клиента в 3x-ui (Inbound #${INBOUND_ID}) и генерация ссылки"
    local result_out
    result_out=$(python3 - "$PANEL_URL" "$XUI_AUTH_MODE" "${XUI_TOKEN:-}" "$COOKIE_FILE" "$VKT_DIR" "$INBOUND_ID" "$WG_SUBNET" "$PUBIP" "$VKT_PORT" "$SERVER_PUB_KEY" "$ACTUAL_VK_LINK" "$SUFFIX" "$CLIENT_NAME" <<'PY'
import http.cookiejar, json, re, secrets, ssl, sys, urllib.error, urllib.request

(
    panel_url, auth_mode, token, cookie_file, vkt_dir,
    inbound_id, wg_subnet, pubip, vkt_port, server_pub,
    vk_link, suffix_arg, client_name_arg
) = sys.argv[1:14]

inbound_id = int(inbound_id)
sys.path.insert(0, vkt_dir)
import quick_link

ctx = ssl._create_unverified_context()
if auth_mode == "cookie":
    cj = http.cookiejar.MozillaCookieJar(cookie_file)
    cj.load(ignore_discard=True, ignore_expires=True)
    opener = urllib.request.build_opener(
        urllib.request.HTTPSHandler(context=ctx),
        urllib.request.HTTPCookieProcessor(cj),
    )
else:
    opener = urllib.request.build_opener(urllib.request.HTTPSHandler(context=ctx))

def api_call(method, path, payload=None):
    headers = {"Accept": "application/json"}
    data = None
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    if auth_mode == "token":
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(f"{panel_url}{path}", data=data, headers=headers, method=method)
    with opener.open(req, timeout=20) as resp:
        raw = resp.read().decode("utf-8")
        res = json.loads(raw)
    if not res.get("success"):
        raise RuntimeError(f"Ошибка API 3x-ui ({path}): {res.get('msg')}")
    return res

inbound = api_call("GET", f"/panel/api/inbounds/get/{inbound_id}").get("obj")
if not inbound:
    raise SystemExit(f"Inbound #{inbound_id} не найден в 3x-ui.")

settings = inbound.get("settings")
if isinstance(settings, str):
    settings = json.loads(settings)

existing_clients = settings.get("clients") or []
existing_peers = settings.get("peers") or []

used_octets = set()
used_emails = set()
pattern = re.compile(re.escape(wg_subnet + ".") + r"(\d+)")
for entry in list(existing_clients) + list(existing_peers):
    if entry.get("email"):
        used_emails.add(entry["email"])
    for aip in entry.get("allowedIPs") or []:
        m = pattern.search(str(aip))
        if m:
            used_octets.add(int(m.group(1)))

if suffix_arg:
    suffix = int(suffix_arg)
    if suffix < 2 or suffix > 254:
        raise SystemExit(f"Некорректный номер IP: {suffix} (допустимо 2..254).")
    if suffix in used_octets:
        raise SystemExit(f"IP {wg_subnet}.{suffix} уже занят в Inbound #{inbound_id}.")
else:
    suffix = None
    for cand in range(2, 255):
        if cand not in used_octets:
            suffix = cand
            break
    if suffix is None:
        raise SystemExit(f"Подсеть {wg_subnet}.0/24 заполнена (нет свободных IP).")

client_ip_32 = f"{wg_subnet}.{suffix}/32"
client_ip_24 = f"{wg_subnet}.{suffix}/24"

if client_name_arg:
    email = client_name_arg
else:
    email = f"vkturn-{inbound_id}-{suffix}"
    if email in used_emails:
        email = f"vkturn-{inbound_id}-{suffix}-{secrets.token_hex(2)}"

client_priv, client_pub = quick_link.gen_wg_keypair()

# Пробуем 3x-ui v3.x API (/panel/api/clients/add), при 404 — fallback на v2.x (update inbound)
added_via = "v3"
try:
    v3_payload = {
        "inboundIds": [inbound_id],
        "client": {
            "email": email,
            "enable": True,
            "privateKey": client_priv,
            "publicKey": client_pub,
            "allowedIPs": [client_ip_32],
        },
    }
    api_call("POST", "/panel/api/clients/add", v3_payload)
except urllib.error.HTTPError as e:
    if e.code != 404:
        body = e.read().decode("utf-8", errors="replace")
        raise SystemExit(f"HTTP {e.code} при добавлении клиента в 3x-ui: {body}")
    added_via = "v2"
    peers = list(settings.get("peers") or [])
    peers.append({
        "privateKey": client_priv,
        "publicKey": client_pub,
        "allowedIPs": [client_ip_32],
    })
    settings["peers"] = peers
    upd_payload = {
        "up": inbound.get("up", 0),
        "down": inbound.get("down", 0),
        "total": inbound.get("total", 0),
        "remark": inbound.get("remark", ""),
        "enable": inbound.get("enable", True),
        "expiryTime": inbound.get("expiryTime", 0),
        "listen": inbound.get("listen", "127.0.0.1"),
        "port": inbound.get("port"),
        "protocol": inbound.get("protocol", "wireguard"),
        "settings": json.dumps(settings),
        "streamSettings": inbound.get("streamSettings", "") if isinstance(inbound.get("streamSettings"), str) else json.dumps(inbound.get("streamSettings") or {}),
        "sniffing": inbound.get("sniffing", "") if isinstance(inbound.get("sniffing"), str) else json.dumps(inbound.get("sniffing") or {}),
    }
    api_call("POST", f"/panel/api/inbounds/update/{inbound_id}", upd_payload)
    api_call("POST", "/panel/api/server/restartXrayService", {})

link_settings = dict(quick_link.CONFIG)
link_settings.pop("presharedKey", None)
link_settings["privateKey"] = client_priv
link_settings["peerPublicKey"] = server_pub
link_settings["tunnelAddress"] = client_ip_24
link_settings["peerAddress"] = f"{pubip}:{vkt_port}"
link_settings["vkLink"] = vk_link

quick_link.validate(link_settings)
link = quick_link.build_link(link_settings)

print(f"ADDED_VIA={added_via}")
print(f"CLIENT_EMAIL={email}")
print(f"CLIENT_IP={client_ip_24}")
print(f"LINK={link}")
PY
)

    local LINK CLIENT_EMAIL CLIENT_IP ADDED_VIA
    LINK=$(echo "$result_out" | sed -n 's/^LINK=//p')
    CLIENT_EMAIL=$(echo "$result_out" | sed -n 's/^CLIENT_EMAIL=//p')
    CLIENT_IP=$(echo "$result_out" | sed -n 's/^CLIENT_IP=//p')
    ADDED_VIA=$(echo "$result_out" | sed -n 's/^ADDED_VIA=//p')

    echo ""
    echo "$LINK"

    cat <<EOF

====================================================================
Клиент добавлен в 3x-ui (${ADDED_VIA}):
  Имя (email): ${CLIENT_EMAIL}
  IP в туннеле: ${CLIENT_IP}

Ссылка vkturnproxy://import?data=... выше — открой её на iPhone
(или Settings → Import from connection link в приложении).
EOF

    if [ -z "$VK_LINK" ]; then
        cat <<EOF

Примечание: Ссылка на VK-звонок не была указана при генерации.
Укажи актуальную ссылку прямо в приложении на iPhone (Settings → VK Link).
EOF
    fi
    echo "===================================================================="
}

cmd_uninstall() {
    require_root

    local has_state=0
    if [ -f "$STATE_FILE" ]; then
        load_state
        has_state=1
    fi

    echo "Будут удалены:"
    echo "  - сервис vk-turn-proxy (systemd) и файлы в ${VKT_DIR}"
    if [ "$has_state" -eq 1 ]; then
        echo "  - WireGuard Inbound #${INBOUND_ID} (${WG_REMARK}) внутри 3x-ui"
    fi
    echo "  (Сама панель 3x-ui удалена НЕ будет.)"
    read -r -p "Продолжить? [y/N] " CONFIRM
    case "$CONFIRM" in
        y|Y|yes|YES) ;;
        *) echo "Отменено."; exit 0 ;;
    esac

    log "Остановка и удаление vk-turn-proxy"
    systemctl disable --now vk-turn-proxy 2>/dev/null || true
    rm -f /etc/systemd/system/vk-turn-proxy.service
    systemctl daemon-reload

    if [ "$has_state" -eq 1 ]; then
        log "Удаление WireGuard Inbound #${INBOUND_ID} из 3x-ui"
        if xui_authenticate; then
            python3 - "$PANEL_URL" "$XUI_AUTH_MODE" "${XUI_TOKEN:-}" "$COOKIE_FILE" "$INBOUND_ID" <<'PY' || echo "Предупреждение: не удалось удалить inbound автоматически — удали его вручную в 3x-ui." >&2
import http.cookiejar, json, ssl, sys, urllib.request
panel_url, auth_mode, token, cookie_file, inbound_id = sys.argv[1:6]
ctx = ssl._create_unverified_context()
if auth_mode == "cookie":
    cj = http.cookiejar.MozillaCookieJar(cookie_file)
    cj.load(ignore_discard=True, ignore_expires=True)
    opener = urllib.request.build_opener(urllib.request.HTTPSHandler(context=ctx), urllib.request.HTTPCookieProcessor(cj))
else:
    opener = urllib.request.build_opener(urllib.request.HTTPSHandler(context=ctx))

def post(path):
    headers = {"Accept": "application/json", "Content-Type": "application/json"}
    if auth_mode == "token":
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(f"{panel_url}{path}", data=b"{}", headers=headers, method="POST")
    with opener.open(req, timeout=15) as r:
        return json.loads(r.read().decode("utf-8"))

post(f"/panel/api/inbounds/del/{inbound_id}")
post("/panel/api/server/restartXrayService")
PY
        else
            echo "Не удалось авторизоваться в 3x-ui — удали Inbound #${INBOUND_ID} вручную через панель." >&2
        fi
    fi

    log "Удаление файлов ${VKT_DIR}"
    rm -rf "$VKT_DIR"

    cat <<EOF

====================================================================
Готово. vk-turn-proxy удалён, панель 3x-ui не затронута.

Не тронуто (удали вручную при необходимости):
  - открытый порт ${VKT_PORT} в firewall/security group
====================================================================
EOF
}

case "${1:-}" in
    install)
        cmd_install
        ;;
    add-client)
        shift
        cmd_add_client "$@"
        ;;
    uninstall)
        cmd_uninstall
        ;;
    *)
        echo "Использование:"
        echo "  $0 install"
        echo "  $0 add-client [\"<ссылка на VK-звонок>\"] [номер_ip] [имя_клиента]"
        echo "  $0 uninstall"
        exit 1
        ;;
esac
