#!/usr/bin/env bash
# setup-vnm-warp.sh
#
# Ставит Go, собирает lib4u/vnm, поднимает WARP-выход и настраивает политику:
#   избранные сервисы -> напрямую, всё остальное -> WARP, при падении WARP -> block.
# AmneziaWG должен быть уже установлен.
#
# Запуск:   bash setup-vnm-warp.sh [опции]
# Опции:    --awg-if=awg0        имя интерфейса AmneziaWG (по умолчанию определяется сам)
#           --license=KEY        ключ WARP+ (необязательно)
#           --no-enforce         только установить, оставить режим observe
#           --test-killswitch    после включения на 10 сек положить WARP и проверить, что утечки нет

set -Eeuo pipefail

REPO_URL="https://github.com/lib4u/vnm.git"
SRC_DIR="/opt/vnm-src"
GO_ROOT="/usr/local/go-vnm"
CFG="/etc/vnm/config.yaml"
EXTRA_NFT="/etc/vnm/extra.nft"
TRACE_URL="https://www.cloudflare.com/cdn-cgi/trace"

AWG_IF="${AWG_IF:-}"
WARP_LICENSE="${WARP_LICENSE:-}"
DO_ENFORCE=1
TEST_KS=0

log()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
trap 'die "Ошибка на строке $LINENO. Состояние безопасное: если дошло до vnm, он остался в режиме observe."' ERR

for a in "$@"; do
  case "$a" in
    --awg-if=*)        AWG_IF="${a#*=}" ;;
    --license=*)       WARP_LICENSE="${a#*=}" ;;
    --no-enforce)      DO_ENFORCE=0 ;;
    --test-killswitch) TEST_KS=1 ;;
    -h|--help)         sed -n '2,14p' "$0" 2>/dev/null || true; exit 0 ;;
    *) die "Неизвестная опция: $a" ;;
  esac
done

[[ $EUID -eq 0 ]] || die "Запускайте от root."

# ---------------------------------------------------------------- ОС и пакеты
. /etc/os-release
[[ "$(uname -m)" == "x86_64" ]] || die "vnm поддерживает только amd64."
case "${ID:-}" in
  ubuntu|debian)
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq git curl ca-certificates tar make nftables python3 python3-yaml iproute2 >/dev/null ;;
  almalinux|rocky|rhel|centos)
    dnf install -y -q git curl ca-certificates tar make nftables python3 python3-pyyaml iproute >/dev/null ;;
  *) die "ОС ${ID:-?} не поддерживается (нужны Ubuntu/Debian/AlmaLinux)." ;;
esac

modprobe wireguard 2>/dev/null || true
if ip link add vnmtest0 type wireguard 2>/dev/null; then
  ip link del vnmtest0
else
  die "В ядре нет WireGuard (нужен для выхода WARP)."
fi

# ---------------------------------------------------------------- Определение сети
IF_DEF="$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')"
[[ -n "$IF_DEF" ]] || die "Не найден default-маршрут IPv4."
IP4="$(ip -4 -o addr show dev "$IF_DEF" scope global | awk '{print $4}' | cut -d/ -f1 | head -1)"
IP6="$(ip -6 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1 || true)"
HAS6=0
if [[ -n "$IP6" ]] && ip -6 route show default 2>/dev/null | grep -q .; then HAS6=1; fi
PUB4="$(curl -4fsS --max-time 8 "$TRACE_URL" 2>/dev/null | sed -n 's/^ip=//p' || true)"
SSH_PORT="$(sshd -T 2>/dev/null | awk '/^port /{print $2; exit}' || true)"; SSH_PORT="${SSH_PORT:-22}"
SSH_CLIENT_IP="${SSH_CONNECTION%% *}"; [[ "$SSH_CLIENT_IP" =~ ^[0-9.]+$ ]] || SSH_CLIENT_IP=""

if [[ -z "$AWG_IF" ]] && command -v awg >/dev/null 2>&1; then
  AWG_IF="$(awg show interfaces 2>/dev/null | awk '{print $1; exit}' || true)"
fi
[[ -n "$AWG_IF" ]] || AWG_IF="$(ip -o link | awk -F': ' '$2 ~ /^awg/ {sub(/@.*/,"",$2); print $2; exit}')"
AWG_IP=""; AWG_CT=""; AWG_NET=""
if [[ -z "$AWG_IF" ]] && command -v docker >/dev/null 2>&1; then
  # AmneziaWG в Docker: клиентский трафик выходит с хоста через docker-мост контейнера
  AWG_CT="$(docker ps --format '{{.Names}}' 2>/dev/null | grep -Ei 'awg|amnezia.*wg' | head -1 || true)"
  if [[ -n "$AWG_CT" ]]; then
    read -r AWG_NET AWG_IP < <(docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{$v.Gateway}}{{"\n"}}{{end}}' "$AWG_CT" 2>/dev/null \
      | awk 'NF==2 {print; exit}') || true
    [[ -n "${AWG_IP:-}" ]] && AWG_IF="$(ip -o -4 addr show | awk -v g="$AWG_IP" 'index($4, g"/")==1 {print $2; exit}')"
  fi
fi
if [[ -n "$AWG_IF" && -z "$AWG_IP" ]]; then
  AWG_IP="$(ip -4 -o addr show dev "$AWG_IF" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -1 || true)"
fi

log "Интерфейс:   $IF_DEF   IPv4: ${IP4:-нет} (публичный: ${PUB4:-?})"
log "IPv6:        $([[ $HAS6 -eq 1 ]] && echo "есть ($IP6)" || echo "нет")"
log "SSH:         порт $SSH_PORT, ваш IP: ${SSH_CLIENT_IP:-не определён}"
if [[ -n "$AWG_CT" ]]; then
  log "AmneziaWG:   Docker, контейнер $AWG_CT, сеть ${AWG_NET:-?}, мост ${AWG_IF:-?} ${AWG_IP:+($AWG_IP)}"
else
  log "AmneziaWG:   ${AWG_IF:-НЕ НАЙДЕН} ${AWG_IP:+($AWG_IP)}"
fi
[[ -n "$AWG_IF" ]] || warn "AWG не найден (ни на хосте, ни в Docker): IPv6-защита и DNS-редирект будут пропущены. Укажите --awg-if=ИМЯ (для Docker — имя моста br-xxxx)."
[[ -n "$SSH_CLIENT_IP" ]] || warn "Ваш SSH-IP не определён (запуск через sudo/su?). Он не попадёт в exempt — будьте осторожны."

# ---------------------------------------------------------------- Go
log "Устанавливаю Go (отдельно в $GO_ROOT)"
read -r GO_VER GO_SHA < <(curl -fsSL 'https://go.dev/dl/?mode=json' | python3 -c '
import json, sys
for r in json.load(sys.stdin):
    for f in r["files"]:
        if f["os"] == "linux" and f["arch"] == "amd64" and f["kind"] == "archive":
            print(r["version"], f["sha256"]); sys.exit()
')
[[ -n "${GO_VER:-}" ]] || die "Не удалось узнать версию Go."
if [[ "$("$GO_ROOT/bin/go" version 2>/dev/null | awk '{print $3}')" != "$GO_VER" ]]; then
  TMP="$(mktemp -d)"
  curl -fsSL "https://go.dev/dl/${GO_VER}.linux-amd64.tar.gz" -o "$TMP/go.tgz"
  echo "${GO_SHA}  $TMP/go.tgz" | sha256sum -c - >/dev/null
  tar -xzf "$TMP/go.tgz" -C "$TMP"
  rm -rf "$GO_ROOT"; mv "$TMP/go" "$GO_ROOT"; rm -rf "$TMP"
fi
log "Go: $GO_VER"

# ---------------------------------------------------------------- Сборка vnm
log "Собираю vnm"
if [[ -d "$SRC_DIR/.git" ]]; then git -C "$SRC_DIR" pull -q --ff-only; else git clone -q --depth 1 "$REPO_URL" "$SRC_DIR"; fi
( cd "$SRC_DIR" && \
  PATH="$GO_ROOT/bin:$PATH" GOTOOLCHAIN=local GOFLAGS=-buildvcs=false \
  GOCACHE=/var/cache/vnm-go GOPATH=/var/cache/vnm-gopath make build )
install -m 755 "$SRC_DIR/bin/vnm" /usr/local/bin/vnm
log "vnm: $(vnm version 2>&1 | head -1)"

# ---------------------------------------------------------------- Базовый конфиг (observe)
mkdir -p /etc/vnm
# Всегда стартуем от штатного конфига из репозитория (старый сохраняем в бэкап)
if [[ -f "$CFG" ]]; then cp -a "$CFG" "$CFG.orig.$(date +%s)"; fi
cp -f "$SRC_DIR/configs/vnm.yaml" "$CFG"

# Python-патчер конфига (схема lists/policy — по configs/vnm.yaml и README vnm).
# stage=base: только mode=observe. stage=policy VARIANT: избранные -> direct, остальное -> WARP.
# VARIANT 1: geosite/geoip + 0.0.0.0/0; 2: geosite/geoip + две половины IPv4;
#         3: только явные домены + 0.0.0.0/0; 4: только явные домены + две половины.
PATCHER="$(mktemp)"
cat >"$PATCHER" <<'PY'
import os, re, sys, yaml
path, stage = sys.argv[1], sys.argv[2]
variant = int(sys.argv[3]) if len(sys.argv) > 3 else 1
use_geo = variant in (1, 2)
halves = variant in (2, 4)

# PyYAML понимает YAML 1.1: off/no/on/yes превращаются в булевы значения
# (mode: off -> false, страна "no" -> False). vnm этого не прощает.
# Оставляем булевыми только true/false, остальное остаётся строками.
class Loader(yaml.SafeLoader):
    pass
Loader.yaml_implicit_resolvers = {
    k: [(t, r) for t, r in v if t != "tag:yaml.org,2002:bool"]
    for k, v in yaml.SafeLoader.yaml_implicit_resolvers.items()
}
Loader.add_implicit_resolver("tag:yaml.org,2002:bool",
                             re.compile(r"^(?:true|True|false|False)$"), list("tTfF"))

cfg = yaml.load(open(path), Loader=Loader) or {}
cfg["mode"] = "observe"

if stage == "policy":
    fav_suffix = """
        youtube.com youtu.be youtube-nocookie.com googlevideo.com ytimg.com ggpht.com
        instagram.com cdninstagram.com igcdn.com
        facebook.com fb.com fbcdn.net fbsbx.com facebook.net messenger.com meta.com fb.me
        whatsapp.com whatsapp.net wa.me
        telegram.org telegram.me t.me telegra.ph telesco.pe tdesktop.com cdn-telegram.org
        twitter.com x.com t.co twimg.com
        spotify.com scdn.co spotifycdn.com
        chatgpt.com openai.com oaistatic.com oaiusercontent.com
        claude.ai anthropic.com claudeusercontent.com
        github.com githubusercontent.com githubassets.com github.io githubapp.com ghcr.io
        satx.cloud vpslayer.net
    """.split()
    # Telegram-клиенты часто ходят на голые IP, без DNS
    tg_cidr = """
        149.154.160.0/20 91.108.4.0/22 91.108.8.0/22 91.108.12.0/22 91.108.16.0/22
        91.108.20.0/22 91.108.56.0/22 91.105.192.0/23 95.161.64.0/20 185.76.151.0/24
    """.split()
    # Локальные сети (docker-мосты, amnezia-dns) и конечные точки WARP не должны попасть в catch-all
    local_cidr = """
        10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16
        127.0.0.0/8 224.0.0.0/4 240.0.0.0/4
        162.159.192.0/24 162.159.193.0/24 162.159.195.0/24
    """.split()

    lists = [
        {"name": "local_net",  "extra_cidr": local_cidr},
        {"name": "fav_suffix", "suffix": fav_suffix},
        {"name": "fav_cidr",   "extra_cidr": tg_cidr},
    ]
    rule1 = ["local_net", "fav_suffix", "fav_cidr"]
    if use_geo:
        lists.append({"name": "fav_domain", "domain": [
            "geosite:youtube", "geosite:instagram", "geosite:telegram", "geosite:whatsapp",
            "geosite:facebook", "geosite:twitter", "geosite:spotify", "geosite:openai",
            "geosite:github"]})
        lists.append({"name": "fav_ip",
                      "ip": ["geoip:telegram", "geoip:facebook", "geoip:twitter"],
                      "bounds": {"min": 5, "max": 50000, "max_change": 0.9}})
        rule1 += ["fav_domain", "fav_ip"]
    lists.append({"name": "catch_all",
                  "extra_cidr": ["0.0.0.0/1", "128.0.0.0/1"] if halves else ["0.0.0.0/0"]})

    # Списки guard оставляем как в штатном конфиге (guard выключен, но правила на них ссылаются)
    keep = [l for l in (cfg.get("lists") or [])
            if isinstance(l, dict) and l.get("name") in ("antiscanner", "skipa", "gov_networks")]
    cfg["lists"] = lists + keep
    cfg["policy"] = [
        {"lists": rule1, "action": "direct"},
        {"lists": ["catch_all"], "action": "exit:warp", "fallback": "block"},
    ]

    ex = cfg.get("exempt") or []
    if not isinstance(ex, list):
        sys.exit("exempt в конфиге не список — схема отличается от ожидаемой")
    ex = [e for e in ex if not str(e).startswith("203.0.113.")]
    for ip in os.environ.get("EXEMPT_IPS", "").split():
        cidr = ip if "/" in ip else ip + "/32"
        if cidr not in ex:
            ex.append(cidr)
    cfg["exempt"] = ex
yaml.safe_dump(cfg, open(path, "w"), allow_unicode=True, sort_keys=False)
PY

python3 "$PATCHER" "$CFG" base

# ---------------------------------------------------------------- Установка vnm + WARP
if [[ ! -d /etc/vnm/exits/warp ]]; then
  log "vnm install (WARP, юниты; SSH/fail2ban/sysctl не трогаю)"
  vnm install -skip-base ${WARP_LICENSE:+-license "$WARP_LICENSE"}
else
  log "WARP-выход уже зарегистрирован, пропускаю vnm install"
fi
systemctl enable --now vnm-agent vnm-dns >/dev/null 2>&1 || true

# ---------------------------------------------------------------- Политика
log "Записываю политику: избранные -> direct, остальное -> WARP, fallback: block"
cp -a "$CFG" "$CFG.base"

restore_base() { cp -a "$CFG.base" "$CFG"; systemctl restart vnm-agent || true; }

try_variant() {
  local v="$1" ts
  cp -f "$CFG.base" "$CFG"
  EXEMPT_IPS="${SSH_CLIENT_IP}" python3 "$PATCHER" "$CFG" policy "$v" || return 1
  ts="$(date '+%Y-%m-%d %H:%M:%S')"
  systemctl restart vnm-agent; sleep 6
  if journalctl -u vnm-agent --since "$ts" --no-pager 2>/dev/null | grep -q 'config is invalid'; then
    journalctl -u vnm-agent --since "$ts" --no-pager | grep 'config is invalid' | tail -1 | sed 's/.*"error"://' >&2
    return 1
  fi
  timeout 300 vnm lists update >/tmp/vnm-lists.log 2>&1 || { tail -n 5 /tmp/vnm-lists.log >&2; return 1; }
  return 0
}

applied=0
for v in 1 2 3 4; do
  log "Пробую вариант конфига #$v"
  if try_variant "$v"; then applied=1; log "Конфиг принят (вариант #$v)"; break; fi
  warn "Вариант #$v не принят"
done
if [[ $applied -ne 1 ]]; then
  restore_base
  die "vnm не принял ни один вариант конфига. Откатил на базовый, режим observe. Пришлите ошибки выше."
fi

# ---------------------------------------------------------------- Ждём WARP
log "Жду, пока WARP станет здоровым (до 2 минут)"
ok=0
for _ in $(seq 1 60); do
  if vnm doctor >/tmp/vnm-doctor.log 2>&1; then ok=1; break; fi
  sleep 2
done
[[ $ok -eq 1 ]] || { cat /tmp/vnm-doctor.log; die "vnm doctor не прошёл — WARP не поднялся. Режим observe, enforce не включал."; }

# ---------------------------------------------------------------- Доп. защита: IPv6
# Выходы WARP только IPv4: IPv6 от клиентов наружу не пускаем, иначе засветится v6-адрес VPS.
# (DNS клиентов на резолвер vnm перенаправляет сам vnm — отдельный редирект не нужен.)
: >"$EXTRA_NFT"
if [[ -n "$AWG_IF" && $HAS6 -eq 1 ]]; then
  cat >>"$EXTRA_NFT" <<EOF
table inet vnm_v6guard {
  chain fwd { type filter hook forward priority -10; policy accept;
    iifname "$AWG_IF" meta nfproto ipv6 drop }
}
EOF
  log "IPv6 от клиентов $AWG_IF блокируется (клиенты уйдут на IPv4)"
elif [[ $HAS6 -eq 1 ]]; then
  warn "У сервера есть IPv6, а интерфейс AWG не найден: IPv6 клиентов не заблокирован и может светить адрес VPS. Укажите --awg-if=ИМЯ."
fi
if [[ -s "$EXTRA_NFT" ]]; then
  cat >/etc/systemd/system/vnm-extra.service <<EOF
[Unit]
Description=vnm extra nftables rules (IPv6 guard)
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStartPre=-/usr/sbin/nft delete table inet vnm_v6guard
ExecStart=/usr/sbin/nft -f $EXTRA_NFT
ExecStop=-/usr/sbin/nft delete table inet vnm_v6guard
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable vnm-extra.service >/dev/null 2>&1
  systemctl restart vnm-extra.service
fi

# ---------------------------------------------------------------- Включение enforce
if [[ $DO_ENFORCE -eq 0 ]]; then
  log "Готово. Режим observe. Включить: vnm egress enforce -auto-rollback 5m && vnm egress confirm"
  exit 0
fi

log "Включаю enforce (с авто-откатом через 10 минут, если что-то пойдёт не так)"
vnm egress enforce -auto-rollback 10m
sleep 8

warp_on() { curl -4fsS --max-time 8 "$TRACE_URL" 2>/dev/null | grep -q '^warp=on'; }

# Тест «как клиент»: одноразовый контейнер в той же docker-сети, что и AmneziaWG.
# Его трафик идёт через мост и FORWARD, как трафик клиентов VPN. DNS с моста vnm
# сам перенаправляет на свой резолвер.
CLIENT_TEST=0
if [[ -n "$AWG_NET" ]]; then
  if docker pull -q curlimages/curl:latest >/dev/null 2>&1; then
    CLIENT_TEST=1
  else
    warn "Не удалось скачать curlimages/curl — проверка «как клиент» будет пропущена."
  fi
fi
client_curl() { docker run --rm --network "$AWG_NET" --dns 1.1.1.1 curlimages/curl:latest "$@"; }
probe() {  # probe URL: идём как клиент (если можем), иначе с хоста
  if [[ $CLIENT_TEST -eq 1 ]]; then client_curl -4fsS --max-time 10 -o /dev/null "$1" >/dev/null 2>&1
  else curl -4fsS --max-time 8 -o /dev/null "$1" >/dev/null 2>&1; fi
}
client_warp_on() { client_curl -4fsS --max-time 10 "$TRACE_URL" 2>/dev/null | grep -q '^warp=on'; }
ok=0
for _ in 1 2 3 4 5; do if warp_on; then ok=1; break; fi; sleep 4; done
if [[ $ok -ne 1 ]]; then
  vnm egress rollback || true
  die "С сервера не вижу warp=on. Откатил egress в прежний режим (observe — всё идёт напрямую!). Смотрите: vnm status; vnm doctor; journalctl -u vnm-agent"
fi
log "Трафик сервера идёт через WARP (warp=on)"
if [[ $CLIENT_TEST -eq 1 ]]; then
  ok=0
  for _ in 1 2 3; do if client_warp_on; then ok=1; break; fi; sleep 4; done
  if [[ $ok -ne 1 ]]; then
    vnm egress rollback || true
    die "Трафик из docker-сети $AWG_NET НЕ идёт через WARP (клиенты VPN остались бы с IP VPS). Откатил egress (observe). Пришлите вывод: vnm status; vnm doctor; nft list ruleset | head -100"
  fi
  log "Трафик из docker-сети AmneziaWG (как клиенты VPN) идёт через WARP"
fi

# ---------------------------------------------------------------- Тест kill-switch (опционально)
if [[ $TEST_KS -eq 1 ]]; then
  WARP_IF="warp"; ip link show "$WARP_IF" >/dev/null 2>&1 || WARP_IF=""
  if [[ -z "$WARP_IF" ]]; then
    warn "Не нашёл интерфейс WARP, kill-switch тест пропущен."
  else
    log "Kill-switch тест: кладу $WARP_IF на 10 секунд"
    ip link set "$WARP_IF" down; sleep 4
    if probe "$TRACE_URL"; then
      warn "УТЕЧКА: неизбранный адрес доступен напрямую при упавшем WARP!"
    else
      log "OK: неизбранный адрес закрыт при упавшем WARP"
    fi
    if probe https://github.com; then
      log "OK: избранный (github.com) доступен напрямую"
    else
      warn "Избранный github.com недоступен при упавшем WARP"
    fi
    sleep 4; ip link set "$WARP_IF" up 2>/dev/null || true
    for _ in $(seq 1 20); do warp_on && break; sleep 3; done
    warp_on && log "WARP восстановился" || warn "WARP не восстановился за минуту, смотрите vnm status"
  fi
fi

vnm egress confirm
log "Готово. Egress подтверждён, режим enforce."
echo
vnm status || true
echo
echo "Проверка: vnm test github.com   (direct)  |  vnm test 1.1.1.1   (warp)"
echo "С клиента: откройте https://www.cloudflare.com/cdn-cgi/trace — должно быть warp=on, ip не $PUB4"
echo "Логи: journalctl -u vnm-agent -f"
