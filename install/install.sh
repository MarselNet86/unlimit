#!/usr/bin/env bash
# Установка cdn: туннель через CDN на своём сервере (Debian или Ubuntu, systemd, amd64 или arm64).
#
#   bash install.sh                 установить или обновить; при первой установке спросит адрес CDN
#                                   и настройки, затем выдаст QR-код и ссылку, одну на все устройства
#   bash install.sh --reconfigure   спросить адрес и настройки заново (ключи и ссылка сохраняются)
#   bash install.sh --uninstall     удалить сервер (настройки и ключи остаются в /etc/cdn)
#
# Вместо ответов можно передать переменные окружения: CDN_HOST (адрес CDN), CDN_PORT (порт, на котором
# сервер ждёт CDN, по умолчанию 443), CDN_ADDRESS и любые настройки XHTTP: XMUX_MAX_CONCURRENCY=8-16,
# XMUX_MAX_CONNECTIONS=0 и так далее, полный список в таблице TUNABLES файла agent/cdn.
# Команда cdn берётся из клона репозитория или из релиза (для приватного нужен GITHUB_TOKEN).
# Xray скачивается с GitHub или берётся из файла: CDN_XRAY_ZIP=/путь/Xray-linux-64.zip
set -euo pipefail
export LC_ALL=C.UTF-8
# после su без дефиса в Debian в PATH нет /usr/sbin, и dpkg не работает
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

REPO=${CDN_REPO:-MarselNet86/unlimit}
RELEASE=${CDN_RELEASE:-latest}
XRAY_VERSION=v26.12.22
SHA256_amd64=70d9c5eaee8950b117c1a00ee118ae1e65d3bfd4217c7447a4b37b0cb9d7d34e
SHA256_arm64=8285bb6947cd549abdee391ec022860bdf1230a410b4fc57bd2ecbedbe9c4bd6

PREFIX=/opt/cdn
BIN=/usr/local/bin/cdn
UNITS=/etc/systemd/system
NGINX_MASK=$UNITS/nginx.service
MASK_OURS=$PREFIX/.nginx-masked
# после bash <(curl ...) файла на диске нет, и SELF пуст
SELF=""
[ ! -f "${BASH_SOURCE[0]:-}" ] || SELF=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")

# вывод до того, как появится agent/cdn: у него те же функции
PAD='  '
say() { printf '%s%s\n' "$PAD" "$*"; }
bad() { say "✗ $*" >&2; }
die() { bad "$*"; exit 1; }

# again ДО ПОСЛЕ: как запустить установку ещё раз, только то, что сработает у этого человека
again() {
	if [ -n "$SELF" ]; then
		printf '%sbash %q%s' "${1:+$1 }" "$SELF" "${2:+ $2}"
	elif [ -n "$1" ]; then
		printf 'та же команда установки, в начале допишите %s' "$1"
	else
		printf 'та же команда установки%s' "${2:+, в конце допишите $2}"
	fi
}

# nginx_is СОСТОЯНИЕ...: пакет nginx сейчас в одном из этих состояний dpkg
nginx_is() { [[ " $* " == *" $(dpkg-query -W -f '${db:Status-Status}' nginx 2>/dev/null || echo not-installed) "* ]]; }

# на время установки программ служба nginx из пакета закрыта. Метка говорит, что закрыли её мы:
# если установку оборвало на середине, следующий запуск или удаление её откроет
unmask_nginx() {
	[ -e "$MASK_OURS" ] || return 0
	# пакет распакован, но не настроен: настраиваем, пока служба закрыта, иначе она запустится потом сама
	nginx_is installed not-installed config-files ||
		DEBIAN_FRONTEND=noninteractive dpkg --force-confold --configure -a >/dev/null 2>&1 </dev/null 9<&- || true
	rm -f "$NGINX_MASK" "$MASK_OURS"
	systemctl daemon-reload
}

WORK="" STARTED=""
on_exit() {
	local code=$?
	set +e # уборка идёт до конца, даже если что-то в ней не вышло
	trap - EXIT
	trap '' INT TERM HUP # обрыв SSH присылает сигнал дважды, второй не должен прервать уборку
	[ -z "$WORK" ] || rm -rf "$WORK"
	unmask_nginx
	rmdir "$PREFIX" 2>/dev/null || true
	if declare -F cleanup >/dev/null; then cleanup; fi
	if [ "$code" != 0 ] && [ -n "$STARTED" ]; then
		printf '  │\n  └ Сервер уже работает. Ссылка: cdn link, проверка: cdn check\n\n' >&2
	elif [ "$code" != 0 ]; then
		printf '  │\n  └ Установка не завершена. Запустить ещё раз: %s\n\n' "$(again "" "${1:-}")" >&2
	fi
	exit "$code"
}

# --- 1. программы ----------------------------------------------------------------

check_system() {
	[ -d /run/systemd/system ] || die "Нужен сервер с systemd, в контейнере без него cdn не работает"
	command -v apt-get >/dev/null || die "Нужен Debian или Ubuntu: на этой системе нет apt"
	case "$(uname -m)" in
		x86_64 | amd64) ARCH=amd64 ZIP=Xray-linux-64.zip SHA=$SHA256_amd64 ;;
		aarch64 | arm64) ARCH=arm64 ZIP=Xray-linux-arm64-v8a.zip SHA=$SHA256_arm64 ;;
		*) die "Процессор $(uname -m) не подходит, нужен amd64 или arm64" ;;
	esac
	local free
	free=$(df -Pm /usr | awk 'NR == 2 { print $4 }')
	[ "${free:-0}" -ge 300 ] || die "На диске свободно $free МБ, нужно хотя бы 300. Освободите место: apt-get clean"
}

# check_port ПОРТ: свободен или занят нашим же nginx. Чужую программу называем, но не трогаем
check_port() {
	local line pid name unit stop other=8443
	command -v ss >/dev/null || return 0
	line=$(ss -Hltnp "sport = :$1" | head -n 1)
	[ -n "$line" ] || return 0
	pid=$(sed -n 's/.*pid=\([0-9]*\).*/\1/p' <<<"$line")
	unit=$(sed -n 's|.*/\([^/]*\.service\).*|\1|p' "/proc/${pid:-0}/cgroup" 2>/dev/null | head -n 1) || true
	[ "$unit" != cdn-web.service ] || return 0
	name=$(sed -n 's/.*users:(("\([^"]*\)".*/\1/p' <<<"$line")
	[ "$1" != 8443 ] || other=9443
	bad "Порт $1 занят: ${name:-другая программа}${unit:+, служба $unit}"
	case "$unit" in
		docker.service) stop="docker ps покажет контейнер, docker stop ИМЯ его остановит" ;;
		ssh*) stop="" ;; # без SSH на сервер не попасть
		'') stop=${pid:+kill $pid} ;;
		*) stop="systemctl disable --now $unit" ;;
	esac
	[ "$pid" != 1 ] || stop=""
	if [ -n "$stop" ]; then
		say "Если она не нужна, остановите её: $stop" >&2
		say "Если нужна, выберите для cdn другой порт, например $other:" >&2
	else
		say "Выберите для cdn другой порт, например $other:" >&2
	fi
	say "  $(again "CDN_PORT=$other")" >&2
	say "и укажите его в панели CDN: источник https://<IP этого сервера>:$other" >&2
	exit 1
}

# apt ДЕЙСТВИЕ ...: ждёт, пока система закончит свои обновления: на свежем сервере они идут сразу после старта
apt() {
	local i
	for i in {1..120}; do
		if DEBIAN_FRONTEND=noninteractive NEEDRESTART_SUSPEND=1 \
			apt-get -y -q --no-remove -o DPkg::Lock::Timeout=10 "$@" >"$WORK/apt.log" 2>&1 </dev/null 9<&-; then
			return 0
		fi
		grep -q 'Could not get lock\|Unable to lock\|Unable to acquire' "$WORK/apt.log" || return 1
		[ "$i" != 1 ] || say "Жду, пока система закончит свои обновления..."
		sleep 5
	done
	return 1
}

install_packages() {
	local need=() had_nginx=1 links c
	for c in curl openssl unzip; do command -v "$c" >/dev/null || need+=("$c"); done
	[ -e /etc/ssl/certs/ca-certificates.crt ] || need+=(ca-certificates)
	nginx_is installed || { had_nginx=0; need+=(nginx); }
	[ -e /usr/lib/nginx/modules/ngx_http_lua_module.so ] || need+=(libnginx-mod-http-lua)
	command -v qrencode >/dev/null || need+=(qrencode)
	[ "${#need[@]}" -gt 0 ] || { unmask_nginx; return 0; }

	say "Ставлю программы, обычно это минута: ${need[*]}"
	links=$(ls /etc/nginx/modules-enabled 2>/dev/null) || true
	if [ "$had_nginx" = 0 ] && [ ! -e "$NGINX_MASK" ]; then
		# пакет nginx сразу запускает свою службу и занимает порт 80, а нам нужен только сам nginx
		: >"$MASK_OURS"
		ln -s /dev/null "$NGINX_MASK"
	fi
	if ! apt install "${need[@]}"; then
		# пустые списки пакетов или прерванная установка в прошлый раз
		dpkg --configure -a >/dev/null 2>&1 </dev/null 9<&- || true
		apt update || true
		apt --fix-broken install || true # после обрыва apt не ставит ничего, пока не доставит начатое
		if ! apt install "${need[@]}"; then
			# без QR-кода жить можно, без остального нет
			mapfile -t need < <(printf '%s\n' "${need[@]}" | grep -vx qrencode)
			if [ "${#need[@]}" -gt 0 ] && ! apt install "${need[@]}"; then
				bad "Не удалось поставить программы: ${need[*]}"
				tail -n 4 "$WORK/apt.log" | while IFS= read -r c; do say "  ${c:0:160}"; done >&2
				if grep -q nginx-abi "$WORK/apt.log"; then
					say "На сервере стоит nginx не из этой системы, например с nginx.org. Модуль, который нужен cdn," >&2
					say "к нему не подходит. Поставьте cdn на другой сервер или замените nginx на системный." >&2
					exit 1
				fi
				say "Проверьте вручную: apt-get update && apt-get install ${need[*]}" >&2
				exit 1
			fi
		fi
	fi
	if [ -e "$MASK_OURS" ]; then
		unmask_nginx
	elif [ "$had_nginx" = 1 ]; then
		# модуль нужен только нашему nginx: в настройках прежнего всё остаётся как было
		for c in 10-mod-http-ndk.conf 50-mod-http-lua.conf; do
			grep -qxF "$c" <<<"$links" || rm -f "/etc/nginx/modules-enabled/$c"
		done
	fi
}

# скачивание не висит молча: зависшее соединение обрывается через полминуты
NET=(--retry 3 --connect-timeout 15 --speed-limit 1000 --speed-time 30)

# fetch ИМЯ ФАЙЛ: файл из релиза репозитория
fetch() {
	local name=$1 out=$2 api url
	if [ -n "${GITHUB_TOKEN:-}" ]; then
		api="https://api.github.com/repos/$REPO/releases/tags/$RELEASE"
		[ "$RELEASE" != latest ] || api="https://api.github.com/repos/$REPO/releases/latest"
		# ключ идёт через -K: аргументы процесса видны всем на сервере
		url=$(curl -fsL "${NET[@]}" -K <(printf 'header = "Authorization: Bearer %s"\n' "$GITHUB_TOKEN") "$api" |
			tr ',' '\n' | awk -v n="$name" '
				/"url": *"[^"]*\/releases\/assets\/[0-9]+"/ { u = $0; sub(/^.*"url": *"/, "", u); sub(/".*/, "", u) }
				/"name": *"/ { v = $0; sub(/^.*"name": *"/, "", v); sub(/".*/, "", v); if (v == n && u != "" && !found) { print u; found = 1 } }') || true
		[ -n "$url" ] && curl -fsL "${NET[@]}" -H "Accept: application/octet-stream" -o "$out" \
			-K <(printf 'header = "Authorization: Bearer %s"\n' "$GITHUB_TOKEN") "$url" && return 0
	else
		url="https://github.com/$REPO/releases/download/$RELEASE/$name"
		[ "$RELEASE" != latest ] || url="https://github.com/$REPO/releases/latest/download/$name"
		curl -fsL "${NET[@]}" -o "$out" "$url" && return 0
	fi
	bad "Не удалось скачать файл $name из релиза $RELEASE репозитория $REPO"
	say "Проверьте, открывается ли GitHub с этого сервера: curl -I https://github.com" >&2
	say "Если репозиторий закрытый, нужен ключ с доступом к нему: GITHUB_TOKEN" >&2
	exit 1
}

install_agent() {
	local src=${SELF%/*}/../agent/cdn
	if [ -n "$SELF" ] && [ -r "$src" ]; then cp "$src" "$WORK/cdn"; else fetch cdn "$WORK/cdn"; fi
	bash -n "$WORK/cdn" || die "Скрипт cdn скачался не целиком, запустите установку ещё раз"
	install -m 755 "$WORK/cdn" "$BIN.new"
	mv -f "$BIN.new" "$BIN"
	# таблица настроек, проверка значений и вывод у установки и команды cdn общие
	# shellcheck disable=SC1090,SC1091
	. "$BIN"
	PAD='  │   '
}

install_xray() {
	local zip=${CDN_XRAY_ZIP:-} url="https://github.com/XTLS/Xray-core/releases/download/$XRAY_VERSION/$ZIP" have
	have=$("$XRAY" version 2>/dev/null) || true
	if [ -z "$zip" ] && [[ $have == "Xray ${XRAY_VERSION#v} "* ]]; then
		XRAY_FROM="уже установлен"
		return
	fi
	if [ -n "$zip" ]; then
		[ -r "$zip" ] || die "Нет файла $zip"
	else
		zip=$WORK/xray.zip
		say "Скачиваю Xray ${XRAY_VERSION#v}..."
		if ! curl -fsSL "${NET[@]}" --retry-all-errors -o "$zip" "$url"; then
			bad "Не удалось скачать Xray с GitHub"
			say "Запустите установку ещё раз. Если GitHub с сервера не открывается, скачайте файл" >&2
			say "  $url" >&2
			say "на другом компьютере, положите его на сервер в /root и запустите:" >&2
			say "  $(again "CDN_XRAY_ZIP=/root/$ZIP")" >&2
			exit 1
		fi
	fi
	[ "$(sha256sum <"$zip")" = "$SHA  -" ] ||
		die "Контрольная сумма $ZIP не совпала: файл повреждён или это не Xray $XRAY_VERSION для $ARCH"
	unzip -qo "$zip" xray -d "$WORK" || die "Не удалось распаковать $ZIP"
	have=$("$WORK/xray" version 2>&1) || die "Xray не запускается на этом сервере: ${have%%$'\n'*}"
	install -m 755 "$WORK/xray" "$XRAY.new"
	mv -f "$XRAY.new" "$XRAY"
	XRAY_FROM="контрольная сумма совпала"
}

# --- 2 и 3. адрес и настройки ----------------------------------------------------

# GIVEN: что передано через окружение, на это уже ответили
read_env() {
	local r name
	GIVEN=()
	for name in CDN_HOST CDN_ADDRESS CDN_PORT; do [ -z "${!name:-}" ] || GIVEN+=("$name=${!name}"); done
	for r in "${TUNABLES[@]}"; do
		row "$r"
		[ -z "${!T_VAR:-}" ] || GIVEN+=("$T_VAR=${!T_VAR}")
	done
}

apply_env() {
	local r
	for r in "${GIVEN[@]}"; do assign "${r%%=*}" "${r#*=}" || die "Переменная ${r%%=*}. $WHY"; done
	settle_limits "${GIVEN[@]%%=*}" || die "$WHY"
}
given() { [[ " ${GIVEN[*]%%=*} " == *" $1 "* ]]; }

ask_host() {
	say "В панели CDN у ресурса должно быть указано:"
	say "  источник:     $(origin_url)"
	say "  кэширование:  выключено"
	if ! given CDN_HOST; then
		have_tty || die "Не указан адрес CDN. Без терминала: $(again "CDN_HOST=top123.mwscdn.ru")"
		say "Скопируйте оттуда адрес ресурса, например top123.mwscdn.ru"
		until input "Адрес${CDN_HOST:+ [$CDN_HOST]}: " && assign CDN_HOST "${REPLY:-$CDN_HOST}"; do
			bad "$WHY"
		done
	fi
	ok "Адрес CDN: $CDN_HOST"
}

ask_settings() {
	local r changed=""
	if have_tty; then
		say "Значения подобраны замерами. Enter оставляет то, что в скобках."
		ask_tunables "${GIVEN[@]%%=*}"
	fi
	for r in "${TUNABLES[@]}"; do
		row "$r"
		[ "${!T_VAR}" = "$T_DEF" ] || changed+=" $T_NAME=${!T_VAR}"
	done
	ok "Настройки:${changed:- по умолчанию}"
}

# --- 4. запуск -------------------------------------------------------------------

make_cert() {
	local name
	[ ! -s "$CONF_DIR/tls/cert.pem" ] || [ ! -s "$CONF_DIR/tls/key.pem" ] || return 0
	# CDN принимает самоподписанный сертификат. Имя случайное: по нему нельзя узнать, что здесь стоит
	name=$(rnd 5 | tr 0-9a-f g-v).net
	mkdir -p "$CONF_DIR/tls"
	(umask 077 && openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 -subj "/CN=$name" \
		-addext "subjectAltName=DNS:$name" -keyout "$WORK/key.pem" -out "$WORK/cert.pem" 2>/dev/null) ||
		die "openssl не создал сертификат"
	install -m 600 "$WORK/key.pem" "$WORK/cert.pem" "$CONF_DIR/tls/"
}

# страница для посторонних: стандартная страница nginx, таких миллионы. Свою можно положить вместо неё
make_site() {
	# свою страницу прошлое удаление сохранило в /etc/cdn
	[ ! -d "$CONF_DIR/site" ] || [ -e "$SITE" ] || mv "$CONF_DIR/site" "$SITE"
	[ ! -e "$SITE" ] || return 0
	mkdir -p "$SITE"
	install -m 644 /usr/share/nginx/html/index.html "$SITE/index.html" 2>/dev/null ||
		printf '<!DOCTYPE html>\n<title>Welcome</title>\n<h1>It works!</h1>\n' >"$SITE/index.html"
}

# свойства служб, общие для Xray и nginx
hardening() {
	cat <<'EOF'
Restart=always
RestartSec=5
LimitNOFILE=65535
OOMScoreAdjust=500
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
LockPersonality=yes
SystemCallArchitectures=native
EOF
}

install_units() {
	local mem web
	# Xray отдаём до 60% памяти, но не больше 4 ГБ, nginx до 35% и 2 ГБ. Много больших отправок на медленные
	# серверы могут занять её всю, тогда systemd перезапустит службу, а сам сервер останется жив
	mem=$(awk '/^MemTotal/ { m = int($2 / 1024 * 0.6); print (m > 4096 ? 4096 : m) }' /proc/meminfo)
	web=$(awk '/^MemTotal/ { m = int($2 / 1024 * 0.35); print (m > 2048 ? 2048 : m) }' /proc/meminfo)
	put "$UNITS/cdn.service" 644 "[Unit]
Description=cdn: Xray
Wants=network-online.target cdn-web.service
After=network-online.target
StartLimitIntervalSec=0

[Service]
ExecStart=$BIN run
RuntimeDirectory=cdn
RuntimeDirectoryMode=0711
Environment=GOGC=50 GOMEMLIMIT=$((mem * 3 / 4))MiB
MemoryMax=${mem}M
TimeoutStopSec=10
CapabilityBoundingSet=
$(hardening)

[Install]
WantedBy=multi-user.target" || die "Не удалось записать $UNITS/cdn.service"
	put "$UNITS/cdn-web.service" 644 "[Unit]
Description=cdn: nginx
PartOf=cdn.service
After=cdn.service
StartLimitIntervalSec=0

[Service]
ExecStart=$BIN web
ExecReload=/bin/kill -HUP \$MAINPID
RuntimeDirectory=cdn-web
RuntimeDirectoryMode=0755
StateDirectory=cdn
ReadWritePaths=-/var/log/nginx
MemoryMax=${web}M
OOMPolicy=continue
TimeoutStopSec=5
CapabilityBoundingSet=CAP_NET_BIND_SERVICE CAP_SETUID CAP_SETGID CAP_CHOWN CAP_DAC_OVERRIDE
$(hardening)" || die "Не удалось записать $UNITS/cdn-web.service"
	systemctl daemon-reload
	systemctl enable cdn >/dev/null 2>&1 || die "systemd не принял службу cdn: systemctl status cdn"
}

# наше правило ufw узнаём по комментарию: чужие не трогаем
drop_firewall() {
	local rule
	grep -qs 'comment=63646e' /etc/ufw/user.rules || return 0 # cdn в записи ufw
	while read -r rule; do
		[ "$rule" = "${1:-}" ] || ufw delete allow "$rule" >/dev/null 2>&1 || true
	done < <(ufw show added 2>/dev/null | sed -n "s/^ufw allow \([0-9]*\/tcp\) comment 'cdn'$/\1/p")
}
open_firewall() {
	drop_firewall "$CDN_PORT/tcp"
	grep -qs '^ENABLED=yes' /etc/ufw/ufw.conf || return 0
	ufw show added 2>/dev/null | grep -E "^ufw allow $CDN_PORT(/tcp)?( |$)" >/dev/null && return 0
	if ufw allow "$CDN_PORT/tcp" comment cdn >/dev/null 2>&1; then
		ok "Порт $CDN_PORT открыт в ufw"
	else
		warn "Не удалось открыть порт в ufw, сделайте это сами: ufw allow $CDN_PORT/tcp"
	fi
}

check_all() {
	until run_checks; do
		if ! have_tty; then
			warn "Проверка не прошла. Новый ресурс CDN начинает работать через 15 минут и позже."
			say "Проверить ещё раз: cdn check"
			return 0
		fi
		gap
		say "Новый ресурс CDN начинает работать через 15 минут и позже."
		input "Enter: проверить ещё раз, n: продолжить без проверки: "
		case "${REPLY,,}" in
			n | no | н | нет)
				say "Ссылка заработает, когда CDN начнёт отвечать. Проверить: cdn check"
				return 0
				;;
		esac
	done
}

uninstall() {
	top "unlimit · удаление"
	systemctl disable --now cdn cdn-web >/dev/null 2>&1 || true
	rm -f "$UNITS/cdn.service" "$UNITS/cdn-web.service" "$BIN"
	systemctl daemon-reload
	systemctl reset-failed cdn cdn-web >/dev/null 2>&1 || true
	drop_firewall
	unmask_nginx
	if [ -d /etc/cdn ] && [ -d "$PREFIX/site" ] && ! diff -rq "$PREFIX/site" /usr/share/nginx/html >/dev/null 2>&1; then
		rm -rf /etc/cdn/site
		mv "$PREFIX/site" /etc/cdn/site
		say "Ваша страница сохранена в /etc/cdn/site"
	fi
	rm -rf /var/lib/cdn "$PREFIX" /run/cdn-check.*
	say "✓ Сервер и службы удалены"
	[ ! -d /etc/cdn ] || say "Настройки и ключи остались в /etc/cdn. Удалить и их: rm -rf /etc/cdn"
	say "Программы nginx, curl, unzip, qrencode не тронуты."
	printf '  │\n  └ Готово\n\n'
}
top() { printf '\n  ┌ %s\n  │\n' "$1"; PAD='  │   '; }

usage() {
	cat <<'EOF'
Установка cdn, от имени root:
  install.sh                 установить или обновить
  install.sh --reconfigure   спросить адрес CDN и настройки заново, ссылка сохранится
  install.sh --uninstall     удалить (настройки и ключи останутся в /etc/cdn)
EOF
}

main() {
	local mode=${1:-} fresh=1 steps=4 n=0
	case "$mode" in
		'' | --reconfigure | --uninstall) ;;
		*) usage; exit 2 ;;
	esac
	[ "$(id -u)" = 0 ] || die "Нужны права root: выполните sudo -i и повторите команду установки"
	# замок на папку, а не на файл: после него ничего не остаётся. Программам он не передаётся (9<&-):
	# если установку убили, доживающий apt не должен мешать следующей
	exec 9<"$UNITS"
	# последняя команда убитой установки живёт ещё несколько секунд, её дожидаемся
	flock -w 10 9 || die "Установка или удаление cdn уже идёт, например в прошлом окне SSH. Подождите минуту и повторите"
	if [ "$mode" = --uninstall ]; then
		uninstall
		return
	fi
	umask 022 # со строгим umask у root nginx не прочитал бы страницу
	step() { n=$((n + 1)); [ "$n" = 1 ] || printf '  │\n'; printf '  ├ %s/%s %s\n' "$n" "$steps" "$1"; }

	[ ! -e /etc/cdn/cdn.env ] || [ "$mode" = --reconfigure ] || { fresh=0; steps=2; }
	if [ "$fresh" = 1 ]; then top "unlimit · установка"; else top "unlimit · обновление"; fi
	# shellcheck disable=SC2064
	trap "on_exit $mode" EXIT
	trap 'echo; exit 130' INT
	trap 'exit 143' TERM HUP

	step "Программы"
	check_system
	# порт проверяем до установки программ. Прежний порт берём из настроек
	local port=${CDN_PORT:-}
	[ -n "$port" ] || port=$(sed -n "s/^CDN_PORT='\([0-9]*\)'$/\1/p" /etc/cdn/cdn.env 2>/dev/null) || true
	[[ $port =~ ^[0-9]{0,5}$ ]] || die "CDN_PORT: нужно число от 1 до 65535"
	check_port "${port:-443}"
	rm -rf "$PREFIX"/.new.*
	mkdir -p "$PREFIX"
	WORK=$(mktemp -d "$PREFIX/.new.XXXXXX")
	install_packages
	install_agent
	install_xray
	ok "nginx $(/usr/sbin/nginx -v 2>&1 | sed 's|.*/\([0-9.]*\).*|\1|'), Xray ${XRAY_VERSION#v}: $XRAY_FROM"

	read_env
	if [ -e "$CONF" ]; then load_conf; else new_conf; fi
	local old_host=$CDN_HOST old_sub
	old_sub=$(cksum 2>/dev/null <"$SUB_DIR/config.json") || true
	apply_env
	if [ "$fresh" = 1 ]; then
		step "Адрес CDN"
		ask_host
		step "Настройки XHTTP"
		ask_settings
		[ -n "${CDN_UUID:-}" ] || new_secrets || die "Xray не создал ключи"
	elif [ "${#GIVEN[@]}" -gt 0 ]; then
		ok "Настройки взяты из переменных окружения: ${GIVEN[*]}"
	else
		ok "Настройки и ссылка прежние"
	fi

	step "Запуск и проверка"
	mkdir -p "$CONF_DIR"
	chmod 700 "$CONF_DIR"
	make_cert
	make_site
	write_conf
	install_units
	open_firewall
	sync 9<&- # чтобы установка пережила внезапное отключение питания
	restart_server
	STARTED=1
	exec 9<&- # дальше только проверка: забытое окно с вопросом не должно мешать новой установке
	check_all
	if [ -n "$old_sub" ] && [ "$old_sub" != "$(cksum <"$SUB_DIR/config.json")" ]; then
		if [ "$CDN_HOST" = "$old_host" ]; then
			ok "Подписка изменилась: обновите её в приложении, ссылка прежняя"
		else
			ok "Адрес сменился, и ссылка тоже: добавьте в приложение новую"
		fi
	fi

	printf '  │\n  ├ Команды\n'
	commands
	printf '  │\n  ├ Подключение\n'
	how_to_connect
	bottom "Готово. Ссылка одна на все ваши устройства, не публикуйте её."
	show_link
}

# запуск файлом или через bash <(curl ...); при source только объявляет функции
if [ -z "${BASH_SOURCE[0]:-}" ] || [ "${BASH_SOURCE[0]}" = "$0" ]; then
	main "$@"
fi
