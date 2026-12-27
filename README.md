# HRENAVIGATOR

**Веб-панель Xray для роутеров Keenetic (XKeen + Entware).**

Панель управляет VLESS-подписками (Reality / TLS, XHTTP / TCP), профилями «Авто» с балансировщиком Xray, переключением активного сервера, автовыбором быстрейшего сервера, watchdog-проверкой доступности и периодическим обновлением подписок. Вход — по логину и паролю веб-интерфейса Keenetic (NDMS); панель работает только в локальной сети роутера.

- Репозиторий: <https://github.com/Crasheer/HRENAVIGATOR>
- UI: русский, тёмная тема, без внешних зависимостей и CDN
- Стек: BusyBox `sh`, `jq`, `awk`, `curl`, `lighttpd`, PHP CGI только для проверки пароля через NDMS
- Целевая платформа: Keenetic + Entware (`/opt`) + XKeen / Xray-core

## Возможности

- **Подписки**
  - добавление и удаление ссылок подписки;
  - разбор `vless://` ссылок (Reality и TLS; XHTTP и TCP);
  - импорт профилей «Авто» из JSON-конфигурации подписки Happ/INCY (балансировщик Xray, правила маршрутизации, outbounds);
  - ручное обновление всех или одной подписки из UI и API;
  - **автообновление по расписанию** (1 / 3 / 6 / 12 / 24 часа, по умолчанию 6 часов) через cron-worker;
  - при ошибке или пустом ответе сохраняются кэш серверов и результаты пингов.
- **Серверы**
  - список серверов и авто-профилей, TCP-пинг, проверка соединения (`probe`), тест скорости;
  - применение сервера к Xray с проверкой `xray run -test`, резервной копией и откатом при ошибке;
  - отображение «устаревшего» активного сервера, если параметры сервера в подписке изменились.
- **Автовыбор**
  - тест скорости серверов и выбор быстрейшего;
  - порог переключения (новый сервер должен быть заметно быстрее текущего);
  - список исключённых серверов;
  - внеочередной failover при сбое активного соединения.
- **Watchdog**
  - проверка доступности туннеля через локальный SOCKS Xray (работает при включённом автовыборе);
  - после сбоя инициирует внеочередной failover-тест для выбора рабочего сервера (с cooldown и без исключённых серверов).
- **Управление XKeen**
  - запуск / остановка / перезапуск штатного init XKeen (`S24xray` в современных версиях, `S99xkeen` в старых и лёгкой сборке), проверка соединения через активный сервер.
- **Обновление панели**
  - версия панели хранится в `VERSION` и показывается в футере и карточке «Обновление панели»;
  - проверка наличия новой версии по `VERSION` из GitHub-репозитория `Crasheer/HRENAVIGATOR`;
  - ручное обновление одной кнопкой: скачивание актуального архива `main`, запуск `install.sh`, перезапуск панели с сохранением `state.json`;
  - **автообновление по расписанию** (1 / 3 / 6 / 12 / 24 часа, по умолчанию 6 часов) через cron-worker `update.sh auto`;
  - статус, ошибка и версии «от → до» сохраняются в `state.json` и показываются в интерфейсе.
- **Обновление Xray**
  - карточка «Обновление Xray» в разделе «Управление»: текущая версия, доступное обновление, проверка и установка одной кнопкой;
  - версия берётся из последнего релиза `XTLS/Xray-core` на GitHub; на роутерах с достаточным местом в `/opt` скачивается официальный бинарник для архитектуры (`arm64-v8a` или `mips32le`), на маломощных `mipsel` (Giga) — UPX-сборка из `light/`/`light-arm64/` этого репозитория;
  - перед установкой бинарник проверяется (`xray version`), старый `settings.vnext` в `04_outbounds.json` автоматически переводится в плоский формат `26.12.22+`, конфигурация проверяется `xray run -test`; создаётся резервная копия, XKeen перезапускается, при ошибке выполняется откат;
  - после успешного обновления до `26.12.22+` график автоматически переходит на точные счётчики `Xray / туннель`.
- **Диагностика**
  - график скорости активного соединения: на Xray `26.12.22+` — точные счётчики StatsService по VLESS-outbound’ам активного сервера/Auto (`Xray / туннель`, `/opt/etc/xray/configs/08_hx_metrics.json`); на старых ядрах Xray (например, `26.2.6`) счётчик downlink обновляется только при закрытии соединения, поэтому график автоматически использует живые счётчики WAN-интерфейса (`WAN / <iface>`, например `WAN / ppp0`); в крайнем случае — `Proxy0`;
  - автоматическое создание и настройка `Proxy0` при установке (при первичном создании приоритет ниже провайдера, чтобы провайдер оставался основным по умолчанию); ручной приоритет `Proxy0` из веб-интерфейса Keenetic сохраняется, в том числе если Xray выбран основным подключением; на роутерах, где ещё нет компонента NDMS `proxy`, он ставится один раз с перезагрузкой;
  - выбор uplink-интерфейса для Xray;
  - просмотр логов Xray и панели;
  - статус памяти, диска, uptime, PID Xray, портов.
- **Безопасность**
  - авторизация выполняется через NDMS `/auth` роутера Keenetic (NDW4 Interactive с fallback NDW2), пароль не сохраняется;
  - сессия в cookie `hx_session` (`HttpOnly`, `SameSite=Strict`, 7 дней, привязка к IP);
  - CSRF-заголовок `X-HX: 1` для всех POST, проверка `Origin`, ограничение частоты попыток входа;
  - CSP и запрет кэширования; интерфейс только тёмный, без переключателя темы; внешние скрипты не загружаются;
  - `state.json` с ссылками подписок и токенами хранится только на роутере с правами `600`.

## Как это работает

- Панель — отдельный экземпляр `lighttpd`, который слушает только LAN-адрес роутера (по умолчанию `192.168.1.1:8095`) и не затрагивает другие экземпляры lighttpd.
- Статика лежит в `/opt/etc/hrenvpn-xray/www`, API — `/opt/etc/hrenvpn-xray/cgi-bin/api.sh`.
- Xray-конфигурация XKeen находится в `/opt/etc/xray/configs`. `install.sh` при необходимости один раз добавляет в `03_inbounds.json` локальный SOCKS `127.0.0.1:1182` для watchdog (существующий inbound не трогает). Сама панель меняет только:
  - `04_outbounds.json` — outbounds `proxy`, `direct`, `block`;
  - `07_hx_auto.json` — дополнительный файл с `routing` / `burstObservatory` / `observatory` для авто-профилей (создаётся и удаляется панелью).
- Перед применением конфигурация проверяется `xray run -test -confdir <tmp>`. При ошибке изменения откатываются; перед изменением создаётся резервная копия в `/opt/etc/hrenvpn-xray/backups/`.
- VLESS outbound’ы для обычных серверов собираются в плоском формате Xray-core 26.12.22 (`settings.address`, `settings.port`, `settings.id`, `settings.encryption`, `settings.flow`). Старая форма `settings.vnext` в Xray-core 26.12.22 удалена и вызывает ошибку `failed to build outbound handler for protocol vless` — это затрагивает и `mipsel` (Keenetic Giga), и `aarch64`. Начиная с версии `1.0.9` панель использует только новый формат.
- Тест скорости идёт через туннель выбранного сервера: основной источник — `speed.cloudflare.com`, при ошибке/`429` автоматически используются резервные `httpbin.org` и `speedtest.selectel.ru`. Это защищает ручной тест и автовыбор от лимитов Cloudflare при частых проверках (начиная с версии `1.1.0`).
- Xray outbounds привязываются к реальному сетевому интерфейсу WAN (`sockopt.interface`). Это не даёт собственному трафику Xray уйти в `Proxy0` и зациклиться, если трафик направлен через `Proxy0` политикой или резервом. `proxy0-setup.sh` синхронизирует `.uplink_iface` в `state.json` и `sockopt.interface` в outbounds с фактическим WAN netdev, даже если старое значение указывает на другой существующий интерфейс (например, `eth4` вместо `eth3`; с версии `1.4.4`). При первичном создании `Proxy0` получает приоритет ниже провайдера; если пользователь вручную меняет приоритет `Proxy0` в Keenetic (например, делает Xray основным), `proxy0-setup.sh` сохраняет выбранный приоритет и не возвращает его в резерв (с версии `1.4.3`).
- Запросы панели к NDMS CLI идут через `hx_ndmc` (`lib.sh`): в окружении lighttpd CGI унаследованный Entware `LD_LIBRARY_PATH` ломает системный `/bin/ndmc` (`initialization failure`), поэтому переменная очищается в подоболочке. С версии `1.0.4` это возвращает графику источник `Xray / Proxy0` вместо отката на `Uplink / eth3`.
- Фоновые задачи запускаются из cron:
  - `ip-sync.sh` — сверка закреплённого IPv4 активного сервера с текущей DNS A-записью (каждые 2 минуты);
  - `auto-select.sh` — плановый тест скорости и выбор сервера (не чаще раза в 3 часа при включённом автовыборе; внеочередной запуск — при failover);
  - `watchdog.sh` — проверка доступности туннеля (цикл с интервалом 30 секунд, запускается из cron как singleton);
  - `sub-refresh.sh` — автообновление подписок по расписанию (проверка каждую минуту, фактическое обновление — когда наступил срок или запрошен запуск);
  - `keendns-sync.sh` — автоисправление KeenDNS-прокси: если опубликованный сервис (`ip http proxy`) указывает upstream на loopback (`127.0.0.1:<порт панели>`), он переписывается на `HX_LISTEN_IP:<порт панели>` и конфигурация сохраняется (иначе KeenDNS отдаёт `502 Bad Gateway`);
  - `proxy0-setup.sh` — автосоздание/настройка нативного подключения `Proxy0` (`Xray`, SOCKS5 `127.0.0.1:1182`, при первичном создании приоритет ниже провайдера; ручной приоритет сохраняется, включая Xray как основное подключение), установка недостающего NDMS-компонента `proxy` (одна перезагрузка), статические bypass-маршруты для KeenDNS/NDNS и WireGuard endpoints через WAN, исключения WireGuard-подсетей из XKeen (`ip_exclude.lst`), создание служебной политики `XKeen` для ограничения Redirect только connmark-политикой, привязка outbounds Xray к WAN и восстановление IPv4-слоя `Proxy0` после сбоя (см. раздел «Нативное подключение Proxy0 (Xray)»);
  - `update.sh auto` — автообновление панели (cron каждые 10 минут; проверяет срок по `.app_update.interval`, сверяет `VERSION` с GitHub и при наличии новой версии устанавливает её).
- Ручное и автоматическое обновление подписок используют общий lock `/tmp/hrenvpn-xray/sub-refresh.lock`; при занятом lock ручной API возвращает `409 Conflict`.
- Самообновление использует отдельный lock `/tmp/hrenvpn-xray/app-update.lock` (устаревает через 900 секунд); ручной `update/run` и `update/check` при занятом lock возвращают `409 Conflict`.
- Версия панели: `/opt/etc/hrenvpn-xray/VERSION`; в репозитории она лежит в корневом `VERSION` и копируется `install.sh` при установке/обновлении.
- Состояние панели: `/opt/etc/hrenvpn-xray/state.json` (права `600`). В нём хранятся подписки, серверы, активный сервер, настройки автовыбора, автообновления подписок и панели, кэш результатов и статусы обновлений. Полные токены подписок и конфиги авто-профилей не возвращаются API/UI.
- Временные файлы, сессии и блокировки: `/tmp/hrenvpn-xray` (создаётся автоматически, очищается при перезагрузке).
- Логи: `/opt/var/log/hrenvpn-xray/panel.log`, `/opt/var/log/hrenvpn-xray/lighttpd-error.log`, `/opt/var/log/xray/error.log`.

## Требования

- Роутер Keenetic с установленным **Entware** в `/opt` и доступом по SSH под `root`.
- **XKeen + Xray-core** — ставится первой командой ниже. Современный XKeen создаёт init `/opt/etc/init.d/S24xray`, старые версии и лёгкая сборка — `/opt/etc/init.d/S99xkeen`; панель поддерживает оба варианта.
- **Лёгкая сборка Xray** — `install-xray.sh` поддерживает `mipsel` и `aarch64` (ARM64), автоматически выбирая `light/` или `light-arm64/`; см. раздел «Лёгкий вариант для mipsel и ARM64 (aarch64)».
- Свободный LAN-порт (по умолчанию `8095`); вход проверяется через веб-интерфейс Keenetic (NDMS `/auth`, по умолчанию `http://192.168.1.1/auth`).
- Для проверки и автообновления панели, а также для обновления Xray нужен доступ с роутера к GitHub: `raw.githubusercontent.com`, `github.com` и `api.github.com` (проверка последнего релиза `XTLS/Xray-core` и загрузка бинарника). Загрузчики используют IPv4 (`curl -4` / `wget -4`), чтобы не зависать на роутерах, где IPv6 есть в DNS, но не работает по факту. Без GitHub установка и обычная работа панели продолжаются, а проверка/обновление вернут ошибку.
- В `03_inbounds.json` XKeen должен быть inbound на порту `1181` (redirect/dokodemo-door); локальный SOCKS `127.0.0.1:1182` для health-check watchdog `install.sh` добавляет сам, если его нет (с резервной копией). Если порты отличаются, измените константы в `lib.sh` / `ops.sh` или переменную `HX_HEALTH_SOCKS_PORT`.

Пакеты Entware (`jq`, `curl`, `ca-bundle`, `lighttpd`, `lighttpd-mod-cgi`, `lighttpd-mod-setenv`, `php8-cgi`, `php8-mod-curl`, `php8-mod-sodium`) `install.sh` доустанавливает сам, если их нет. Установка и обновление выполняются от `root`, потому что панель редактирует `/opt/etc/xray/configs` и управляет init-скриптом XKeen.

## Установка

Подключитесь к роутеру по SSH под `root` и выполните две команды.

### 1. Xray (XKeen)

```sh
opkg install tar && curl -4 -fsSL https://raw.githubusercontent.com/Skrill0/XKeen/main/install.sh | PATH="/opt/sbin:/opt/bin:$PATH" sh
```

Это официальный установщик XKeen: скачивает `xkeen`, запускает `xkeen -i`, затем в меню выбирается установка XKeen + Xray (GeoIP/GeoSite — при необходимости). Если XKeen уже установлен, шаг можно пропустить.

Если установщик XKeen завершился ошибкой `xkeen: not found`, значит в SSH-сессии нет `/opt/sbin` в `PATH`: запустите установку напрямую — `/opt/sbin/xkeen -i`.

#### Лёгкий вариант для mipsel и ARM64 (aarch64) с малой внутренней памятью

Если внутренний накопитель маленький (например, Keenetic Giga KN-1010: ~55 МБ) или нужна минимальная сборка Xray без GeoIP/GeoSite, вместо шага 1 используйте лёгкую сборку Xray из этого репозитория:

```sh
curl -4 -fsSL https://raw.githubusercontent.com/Crasheer/HRENAVIGATOR/main/install-xray.sh | sh
```

Если `curl` ещё не установлен (частая ситуация на чистом Entware), выполните ту же установку через `wget`:

```sh
wget -4 -qO- https://raw.githubusercontent.com/Crasheer/HRENAVIGATOR/main/install-xray.sh | sh
```

`install-xray.sh` сам определяет архитектуру роутера (`uname -m` + `opkg print-architecture`) и ставит из репозитория:

- для **mipsel** — `light/`: `Xray-core v26.12.22` (`Xray-linux-mips32le`), UPX: ~9,3 МБ на флеше вместо ~34 МБ (при запуске распаковывается в ОЗУ, нужно ~40 МБ свободной RAM);
- для **aarch64 / ARM64** — `light-arm64/`: `Xray-core v26.12.22` (`Xray-linux-arm64-v8a`), UPX: ~10,0 МБ на флеше вместо ~33 МБ;
- XKeen-совместимый init `/opt/etc/init.d/S99xkeen` (Redirect, порт 1181 и локальный SOCKS `127.0.0.1:1182`, с `architecture="mipsel"` или `architecture="arm64-v8a"`);
- чистые конфиги `/opt/etc/xray/configs/01..06` и списки `/opt/etc/xkeen/*.lst`, без GeoIP/GeoSite.

Нужно не менее ~11 МБ свободно в `/opt` для mipsel и ~13 МБ для aarch64. Если XKeen/Xray уже установлены, скрипт откажется их перезаписывать (для осознанной перезаписи: `HX_LIGHT_FORCE=1`). После установки Xray выполните шаг 2 — `install.sh` панели.

### 2. HRENAVIGATOR

```sh
curl -4 -fsSL https://raw.githubusercontent.com/Crasheer/HRENAVIGATOR/main/install.sh | sh
```

Если `curl` ещё не установлен, используйте `wget`:

```sh
wget -4 -qO- https://raw.githubusercontent.com/Crasheer/HRENAVIGATOR/main/install.sh | sh
```

`install.sh` сам доустановит `curl`, `jq` и необходимые PHP-модули через `opkg` (для `opkg`/`wget` применяется IPv4-обёртка, чтобы `opkg update` не зависал на нерабочем IPv6).

Одна команда — всё остальное делает `install.sh`:

- скачивает актуальные исходники репозитория во временный каталог (локальный архив и клонирование не нужны);
- проверяет наличие XKeen/Xray и доустанавливает недостающие пакеты Entware через `opkg`;
- создаёт или сохраняет `/opt/etc/hrenvpn-xray/panel.conf`;
- копирует скрипты, API, UI, init-скрипт `S99hrenvpn-xray` и генерирует `lighttpd.conf` из `lighttpd.conf.in`;
- подставляет LAN-адрес из `panel.conf` в `HX_NDM_AUTH_URL` (`lib.sh`), чтобы вход работал при нестандартном LAN-адресе;
- делает резервную копию существующих управляемых файлов в `/opt/etc/hrenvpn-xray/backups/install-<дата>-<время>/`;
- **не перезаписывает** `state.json`, `backups/` и пользовательские данные; на чистой установке создаёт начальный `state.json` с правами `600`;
- один раз сохраняет копию штатного `04_outbounds.json` в `backups/04_outbounds.pre-install.json`;
- если в `03_inbounds.json` нет локального SOCKS `127.0.0.1:1182`, добавляет его для watchdog (с бэкапом `backups/03_inbounds.pre-health-socks.json`, проверкой `xray run -test` и перезапуском XKeen; существующий inbound не трогается);
- устанавливает `08_hx_metrics.json` (Xray StatsService на `127.0.0.1:10086`) для точного графика скорости туннеля, с проверкой конфигурации и перезапуском XKeen при изменении;
- сохраняет версию Xray в `/opt/etc/hrenvpn-xray/xray-version`: на Xray `26.12.22+` график использует метрики Xray, на более старых ядрах — живые счётчики WAN-интерфейса;
- запускает `keendns-sync.sh` и `proxy0-setup.sh`: `keendns-sync.sh` исправляет KeenDNS upstream на LAN-адрес панели, `proxy0-setup.sh` создаёт/настраивает нативное подключение `Proxy0` (если в прошивке нет компонента NDMS `proxy`, он ставится один раз с перезагрузкой роутера; после перезагрузки cron завершает настройку);
- добавляет в crontab `root` (без дублирования и без удаления других задач) строки для `ip-sync.sh`, `auto-select.sh`, `watchdog.sh`, `sub-refresh.sh`, `keendns-sync.sh`, `proxy0-setup.sh`, `update.sh auto`;
- проверяет синтаксис lighttpd, shell-скриптов и PHP;
- перезапускает только экземпляр панели `S99hrenvpn-xray`.

Если репозиторий уже скопирован на роутер, вместо одной команды можно выполнить `sh install.sh` из его корня.

### Проверка после установки

```sh
/opt/etc/init.d/S99hrenvpn-xray status
```

Откройте в браузере из локальной сети:

```text
http://<LAN_IP>:8095/
```

По умолчанию это `http://192.168.1.1:8095/`. Войдите с логином и паролем веб-интерфейса Keenetic — панель проверит их через NDMS `/auth` и не сохраняет.

### Обновление

Повторите вторую команду:

```sh
curl -4 -fsSL https://raw.githubusercontent.com/Crasheer/HRENAVIGATOR/main/install.sh | sh
```

Существующие `state.json`, `panel.conf` и `backups/` сохраняются; в `backups/install-*` создаётся резервная копия заменяемых файлов.

Панель также умеет обновляться сама: вкладка **«Управление» → «Обновление панели»** — кнопки «Проверить обновления», «Обновить панель» и переключатель «Автообновление» с интервалом (см. ниже).

## Настройка

### `panel.conf`

`/opt/etc/hrenvpn-xray/panel.conf`:

```sh
HX_LISTEN_IP=192.168.1.1   # LAN-адрес роутера, который слушает панель
HX_LISTEN_PORT=8095        # порт панели
HX_PANEL_TITLE="hrenvpn × Keenetic"
```

По умолчанию используется стандартный LAN-адрес Keenetic — `192.168.1.1`. Если LAN-адрес вашего роутера другой, измените `HX_LISTEN_IP` в `panel.conf` и повторите вторую команду установки (`curl -fsSL .../install.sh | sh`) или вручную перегенерируйте `lighttpd.conf` и перезапустите `S99hrenvpn-xray`. `install.sh` также обновляет `HX_NDM_AUTH_URL` в `lib.sh` под выбранный `HX_LISTEN_IP`.

### Доступ через KeenDNS

Панель слушает LAN-адрес роутера (`HX_LISTEN_IP`, по умолчанию `192.168.1.1:8095`), а **не** `127.0.0.1`. Если публикуете её через KeenDNS (`ip http proxy`), upstream должен указывать на тот же LAN-адрес и порт:

```text
KeenDNS-имя:  hvp.crashher.keenetic.pro
upstream:     http 192.168.1.1 8095
```

В CLI роутера:

```text
ip http proxy hvp upstream http 192.168.1.1 8095
system configuration save
```

Если ошибочно указать `upstream 127.0.0.1 8095`, KeenDNS отвечает **`502 Bad Gateway`**: на loopback панель не слушает. Начиная с версии `1.0.1` это исправляется автоматически: `install.sh` запускает `keendns-sync.sh` сразу после установки и добавляет его в cron каждую минуту. Скрипт находит прокси с upstream `127.0.0.1:<порт панели>` / `localhost:<порт>` / `[::1]:<порт>`, переписывает upstream на `http HX_LISTEN_IP HX_LISTEN_PORT`, сохраняет конфигурацию роутера и пишет запись `keendns sync` в `panel.log`. Чужие прокси и другие порты не трогаются. При необходимости можно запустить вручную:

```sh
/opt/etc/hrenvpn-xray/keendns-sync.sh
```

Проверить настройку: `GET /rci/show/ip/http/proxy/hvp` (должно быть `"upstream": "192.168.1.1:8095"`).

Публикация через KeenDNS открывает панель из интернета по HTTPS. Вход по-прежнему требует логин и пароль Keenetic (NDMS), действует ограничение попыток входа; используйте надёжный пароль и закрывайте публикацию, если удалённый доступ не нужен.

### Нативное подключение Proxy0 (Xray)

Начиная с версии `1.0.2` установщик сам настраивает нативное подключение Keenetic `Proxy0`. В версиях `1.0.2–1.1.0` график панели показывал скорость **`Xray / Proxy0`**. Начиная с версии `1.2.0` график берёт точные счётчики Xray StatsService по VLESS-outbound’ам активного сервера или Auto (`Xray / туннель`): это работает и в XKeen Redirect, когда отобранный маршрутизацией TCP-трафик идёт в Xray через порт `1181` и не проходит через `Proxy0`. Начиная с версии `1.3.0` это применяется только на Xray `26.12.22+`: в более старых ядрах (например, `26.2.6` на домашнем Netcraze Ultra) счётчик `downlink` обновляется только после закрытия соединения, поэтому график автоматически переключается на живые счётчики WAN-интерфейса (`WAN / ppp0` или `WAN / eth3`), а при их недоступности — на `Proxy0`. При первичном создании `Proxy0` получает приоритет ниже провайдера и по умолчанию не перехватывает default route; начиная с версии `1.4.3` любой существующий приоритет `Proxy0` сохраняется, поэтому Xray можно сделать основным в «Приоритетах подключений» Keenetic — `proxy0-setup.sh` не сбросит его в резерв.

Архитектура:

- Xray слушает локальный SOCKS5 `127.0.0.1:1182` (inbound `socks-in` в `03_inbounds.json`);
- в NDMS создаётся интерфейс `Proxy0`, который передаёт маршрутизируемый через него трафик в этот SOCKS5; при первичном создании его приоритет `ip global` выбирается ниже приоритета WAN-провайдера (ручной приоритет сохраняется):

```text
interface Proxy0
    description Xray
    security-level public
    ip global 699
    proxy protocol socks5
    proxy upstream 127.0.0.1 1182
    up
```

(в примере приоритет провайдера `700`; для нового `Proxy0` без `ip global` `proxy0-setup.sh` вычисляет `приоритет провайдера − 1`. Если у существующего `Proxy0` уже задан любой положительный приоритет — ниже провайдера, как `65501` при `65517`, или выше, когда Xray выбран основным, — он сохраняется.)

Начиная с версии `1.4.2` `proxy0-setup.sh` проверяет, что в NDMS есть политика с описанием `XKeen` (без назначенных клиентов и разрешений на интерфейсы). XKeen в режиме Redirect ищет политику с description `xkeen` (без учёта регистра) и ограничивает правило `nat PREROUTING` совпадением `connmark` этой политики. Без неё XKeen перенаправляет в Xray весь TCP из LAN (включая ТВ-приставку); с политикой обычный LAN/TV-трафик идёт напрямую через провайдера, а домены, направленные в Keenetic dns-proxy на `Proxy0` или `Wireguard*`, — через выбранный профиль. Если политика отсутствует, `proxy0-setup.sh` создаёт свободную `PolicyN` с description `XKeen`, сохраняет исходный список политик в `backups/xkeen-policies.pre-policy.json`, сохраняет конфигурацию и перезапускает XKeen.

Что делает `proxy0-setup.sh` (запускается `install.sh` и cron каждую минуту):

1. Если интерфейса `Proxy0` ещё нет, проверяет наличие NDMS-компонента `proxy` в `/rci/show/version`. Когда компонента нет, скрипт один раз ставит его в очередь (`components install proxy`) и запускает `components commit` — роутер перезагружается. После загрузки cron (или повторный запуск `install.sh`) продолжает настройку. При неудаче попытка повторяется не чаще раза в 6 часов, поэтому цикл перезагрузок исключён.
2. Определяет WAN-интерфейс NDMS и соответствующий ему Linux netdev (например, `GigabitEthernet1` / `eth3`), сохраняет его в `/opt/etc/hrenvpn-xray/proxy0.uplink` и читает приоритет провайдера (`ip global`, например `700` или `65517`). Для нового `Proxy0` без `ip global` выбирается `приоритет провайдера − 1`; любой существующий положительный приоритет `Proxy0` сохраняется, включая приоритет выше провайдера (Xray основным). Приоритет провайдера скрипт не меняет.
3. До включения `Proxy0` добавляет статические host-маршруты через WAN для KeenDNS/NDNS cloud peers (`31.135.14.238`, `178.250.154.58`, `95.213.212.50`, `185.162.93.70`, `87.228.71.67`, `5.35.2.42`, а также актуальных `target-remote` из `/rci/show/ndns`) и endpoints всех интерфейсов `Wireguard*`. Это сохраняет доступ к KeenDNS и управляющим VPN-туннелям при любом выборе маршрута через `Proxy0` (политика/резерв).
4. Проверяет и при необходимости обновляет `.uplink_iface` в `state.json`: значение сравнивается с фактическим WAN netdev и заменяется, даже если старый интерфейс существует (например, `eth4` вместо `eth3`; с версии `1.4.4`). Уже сформированные outbounds в `04_outbounds.json` принудительно привязываются к этому WAN netdev, чтобы собственные соединения Xray не зацикливались через `Proxy0` и не уходили в неверный интерфейс (с резервной копией `backups/04_outbounds.pre-proxy0.json`, проверкой `xray run -test` и перезапуском XKeen при изменении).
5. Добавляет в `/opt/etc/xkeen/ip_exclude.lst` публичные адреса WireGuard-интерфейсов и их туннельные `/24` (например, `11.8.1.7/32`, `11.8.1.0/24`) и перезапускает XKeen, если список изменился (начиная с версии `1.0.3`). Без этого XKeen Redirect перехватывает входящие подключения к роутеру по публичному адресу WireGuard (`11.8.1.7`) в цепочке `nat xkeen` и управляющий доступ через туннель пропадает. В современных XKeen с `/opt/etc/init.d/S24xray` файл `ip_exclude.lst` сам по себе не читается, поэтому `proxy0-setup.sh` (с версии `1.0.8`) идемпотентно патчит `get_exclude_ip4` в `S24xray` через helper `/opt/etc/xkeen/hx-exclude-print.sh` (резервная копия — `backups/xkeen-init.pre-user-excludes`), проверяет синтаксис и перезапускает XKeen.
6. Проверяет наличие политики NDMS с описанием `XKeen`; если её нет, создаёт свободную `PolicyN` с description `XKeen` без клиентов и разрешений, сохраняет исходный список политик в `backups/xkeen-policies.pre-policy.json`, сохраняет конфигурацию и перезапускает XKeen, чтобы тот ограничил Redirect совпадением `connmark` (начиная с версии `1.4.2`). Это не позволяет XKeen заворачивать весь LAN/TV TCP в Xray.
7. Создаёт и идемпотентно настраивает `Proxy0` только при необходимости, включает его и сохраняет конфигурацию (`system configuration save`). Если `Proxy0` link-up, но IPv4-слой остался `disabled` (известная ошибка NDMS 5.2), скрипт перезапускает интерфейс с удалением зависшего `172.20.12.1/32` с туннельного netdev. После настройки скрипт проверяет только готовность `Proxy0` (`state: up` и IPv4-слой `running`); выбор основного подключения остаётся за приоритетами Keenetic.

Проверить состояние:

```sh
ndmc -c "show interface Proxy0"
ndmc -c "show interface Proxy0 stat"
ndmc -c "show running-config" | grep -A8 '^interface Proxy0'
cat /opt/etc/hrenvpn-xray/proxy0.uplink
grep -v '^#' /opt/etc/xkeen/ip_exclude.lst
tail -n 50 /opt/var/log/hrenvpn-xray/panel.log
```

Ожидаемо: `Proxy0` — `state: up`, `link: up`, `address: 172.20.12.1`; `defaultgw` и `priority` зависят от выбранных приоритетов: при первичной настройке `Proxy0` получает приоритет ниже провайдера и `defaultgw: false`, а если Xray выбран основным — `defaultgw: true`; в `panel.log` есть записи `proxy0 setup: ...`, а `GET /cgi-bin/api.sh/traffic` возвращает `"source":"proxy0"`, `"iface":"Proxy0"` и подпись `Xray / Proxy0`. Если API всё ещё показывает `Uplink / eth3`, проверьте, что установлена версия не ниже `1.0.4` (в CGI `/bin/ndmc` должен запускаться через `hx_ndmc` без `LD_LIBRARY_PATH`). Если `Proxy0` стал `defaultgw: true` нежелательно, понизьте его приоритет в веб-интерфейсе Keenetic («Приоритеты подключений») или в CLI (`interface Proxy0 ip global <меньше приоритета провайдера>`); скрипт сохраняет выбранный приоритет.

Если нужно пересоздать/проверить настройку вручную (компонент `proxy` уже установлен):

```sh
/opt/etc/hrenvpn-xray/proxy0-setup.sh
```

Для отключения `Proxy0` вручную используйте в CLI Keenetic:

```text
interface Proxy0 down
system configuration save
```

### Основные параметры `lib.sh`

- `HX_NDM_AUTH_URL` — адрес NDMS `/auth` (по умолчанию `http://<LAN_IP>/auth`).
- `HX_XRAY_CFG`, `HX_OUTBOUNDS`, `HX_AUTO_CFG` — пути конфигурации Xray.
- `HX_XKEEN_INIT` — путь к init-скрипту XKeen (`/opt/etc/init.d/S24xray` или `/opt/etc/init.d/S99xkeen`, определяется автоматически).
- `HX_DEVICE_MODEL`, `HX_DEVICE_OS` — заголовки, отправляемые при запросе подписки (`X-Device-Model`, `X-Device-OS`); при необходимости укажите модель своего роутера.

### Автообновление подписок

В карточке «Автообновление» на вкладке «Серверы»:

- включите переключатель «Автообновление»;
- выберите интервал: 1, 3, 6, 12 или 24 часа;
- при включении cron сразу выполнит первое обновление, далее — по расписанию;
- статус, время следующего запуска и ошибки отображаются в карточке и в `GET /servers` (поле `sub_auto`).

Настройки хранятся в `state.json` в объекте `.sub_auto`:

```json
{"enabled": true, "interval": 21600, "last_status": "ok"}
```

При ошибке обновления статус становится `error` или `partial`, а прежние серверы и пинги в кэше сохраняются.

### Автовыбор сервера

В карточке «Автовыбор» на вкладке «Серверы» включите автовыбор и при необходимости отметьте исключённые серверы. При включении запускается внеочередной тест скорости; далее автовыбор работает не чаще раза в 3 часа. Watchdog может запустить внеочередной failover-тест, если активное соединение перестало отвечать.

### Обновление панели

Вкладка **«Управление» → карточка «Обновление панели»**:

- **Версия** — текущая версия из `/opt/etc/hrenvpn-xray/VERSION` (также показывается в футере);
- **«Проверить обновления»** — запрашивает `VERSION` из ветки `main` репозитория `Crasheer/HRENAVIGATOR` и сравнивает с установленной; если версии отличаются, кнопка «Обновить панель» становится активной;
- **«Обновить панель»** — скачивает архив `main`, распаковывает во временный каталог и запускает штатный `install.sh`; панель перезапускается автоматически, `state.json`, `panel.conf` и `backups/` сохраняются;
- **«Автообновление»** + интервал (1 / 3 / 6 / 12 / 24 часа, по умолчанию 6 часов) — cron-worker `update.sh auto` каждые 10 минут проверяет, наступил ли срок, сверяет `VERSION` с GitHub и при наличии новой версии устанавливает её.

Настройки и результат хранятся в `state.json` в объекте `.app_update`:

```json
{
  "enabled": false,
  "interval": 21600,
  "remote_version": "1.0.0",
  "available": false,
  "last_check": 0,
  "last_run": 0,
  "last_status": "",
  "last_error": "",
  "last_from": "",
  "last_to": "",
  "last_trigger": ""
}
```

Во время обновления используется lock `/tmp/hrenvpn-xray/app-update.lock`; если обновление уже выполняется, API возвращает `409 Conflict`. Для выпуска новой версии достаточно изменить `VERSION` в корне репозитория и опубликовать изменения в `main`.

## API

Базовый URL: `http://<LAN_IP>:8095/cgi-bin/api.sh/`.

Ответы — JSON. Ошибки: `{"ok":false,"error":"..."}`. Для всех `POST` нужны сессионная cookie и заголовок `X-HX: 1`; тело запроса — JSON-объект.

| Метод | Маршрут | Назначение |
|---|---|---|
| GET | `session` | Проверка сессии: `{authed, user}` |
| POST | `login` | Вход: `{"login":"...","password":"..."}` → cookie `hx_session` |
| POST | `logout` | Выход |
| GET | `status` | Статус Xray/XKeen, версия панели, активный сервер, система, uplink |
| GET | `traffic` | Счётчики и скорость активного соединения |
| GET | `update` | Статус самообновления панели: версии, `available`, настройки, ход выполнения |
| POST | `update/check` | Проверить обновления на GitHub (`{}`); при занятом lock — `409` |
| POST | `update/run` | Запустить установку обновления в фоне (`{}`); при занятом lock — `409` |
| POST | `update/auto` | Настройки автообновления панели: `{"enabled":true}`, `{"interval":21600}` |
| GET | `xray-update` | Статус обновления Xray: локальная/целевая/последняя версия, источник, ход выполнения |
| POST | `xray-update/check` | Проверить доступное обновление Xray (`{}`); при занятом lock — `409` |
| POST | `xray-update/run` | Запустить обновление Xray в фоне (`{}`); при занятом lock — `409` |
| GET | `servers` | Подписки, серверы, авто-профили, `auto_select`, `sub_auto` |
| POST | `ping` | TCP-пинг `{}` или `{"id":"..."}` |
| POST | `uplink` | Выбор uplink-интерфейса: `{"iface":"auto"}` или имя интерфейса |
| POST | `subscriptions/add` | Добавить подписку: `{"name":"...","url":"https://..."}` |
| POST | `subscriptions/refresh` | Обновить все `{}` или одну `{"id":"..."}` подписку; при занятом lock — `409` |
| POST | `subscriptions/auto` | Настройки автообновления: `{"enabled":true}`, `{"interval":21600}` |
| POST | `subscriptions/delete` | Удалить подписку: `{"id":"..."}` |
| POST | `apply` | Применить сервер: `{"id":"..."}` |
| POST | `auto` | Управление автовыбором: `op: "mode"`, `"pick"`, `"exclude"`, `"run"` |
| POST | `xkeen` | Управление XKeen: `{"action":"start|stop|restart"}` |
| POST | `probe` | Проверка соединения через сервер `{"id":"..."}` или активный |
| POST | `speedtest` | Тест скорости сервера: `{"id":"..."}` |
| GET | `logs?lines=200` | Логи Xray и панели (10–400 строк) |

Авторизация: маршруты `session`, `login` доступны без сессии; остальные требуют действующую cookie `hx_session`. После входа можно проверить API:

```sh
# Сохраните cookie после входа
curl -sS -c /tmp/hx-cookies.txt -H "X-HX: 1" -H "Content-Type: application/json" \
  -d '{"login":"admin","password":"<пароль>"}' \
  "http://<LAN_IP>:8095/cgi-bin/api.sh/login"

curl -sS -b /tmp/hx-cookies.txt "http://<LAN_IP>:8095/cgi-bin/api.sh/status"
```

## Данные, резервные копии и логи

| Путь | Назначение |
|---|---|
| `/opt/etc/hrenvpn-xray/state.json` | Состояние панели (`600`), подписки, серверы, настройки, статусы обновлений |
| `/opt/etc/hrenvpn-xray/VERSION` | Текущая установленная версия панели |
| `/opt/etc/hrenvpn-xray/xray-version` | Кэш версии Xray core для выбора источника графика (метрики Xray или WAN) |
| `/opt/etc/hrenvpn-xray/backups/` | Копии `04_outbounds.json`, `07_hx_auto.json`, `xkeen-policies.pre-policy.json`, код-бэкапы установки (`700`) |
| `/opt/etc/xray/configs/08_hx_metrics.json` | Метрики Xray StatsService (`127.0.0.1:10086`) для графика скорости туннеля |
| `/opt/etc/hrenvpn-xray/panel.conf` | LAN-адрес, порт, заголовок |
| `/opt/etc/hrenvpn-xray/lighttpd.conf.in` | Шаблон конфигурации lighttpd |
| `/opt/etc/hrenvpn-xray/lighttpd.conf` | Сгенерированная конфигурация lighttpd |
| `/opt/etc/hrenvpn-xray/update.sh` | Фоновый worker самообновления панели |
| `/opt/etc/hrenvpn-xray/update-xray.sh` | Фоновый worker обновления Xray core (проверка, загрузка, проверка конфигурации, откат) |
| `/opt/etc/hrenvpn-xray/backups/xray-*` | Резервные копии бинарника и `04_outbounds.json` перед обновлением Xray (на Giga при нехватке места — в `/tmp/hrenvpn-xray/backups/`) |
| `/opt/etc/hrenvpn-xray/proxy0-setup.sh` | Автосоздание/настройка подключения `Proxy0` (Xray), служебной политики `XKeen`, bypass-маршрутов и привязки outbounds к WAN |
| `/opt/etc/hrenvpn-xray/proxy0.uplink` | Сохранённый WAN-uplink для `Proxy0`: `<NDMS-интерфейс> <netdev>` (`600`) |
| `/opt/etc/hrenvpn-xray/proxy0.ready` | Маркер успешной первичной настройки `Proxy0` (`600`) |
| `/opt/etc/hrenvpn-xray/keendns-sync.sh` | Автоисправление KeenDNS upstream на LAN-адрес панели |
| `/opt/etc/init.d/S99hrenvpn-xray` | Управление экземпляром панели |
| `/opt/var/log/hrenvpn-xray/panel.log` | Журнал действий и фоновых задач |
| `/opt/var/log/hrenvpn-xray/lighttpd-error.log` | Ошибки lighttpd |
| `/opt/var/log/xray/error.log` | Лог Xray |
| `/tmp/hrenvpn-xray/` | Сессии, блокировки, временные файлы |

**Не коммитьте** `state.json`, `router_hwid`, `backups/`, `*.token`, `*.key`, логи и файлы с реальными ссылками подписок. Они уже перечислены в `.gitignore`.

## Безопасность

- Панель не хранит логин и пароль Keenetic. Пароль передаётся в PHP только через stdin для проверки через NDMS `/auth` и не попадает в логи, argv или файлы.
- Сессии хранятся в `/tmp/hrenvpn-xray/sessions` с правами `600`; cookie `hx_session` — `HttpOnly`, `SameSite=Strict`, `Max-Age=604800`; сессия привязана к IP.
- После 3 неудачных попыток входа с одного IP за 10 минут панель отвечает `429` — это ниже порога блокировки Keenetic (5 попыток / 15 минут).
- Панель слушает только LAN-адрес и не предназначена для публикации в интернет. Не пробрасывайте порт `8095` на WAN и не ставьте перед панелью обратный прокси без собственной защиты.
- `state.json` содержит токены подписок и полные конфигурации авто-профилей — ограничьте доступ к роутеру и бэкапам.
- CSP запрещает внешние скрипты, стили и фреймы; все ассеты отдаются локально.
- Самообновление скачивает код только по HTTPS из закреплённого репозитория `Crasheer/HRENAVIGATOR` (ветка `main`); URL источника не задаётся из UI или API. Перед установкой проверяется, что архив содержит `install.sh`, `VERSION` и файлы панели; установка идёт штатным `install.sh` с резервными копиями и проверкой синтаксиса.
- Обновление панели выполняется от `root` (как и установка): ставьте обновления только из доверенного репозитория и ограничивайте доступ к роутеру.

## Ограничения и заметки

- Панель рассчитана на XKeen в режиме Redirect с привязкой к политике `XKeen` (description), которую создаёт `proxy0-setup.sh`: обычный LAN/TV TCP идёт напрямую через провайдера, а выбранные в Keenetic dns-proxy домены — через `Proxy0` или WireGuard. UDP остаётся вне Xray. Панель не меняет `03_inbounds.json` (кроме добавления локального SOCKS `127.0.0.1:1182`) и не меняет пользовательские доменные группы/маршруты.
- Для авто-профилей используется JSON из ответа подписки Happ/INCY; если провайдер не отдаёт поддерживаемый JSON с `routing.balancers` и VLESS-outbounds, авто-профили не создаются, обычные VLESS-серверы продолжают работать.
- Проверка `probe` и тест скорости создают временный экземпляр Xray с локальным SOCKS и генерируют трафик через выбранный сервер.
- Watchdog проверяет доступность через локальный SOCKS `127.0.0.1:1182`; если в вашей конфигурации XKeen нет такого inbound, добавьте его или измените `HX_HEALTH_SOCKS_PORT` / логику health-check.
- Пинг в списке серверов — TCP connect-time до `host:port`, он не гарантирует доступность VLESS-параметров; для реальной проверки используйте `probe`.
- При смене LAN-адреса или порта веб-интерфейса Keenetic проверьте `HX_NDM_AUTH_URL` в `lib.sh`.
- Проверка и автообновление панели требуют доступа с роутера к GitHub. При недоступности GitHub обновление не устанавливается; статус ошибки виден в карточке «Обновление панели» и в `panel.log`.
- Бинарник Xray-core в `light/` распространяется под MPL-2.0 (см. `light/xray/LICENSE`); остальной код панели — без лицензии, как есть.

## Удаление и откат

```sh
# Остановить панель
/opt/etc/init.d/S99hrenvpn-xray stop
rm -f /opt/etc/init.d/S99hrenvpn-xray

# Вернуть штатный outbounds и удалить авто-конфиг (до удаления каталога панели)
cp /opt/etc/hrenvpn-xray/backups/04_outbounds.pre-install.json /opt/etc/xray/configs/04_outbounds.json
rm -f /opt/etc/xray/configs/07_hx_auto.json
rm -f /opt/etc/xray/configs/08_hx_metrics.json

# Если install.sh добавлял SOCKS 127.0.0.1:1182 для watchdog — вернуть исходный 03_inbounds.json
if [ -f /opt/etc/hrenvpn-xray/backups/03_inbounds.pre-health-socks.json ]; then
    cp /opt/etc/hrenvpn-xray/backups/03_inbounds.pre-health-socks.json /opt/etc/xray/configs/03_inbounds.json
fi

/opt/sbin/xray run -test -confdir /opt/etc/xray/configs
/opt/etc/init.d/S24xray restart 2>/dev/null || /opt/etc/init.d/S99xkeen restart

# Удалить файлы панели
rm -rf /opt/etc/hrenvpn-xray /opt/var/log/hrenvpn-xray /tmp/hrenvpn-xray

# Убрать cron-строки панели из /opt/var/spool/cron/crontabs/root
# (ip-sync.sh, auto-select.sh, watchdog.sh, sub-refresh.sh, keendns-sync.sh,
#  proxy0-setup.sh, update.sh) и перезапустить cron:
# /opt/etc/init.d/S05crond restart
```

Копия штатного `04_outbounds.pre-install.json` хранится в `backups/04_outbounds.pre-install.json` и дублируется в `backups/install-*/` при обновлениях. Сохраните её до удаления `/opt/etc/hrenvpn-xray`, если планируете вернуться к исходной конфигурации Xray.

## Диагностика

```sh
# Статус панели и Xray
/opt/etc/init.d/S99hrenvpn-xray status
cat /opt/etc/hrenvpn-xray/VERSION
pidof xray
netstat -tuln | grep -E ':8095|:1181'

# Проверка конфигурации Xray
/opt/sbin/xray run -test -confdir /opt/etc/xray/configs

# Счётчики графика: Xray metrics (точные по туннелю) и Proxy0
curl -s http://127.0.0.1:10086/debug/vars | jq '.stats.outbound'
ndmc -c "show interface Proxy0"
ndmc -c "show interface Proxy0 stat"
cat /opt/etc/hrenvpn-xray/proxy0.uplink 2>/dev/null

# Логи панели и фоновых задач
tail -n 100 /opt/var/log/hrenvpn-xray/panel.log
tail -n 50 /opt/var/log/hrenvpn-xray/lighttpd-error.log

# Cron
crontab -l 2>/dev/null || cat /opt/var/spool/cron/crontabs/root
```

Типичные проблемы:

- **`401` при входе** — неверный логин/пароль Keenetic или недоступен NDMS `/auth`; проверьте `http://<LAN_IP>/auth` и `HX_NDM_AUTH_URL`.
- **Панель не открывается** — проверьте `S99hrenvpn-xray status`, `lighttpd-error.log`, что `HX_LISTEN_IP` совпадает с LAN-адресом роутера, а порт не занят.
- **`502` при входе** — PHP не смог обратиться к NDMS или отсутствует расширение `sodium`/`curl`.
- **`502 Bad Gateway` при открытии через KeenDNS** — upstream `ip http proxy` указывает на `127.0.0.1:8095`, а панель слушает LAN-адрес (`192.168.1.1:8095`). С версии `1.0.1` это исправляет `keendns-sync.sh` (запускается установщиком и cron каждую минуту). Вручную: `/opt/etc/hrenvpn-xray/keendns-sync.sh`, либо `ip http proxy <имя> upstream http 192.168.1.1 8095` и `system configuration save`.
- **Обновление подписки зависло / `409`** — уже выполняется другое обновление; lock автоматически считается устаревшим через 900 секунд.
- **Автообновление подписок не запускается** — проверьте строку `sub-refresh.sh` в crontab, `enabled` в `.sub_auto` и `panel.log`.
- **Не удалось проверить обновления панели (`502`)** — нет доступа к `raw.githubusercontent.com` с роутера; проверьте DNS/маршрут и повторите.
- **`curl: not found`, `opkg update` или загрузка с GitHub зависает** — на некоторых роутерах IPv6 есть в DNS, но не работает (запросы уходят на недоступный IPv6-адрес). Используйте `curl -4` / `wget -4` (например, `wget -4 -qO- https://raw.githubusercontent.com/Crasheer/HRENAVIGATOR/main/install.sh | sh`). Начиная с версии `1.4.5` `install.sh`, `install-xray.sh` и фоновые загрузчики панели принудительно используют IPv4 для GitHub, а `install.sh` передаёт `wget -4` в `opkg`.
- **Обновление панели зависло / `409`** — уже выполняется другой worker; lock `/tmp/hrenvpn-xray/app-update.lock` устаревает через 900 секунд, после этого обновление можно повторить.
- **`curl: undefined symbol: curl_multi_get_offt` после `opkg install`** — в Entware обновился только `curl`, а `libcurl` остался старым. Выполните `opkg update && opkg upgrade libcurl` (при необходимости `opkg install --force-reinstall libcurl libnghttp2 curl ca-bundle`) и проверьте `LD_BIND_NOW=1 curl -V`.
- **`Тест скорости не удался: ... curl: (22) The requested URL returned error: 429`** — Cloudflare временно ограничил частоту запросов с выходного IP сервера. В версии `1.1.0+` тест автоматически переключается на резервные источники (`httpbin.org`, `speedtest.selectel.ru`); если ошибка осталась, повторите тест позже или обновите панель до `1.1.0`.
- **`failed to build outbound handler for protocol vless` / `settings.vnext has been removed`** — установлена панель старше `1.0.9` с Xray-core 26.12.22. Обновите панель до `1.0.9` или новее: VLESS outbound’ы переведены на плоский формат `settings.address` / `settings.port` / `settings.id` (актуально для `mipsel`, включая Keenetic Giga, и для `aarch64`).
- **`xkeen: not found` или отсутствует `/opt/etc/init.d/S99xkeen`** — установщик XKeen мог не скачать/распаковать архив. Скачайте `xkeen.tar` вручную в `/tmp`, распакуйте в `/opt/sbin` (`tar -xvf /tmp/xkeen.tar -C /opt/sbin --overwrite`) и запустите `/opt/sbin/xkeen -i`. В современных версиях XKeen init-скрипт называется `/opt/etc/init.d/S24xray`, а не `S99xkeen` — панель с версии `1.0.6` поддерживает оба.
- **Автообновление панели не запускается** — проверьте строку `update.sh auto` в crontab, `enabled` в `.app_update` и записи `app-update` в `panel.log`.
- **График показывает `WAN / eth3` или `WAN / ppp0` вместо `Xray / туннель`** — это штатный fallback: либо Xray core старее `26.12.22` (его счётчик downlink не обновляется во время соединения), либо не установлен `08_hx_metrics.json`, либо порт `10086` занят. На Xray `26.12.22+` проверьте `curl -s http://127.0.0.1:10086/debug/vars` и `/opt/etc/hrenvpn-xray/xray-version`; при необходимости переустановите панель (`install.sh`). На старых ядрах Xray график по WAN-счётчикам показывает реальную скорость, но включает и прямой/UDP-трафик роутера.
- **График показывает `Xray / Proxy0` и нулевую скорость** — установлена версия старше `1.2.0`; обновите панель до `1.3.0`.
- **`unsupported interface type: "Proxy"` при создании `Proxy0`** — в прошивке не установлен NDMS-компонент `proxy`. Установите его через `ndmc -c "components install proxy"` и `ndmc -c "components commit"` (роутер перезагрузится) либо дождитесь, пока это сделает `proxy0-setup.sh`.
- **ТВ/устройства из LAN перестали открывать локальные сайты или весь трафик идёт через Xray** — проверьте, что в NDMS есть политика с описанием `XKeen` (`ndmc -c "show ip policy"`), а в `nat PREROUTING` правило `-j xkeen` содержит `-m connmark --mark <mark>`; без такой политики XKeen Redirect заворачивает весь LAN TCP. Запустите `/opt/etc/hrenvpn-xray/proxy0-setup.sh` (создаст политику и перезапустит XKeen) или создайте политику вручную и перезапустите XKeen.
- **Xray работает, но активное соединение не отвечает и все серверы не проходят тест** — проверьте, что `sockopt.interface` в `/opt/etc/xray/configs/04_outbounds.json` и `.uplink_iface` в `state.json` совпадают с реальным WAN netdev из `/opt/etc/hrenvpn-xray/proxy0.uplink` (например, `GigabitEthernet1 eth3`, а не `eth4`). В версиях до `1.4.4` скрипт мог оставить устаревший, но существующий интерфейс; обновите панель до `1.4.4+` и запустите `/opt/etc/hrenvpn-xray/proxy0-setup.sh` — он исправит state/outbounds и перезапустит XKeen.
- **После включения `Proxy0` пропал KeenDNS / управляющий WireGuard** — проверьте, что добавлены bypass-маршруты через WAN для NDNS cloud peers и endpoints `Wireguard*` (`ndmc -c "show running-config" | grep -E '^ip route|endpoint'`), а outbounds Xray привязаны к существующему WAN netdev (`sockopt.interface`). Если пропал доступ именно по IP WireGuard-интерфейса (например, `11.8.1.7`), проверьте `/opt/etc/xkeen/ip_exclude.lst`: публичный адрес туннеля и его подсеть должны быть в списке исключений XKeen; `proxy0-setup.sh` добавляет их сам и перезапускает XKeen.
- **Xray (`Proxy0`) не становится основным или сам переключается в резерв** — в версиях до `1.4.3` `proxy0-setup.sh` принудительно возвращал `Proxy0` приоритет ниже провайдера. Обновите панель до `1.4.3+` и выберите Xray основным в веб-интерфейсе Keenetic («Приоритеты подключений»); скрипт сохраняет любой существующий приоритет `Proxy0` и сам назначает приоритет ниже провайдера только при первичном создании. Если нужно вернуть провайдера основным, понизьте приоритет `Proxy0` там же или в CLI (`interface Proxy0 ip global <меньше приоритета провайдера>`) и выполните `system configuration save`.
- **`Proxy0` есть, но IPv4-слой `disabled` (NDMS 5.2)** — запустите `/opt/etc/hrenvpn-xray/proxy0-setup.sh` (сам выполнит down/up с удалением `172.20.12.1/32` с туннельного netdev) или повторите вручную: `interface Proxy0 down`, `ip addr del 172.20.12.1/32 dev <tunnel-netdev>`, `interface Proxy0 up`.

## Структура репозитория

```text
HRENAVIGATOR/
├── install.sh
├── install-xray.sh
├── README.md
├── VERSION
├── .gitignore
├── light/
│   ├── XRAY_VERSION
│   ├── opt/sbin/xray
│   ├── opt/etc/init.d/S99xkeen
│   ├── opt/etc/xray/configs/01_log.json … 06_policy.json
│   ├── opt/etc/xkeen/*.lst
│   └── xray/{LICENSE,README.md}
├── light-arm64/
│   ├── XRAY_VERSION
│   ├── opt/sbin/xray
│   ├── opt/etc/init.d/S99xkeen
│   ├── opt/etc/xray/configs/01_log.json … 06_policy.json
│   ├── opt/etc/xkeen/*.lst
│   └── xray/{LICENSE,README.md}
└── router/opt/etc/
    ├── init.d/S99hrenvpn-xray
    └── hrenvpn-xray/
        ├── lib.sh
        ├── ops.sh
        ├── auto-select.sh
        ├── watchdog.sh
        ├── ip-sync.sh
        ├── sub-refresh.sh
        ├── update.sh
        ├── update-xray.sh
        ├── keendns-sync.sh
        ├── proxy0-setup.sh
        ├── xray-metrics.json
        ├── ndm_auth.php
        ├── vless_parse.awk
        ├── panel.conf
        ├── lighttpd.conf.in
        ├── cgi-bin/api.sh
        └── www/
            ├── index.html
            ├── app.js
            └── style.css
```
