# vnm_setup

Требования: root, Ubuntu 22.04+ / Debian 12+ / AlmaLinux 9+, amd64.

## Установка

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/betweend/vnm_setup/main/setup-vnm-warp.sh)
```

Первый запуск с проверкой kill-switch (на 10 секунд уронит WARP и проверит, что утечки нет):

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/betweend/vnm_setup/main/setup-vnm-warp.sh) --test-killswitch
```

## Опции

| Опция | Описание |
|---|---|
| `--awg-if=awg0` | имя интерфейса, если не определился сам |
| `--license=KEY` | ключ WARP+ |
| `--no-enforce` | установить, но оставить режим `observe` (ничего не режется) |
| `--test-killswitch` | проверить, что при упавшем WARP нет утечки |

## Проверка

```bash
vnm status                  # режимы, состояние WARP, ошибки
vnm doctor                  # сквозная проверка
vnm test github.com         # избранный: напрямую
vnm test 1.1.1.1            # остальное: через WARP
journalctl -u vnm-agent -f  # логи
```

С клиента откройте `https://www.cloudflare.com/cdn-cgi/trace`: должно быть `warp=on`.

## Управление

```bash
vnm egress enforce -auto-rollback 5m   # включить политику (с авто-откатом)
vnm egress confirm                     # подтвердить включение
vnm egress rollback                    # вернуть прежний режим
vnm egress off -allow-leak             # снять политику (трафик пойдёт с IP VPS!)
vnm lists update                       # обновить списки
systemctl restart vnm-agent            # применить изменения в /etc/vnm/config.yaml
systemctl disable --now vnm-extra      # убрать IPv6-блок и DNS-редирект клиентов
```

## Файлы

| Путь | Что это |
|---|---|
| `/etc/vnm/config.yaml` | конфиг политики (избранные, exempt) |
| `/etc/vnm/config.yaml.base`, `.orig.*` | бэкапы конфига |
| `/opt/vnm-src` | исходники vnm |
| `/usr/local/bin/vnm` | бинарник |
