#!/usr/bin/env bash
# Проверка cdn от установки до удаления за имитацией края CDN (fake-edge.sh).
# Запускать под root в одноразовой свежей системе: ставит и удаляет пакеты, меняет сеть.
#
#   e2e.sh [сценарий ...]   выполнить сценарии по очереди, без имени main
#   e2e.sh --list           список сценариев
#
# Несколько сценариев подряд разделяет уборка, но чище запускать каждый в новой системе,
# как это делает run-vm.sh. Код выхода 0, только если прошли все проверки.
#
# Переменные: CDN_TEST_FILES (папка с официальными архивами Xray, чтобы не скачивать),
# CDN_TEST_DIR (рабочая папка, /var/lib/cdn-test).
# Секреты установки не печатаются: в выводе упавших проверок они заменены.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(dirname "$HERE")
# shellcheck source=tests/fake-edge.sh
. "$HERE/fake-edge.sh"

SCENARIOS="main:установка, туннель, пробы, сбои, настройки, обновление, удаление
edge:правила имитации края, продукт не нужен
port443:сервер на обычном порту 443, край снаружи
busy443:порт 443 занят другой программой
nginx80:до установки уже работает nginx с сайтом на 80
ufw:включён файрвол ufw
noipv6:в системе нет IPv6
ram512:512 МБ памяти: всё работает, после перегрузки сервер поднимается сам
slow:получатели медленнее телефона, память на 1 ГБ (долгий)
overload:отправки забирают всю отведённую им память, 1 ГБ (долгий)
idle:отправка по соединениям, которые несколько минут простояли (долгий)
capacity:замер: сколько выдерживает одна большая отправка (долгий)
dpkglock:при запуске dpkg занят обновлением системы
emptylists:пустые списки пакетов
interactive:установка с вопросами, после адреса только Enter
wronghost:сначала несколько неверных адресов, потом верный
release:установка одной командой из README, файлы скачиваются с имитации GitHub
cdndown:во время установки CDN ещё не работает
aborted:установка несколько раз оборвалась на середине, потом запущена снова
strict:у root строгий umask 077 и почти пустое окружение
limits:крайние значения настроек, которые принимает cdn set (долгий)
reboot:перезагрузка сервера, запускается из run-vm.sh"

ENV_FILE=/etc/cdn/cdn.env
PORT=8443
PUB=11.22.33.44      # «сайт в интернете»: своё сетевое пространство этой же системы
OWN=11.22.33.55      # ещё один внешний адрес самого сервера
OWN6=2a00:1234::55
TPORT=18080
SPORT=18081          # получатель, который читает медленно
MARK=cdn-test-marker
CORE_NEW=v26.12.22
CORE_OLD=v26.11.9    # такие ядра ещё стоят в телефонах
SETTINGS="scMaxEachPostBytes scMinPostsIntervalMs scMaxBufferedPosts xPaddingBytes xmux.maxConcurrency
xmux.maxConnections xmux.cMaxReuseTimes xmux.hMaxRequestTimes xmux.hMaxReusableSecs xmux.hKeepAlivePeriod"

PASSED=0 FAILED=0 SKIPPED=0
FAILS=()

# --- вывод и секреты --------------------------------------------------------------

section() { printf '\n%s\n' "$*"; }
note() { printf '  · %s\n' "$*"; }
skip() { SKIPPED=$((SKIPPED + 1)); printf '  - %s: пропущено, %s\n' "$1" "$2"; }

# secrets_learn: всё секретное из настроек и ссылки, чтобы не печатать и искать утечки
secrets_learn() {
	(
		umask 077
		{
			cat "$T/secrets" 2>/dev/null
			sed -nE '/^(CDN_[A-Z_]*(HOST|ADDRESS|PORT)|SC_[A-Z_]+|XMUX_[A-Z_]+|X_PADDING_BYTES)=/d
				s/^[A-Z0-9_]+=["'\'']?([^"'\'']*)["'\'']?$/\1/p' "$ENV_FILE" 2>/dev/null
			cdn link 2>/dev/null | grep -E '^https://' | head -1 | cut -d/ -f4- | tr '/' '\n'
		} | sed 's|^/||; s|/$||' | awk 'length >= 5 && !/^(true|false)$/ && !seen[$0]++' >"$T/secrets.new"
		mv "$T/secrets.new" "$T/secrets"
	)
}

redact() {
	touch "$T/secrets"
	tr -d '\0' | awk 'FILENAME != "-" { s[++n] = $0; next }
		{ for (i = 1; i <= n; i++) while ((p = index($0, s[i])) > 0)
			$0 = substr($0, 1, p - 1) "‹секрет›" substr($0, p + length(s[i])); print }' "$T/secrets" - |
		sed -E 's/\?[^][:space:]"?]{8,}/?…/g
			s|vless://[^[:space:]]+|vless://‹секрет›|g
			s/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/‹uuid›/g
			s|(https://[A-Za-z0-9.-]+)/[A-Za-z0-9_-]{6,}/[A-Za-z0-9_-]+|\1/‹секрет›|g'
}

# leaks ФАЙЛ: успех, если в файле есть хоть один секрет длиной от 8 символов
leaks() {
	awk 'length >= 8' "$T/secrets" >"$T/secrets.long"
	[ -s "$T/secrets.long" ] || { echo "секреты установки неизвестны, искать нечего"; return 0; }
	grep -a -F -f "$T/secrets.long" "$1" | head -5
	return "${PIPESTATUS[0]}"
}

passed() { PASSED=$((PASSED + 1)); printf '  ✓ %s\n' "$1"; }
failed() { # failed "что проверялось" [файл с подробностями]
	FAILED=$((FAILED + 1))
	FAILS+=("$SCENARIO: $1")
	printf '  ✗ %s\n' "$1"
	[ -s "${2:-}" ] && tail -n 25 "$2" | redact | cut -c1-300 | sed 's/^/      /'
	return 0
}

# check "что проверяется" команда аргументы
check() {
	local name=$1
	shift
	if "$@" >"$T/out" 2>&1; then passed "$name"; else failed "$name" "$T/out"; return 1; fi
}

not() { ! "$@"; }

wait_for() { # wait_for СЕКУНД команда
	local end=$((SECONDS + $1))
	shift
	until "$@" >"$T/wait.out" 2>&1; do
		[ "$SECONDS" -lt "$end" ] || { cat "$T/wait.out"; echo "не дождались"; return 1; }
		sleep 1
	done
}

# --- «интернет» за туннелем ---------------------------------------------------------

LOCAL_ADDRS="10.254.0.1 172.16.254.1 192.168.254.1 100.64.254.1"

has_ipv6() { [ -e /proc/net/if_inet6 ] && [ "$(cat /proc/sys/net/ipv6/conf/all/disable_ipv6 2>/dev/null)" = 0 ]; }

# Сайт запущен дважды: в пространстве cdn-inet, как чужой сервер в интернете, и на самом сервере, чтобы
# было что закрывать от клиентов туннеля
NS_INET=cdn-inet
inet() { ip netns exec "$NS_INET" "$@"; }
main_dev() { ip -o route show default | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }'; }

target_up() {
	local d=$T/target i=$T/inet a n
	target_down
	mkdir -p "$d/files" "$d/up" "$d/tmp" "$i/tmp"
	ln -sfn "$d/files" "$i/files" && ln -sfn "$d/up" "$i/up"
	for n in 1 5 20 40; do
		[ -s "$d/files/f$n" ] || head -c "${n}000000" /dev/urandom >"$d/files/f$n"
	done
	[ -s "$d/files/small" ] || head -c 20000 /dev/urandom >"$d/files/small"
	chown -R www-data: "$d/up"

	ip netns add "$NS_INET" && ip -n "$NS_INET" link set lo up || return 1
	veth cdnt-inet - 10.203.2.1 cdnt-site "$NS_INET" 10.203.2.2
	ip -n "$NS_INET" addr add "$PUB/32" dev lo && ip -n "$NS_INET" route add default via 10.203.2.1 &&
		ip route replace "$PUB/32" via 10.203.2.2 || return 1

	# адреса самого сервера: внешний на его интерфейсе, внутренние как у соседних сетей и облака
	ip addr add "$OWN/32" dev "$(main_dev)" 2>/dev/null
	for a in $LOCAL_ADDRS; do ip addr add "$a/32" dev lo scope host 2>/dev/null; done
	# в облаке по этому адресу отвечает настоящая служба метаданных, её не подменяем
	if ! curl -s -o /dev/null -m 3 http://169.254.169.254/; then
		ip addr add 169.254.169.254/32 dev lo scope host 2>/dev/null
	fi
	if has_ipv6; then
		ip addr add fd00:254::1/128 dev lo 2>/dev/null
		ip addr add "$OWN6/128" dev "$(main_dev)" nodad 2>/dev/null
	fi

	target_conf "$d" 127.0.0.1 >"$d/nginx.conf"
	target_conf "$i" "$PUB" >"$i/nginx.conf"
	own_nginx "$d" || return 1
	inet bash -c "$(declare -f own_nginx); T='$T'; own_nginx '$i'" || return 1
	sink_up
	wait_for 10 curl -sf -m 2 "http://$PUB:$TPORT/marker" && wait_for 10 curl -sf -m 2 "http://127.0.0.1:$TPORT/marker"
}

# sink_up: получатель, который читает с заданной скоростью. PUT /КБ-в-секунду/имя, имя «-» не сохраняется.
# Приёмный буфер маленький, иначе ядро приняло бы мегабайты вместо него
sink_up() {
	# shellcheck disable=SC2016
	inet perl -e '
		use Socket;
		my (undef, $ip, $port, $dir) = @ARGV;
		$SIG{CHLD} = "IGNORE";
		socket(my $l, PF_INET, SOCK_STREAM, 0) or die;
		setsockopt($l, SOL_SOCKET, SO_REUSEADDR, 1);
		setsockopt($l, SOL_SOCKET, SO_RCVBUF, 65536);
		bind($l, sockaddr_in($port, inet_aton($ip))) or die "bind: $!";
		listen($l, 256);
		while (1) {
			accept(my $c, $l) or next;
			next if fork;
			my $h = "";
			while ($h !~ /\r\n\r\n/) { sysread($c, $h, 4096, length $h) or exit }
			my ($rate, $name) = $h =~ m{^PUT /(\d+)/([\w-]+)} or exit;
			my ($len) = $h =~ /content-length: *(\d+)/i;
			my ($data) = $h =~ /\r\n\r\n(.*)/s;
			open(my $f, ">", $name eq "-" ? "/dev/null" : "$dir/$name") or exit;
			print $f $data;
			my $n = length $data;
			while ($n < $len) {
				my $got = sysread($c, $data, $rate * 100) or last;
				print $f $data;
				$n += $got;
				select(undef, undef, undef, $got / $rate / 1000);
			}
			close $f;
			syswrite($c, "HTTP/1.1 201 Created\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") if $n == $len;
			exit;
		}' cdn-test-sink "$PUB" $SPORT "$T/target/up" >"$T/sink.log" 2>&1 &
}

target_conf() { # target_conf КАТАЛОГ АДРЕС-ДЛЯ-UDP
	local d=$1 w waits="" v6=""
	has_ipv6 && v6="listen [::]:$TPORT;"
	for w in 0.3 12 70; do
		waits+="
		location /wait$w/ {
			auth_request /__wait$w;
			alias $d/files/;
			try_files /none /marker;
		}
		location /slow$w/ {
			auth_request /__wait$w;
			dav_methods PUT;
			create_full_put_path on;
			alias $d/up/;
		}
		location = /__wait$w {
			internal;
			proxy_pass http://unix:$d/hold.sock:/;
			proxy_pass_request_body off;
			proxy_set_header Content-Length 1;
			proxy_read_timeout $(awk -v w=$w 'BEGIN { print w * 1000 }')ms;
			error_page 504 =204 /__done;
		}"
	done
	cat <<EOF
load_module $T/root/usr/lib/nginx/modules/ngx_stream_module.so;
user www-data;
worker_processes 1;
worker_rlimit_nofile 8192;
pid $d/nginx.pid;
error_log $d/error.log warn;
events { worker_connections 2048; }
stream {
	server { listen $2:5300 udp; return "$MARK"; }
}
http {
	access_log off;
	client_body_temp_path $d/tmp/body;
	proxy_temp_path $d/tmp/proxy;
	fastcgi_temp_path $d/tmp/fcgi;
	uwsgi_temp_path $d/tmp/uwsgi;
	scgi_temp_path $d/tmp/scgi;
	client_max_body_size 0;
	keepalive_timeout 620s;
	server {
		listen $TPORT backlog=1024;
		$v6
		root $d/files;
		location = /marker { default_type text/plain; return 200 "$MARK\n"; }
		location /up/ { dav_methods PUT; create_full_put_path on; root $d; }
		location = /lag { auth_request /__wait0.3; add_header Cache-Control no-store always; alias $d/files/small; }
		location = /__done { internal; return 204; }
		$waits
	}
	server {
		listen unix:$d/hold.sock;
		client_body_timeout 1h;
		location / { proxy_pass http://127.0.0.1:9; }
	}
}
EOF
}

target_down() {
	local a
	pkill -f cdn-test-sink
	nginx_stop "$T/inet"
	nginx_stop "$T/target"
	rm -f "$T/inet/hold.sock" "$T/target/hold.sock"
	ip netns del "$NS_INET" 2>/dev/null
	ip link del cdnt-inet 2>/dev/null
	for a in $LOCAL_ADDRS 169.254.169.254; do ip addr del "$a/32" dev lo 2>/dev/null; done
	ip addr del fd00:254::1/128 dev lo 2>/dev/null
	ip addr del "$OWN/32" dev "$(main_dev)" 2>/dev/null
	ip addr del "$OWN6/128" dev "$(main_dev)" 2>/dev/null
	return 0
}

# --- Xray: официальные архивы и клиент «телефона» --------------------------------------

xray_sha() {
	case "$1-$(uname -m)" in
		v26.12.22-x86_64) echo 70d9c5eaee8950b117c1a00ee118ae1e65d3bfd4217c7447a4b37b0cb9d7d34e ;;
		v26.12.22-aarch64) echo 8285bb6947cd549abdee391ec022860bdf1230a410b4fc57bd2ecbedbe9c4bd6 ;;
		v26.11.9-x86_64) echo b651f7e1d9966ee2c1b1ee1bf8b52c72771824d3065dce96bbc8bcc19ed95f82 ;;
		v26.11.9-aarch64) echo 64ed6858982a7f5eb85d88b811089063bd4f17561f4c8f44e0f1dc8e6f6430be ;;
	esac
}

xray_zip() { echo "$T/xray-$1.zip"; }

# core_up ВЕРСИЯ: архив из CDN_TEST_FILES или с GitHub, сумма сверяется в обоих случаях
core_up() {
	local v=$1 want f name=Xray-linux-64.zip
	want=$(xray_sha "$v")
	[ -n "$want" ] || { echo "нет контрольной суммы для $v на $(uname -m)"; return 1; }
	[ "$(uname -m)" = aarch64 ] && name=Xray-linux-arm64-v8a.zip
	if ! echo "$want  $(xray_zip "$v")" | sha256sum -c --quiet >/dev/null 2>&1; then
		for f in "${CDN_TEST_FILES:-/nonexistent}"/*.zip; do
			[ -r "$f" ] && [ "$(sha256sum "$f" | cut -d' ' -f1)" = "$want" ] && cp "$f" "$(xray_zip "$v")" && break
		done
		[ -e "$(xray_zip "$v")" ] || curl -fsSL --retry 5 --retry-all-errors -o "$(xray_zip "$v")" \
			"https://github.com/XTLS/Xray-core/releases/download/$v/$name" || return 1
		echo "$want  $(xray_zip "$v")" | sha256sum -c --quiet || return 1
	fi
	[ -x "$T/core-$v/xray" ] || tool unzip -qo "$(xray_zip "$v")" -d "$T/core-$v"
}

CLIENT_PID=""
client_stop() {
	other_stop
	[ -n "$CLIENT_PID" ] && kill "$CLIENT_PID" 2>/dev/null && wait "$CLIENT_PID" 2>/dev/null
	CLIENT_PID=""
}

# client_start ВЕРСИЯ КОНФИГ: Xray «телефона» с локальными портами 10808 (socks) и 10809 (http)
client_start() {
	local core=$T/core-$1
	client_stop
	XRAY_LOCATION_ASSET=$core "$core/xray" run -test -c "$2" >"$T/client.log" 2>&1 || { cat "$T/client.log"; return 1; }
	# Xray позволяет двум процессам слушать один порт: забытый клиент отвечал бы вместо нового
	if phone ss -Hltn 'sport = :10808' | grep .; then echo "прежний клиент ещё работает"; return 1; fi
	# не функцией phone: у функции в фоне PID оболочки, а не Xray
	ip netns exec "$NS_PHONE" env XRAY_LOCATION_ASSET="$core" "$core/xray" run -c "$2" >"$T/client.log" 2>&1 &
	CLIENT_PID=$!
	for _ in $(seq 50); do
		phone ss -Hltn 'sport = :10808' | grep -q . && return 0
		kill -0 "$CLIENT_PID" 2>/dev/null || break
		sleep 0.2
	done
	cat "$T/client.log"
	return 1
}

# адрес подписки секретный: curl получает его из файла, а не из аргументов
sub_get() { # sub_get USER-AGENT ФАЙЛ [файл заголовков] [ссылка]
	(
		umask 077
		printf 'url = "%s"\n' "${4:-$(sub_url)}" >"$T/url"
	)
	phone curl -sS -m 30 -A "$1" -D "${3:-$T/headers}" -o "$2" -K "$T/url" -w '%{http_code}\n'
}

sub_url() { cdn link 2>/dev/null | grep -E '^https://' | head -1; }

# json_client ФАЙЛ: первый конфиг из массива подписки. Порты не меняются: у «телефона» своё
# сетевое пространство. Единственная правка useSystemCA: у Xray встроенный список корневых
# сертификатов, и тестовый сертификат края он без неё не примет
json_client() {
	[ "$(sub_get "Happ/3.8.1" "$T/sub.json")" = 200 ] || { echo "подписка не отдалась"; return 1; }
	(
		umask 077
		awk '{ s = s $0 "\n" } END {
			gsub(/^[ \t\r\n]+|[ \t\r\n]+$/, "", s)
			if (substr(s, 1, 1) != "[" || substr(s, length(s)) != "]") exit 1
			printf "%s", substr(s, 2, length(s) - 2) }' "$T/sub.json" |
			sed -E 's/"tlsSettings"[[:space:]]*:[[:space:]]*\{/&"useSystemCA": true, /' >"$1"
	) || { echo "подписка не похожа на массив JSON"; return 1; }
}

urldecode() { local s=${1//\\/\\\\}; printf '%b' "${s//%/\\x}"; }

# Другой телефон: свой клиент и свои соединения с краем, порты 10818 и 10819.
# other КОМАНДА: выполнить проверку через него
OTHER_PID=""
other_start() { # other_start ВЕРСИЯ: с теми же настройками, что у запущенного start_json
	local core=$T/core-$1
	other_stop
	(umask 077 && sed -E 's/("port": *)1080([89])/\11081\2/' "$T/phone.json" >"$T/other.json")
	ip netns exec "$NS_PHONE" env XRAY_LOCATION_ASSET="$core" "$core/xray" run -c "$T/other.json" >"$T/other.log" 2>&1 &
	OTHER_PID=$!
	wait_for 40 other tunnel_ok && return
	cat "$T/other.log"
	return 1
}
other_stop() {
	[ -n "$OTHER_PID" ] && kill "$OTHER_PID" 2>/dev/null && wait "$OTHER_PID" 2>/dev/null
	OTHER_PID=""
}
other() { local S5=socks5h://127.0.0.1:10818; "$@"; }

# vless_client ССЫЛКА ФАЙЛ: конфиг из ссылки, как его собирает приложение; строгий разбор
vless_client() {
	local link=$1 rest user hostport query pair k v alpn="" a
	local -A q=()
	[[ $link =~ ^vless://[0-9a-f-]{36}@[A-Za-z0-9.-]+:[0-9]+\?[A-Za-z0-9=\&%._~!*\'\(\)-]+(#[A-Za-z0-9%._~!*\'\(\)-]+)?$ ]] ||
		{ echo "в ссылке есть незакодированные символы или нарушен порядок частей"; return 1; }
	rest=${link#vless://}
	rest=${rest%%#*}
	user=${rest%%@*}
	rest=${rest#*@}
	hostport=${rest%%\?*}
	query=${rest#*\?}
	while [ -n "$query" ]; do
		pair=${query%%&*}
		[ "$pair" = "$query" ] && query="" || query=${query#*&}
		k=${pair%%=*} v=${pair#*=}
		[ -n "$v" ] || { echo "пустой параметр $k"; return 1; }
		[ -z "${q[$k]+x}" ] || { echo "параметр $k повторяется"; return 1; }
		q[$k]=$(urldecode "$v")
	done
	for k in encryption type security sni host path mode extra; do
		[ -n "${q[$k]:-}" ] || { echo "нет параметра $k"; return 1; }
	done
	for a in $(tr ',' ' ' <<<"${q[alpn]:-h2,http/1.1}"); do alpn+="${alpn:+, }\"$a\""; done
	LINK_ID=$user LINK_PATH=${q[path]}
	(
		umask 077
		cat >"$2" <<EOF
{
  "log": {"loglevel": "warning"},
  "inbounds": [
    {"listen": "127.0.0.1", "port": 10808, "protocol": "socks", "settings": {"udp": true}},
    {"listen": "127.0.0.1", "port": 10809, "protocol": "http", "settings": {}},
    {"listen": "127.0.0.1", "port": 5300, "protocol": "dokodemo-door",
     "settings": {"address": "$PUB", "port": 5300, "network": "udp"}},
    {"listen": "127.0.0.1", "port": 5301, "protocol": "dokodemo-door",
     "settings": {"address": "127.0.0.1", "port": 5300, "network": "udp"}}
  ],
  "outbounds": [{
    "protocol": "vless",
    "settings": {"address": "${hostport%:*}", "port": ${hostport##*:}, "id": "$user", "encryption": "${q[encryption]}"},
    "streamSettings": {
      "network": "${q[type]}", "security": "${q[security]}",
      "tlsSettings": {"useSystemCA": true, "serverName": "${q[sni]}", "fingerprint": "${q[fp]:-chrome}", "alpn": [$alpn]},
      "xhttpSettings": {"host": "${q[host]}", "path": "${q[path]}", "mode": "${q[mode]}", "extra": ${q[extra]}}
    }
  }]
}
EOF
	)
}

vless_link() { cdn link --vless 2>/dev/null | grep -E '^vless://'; }

# --- передача данных через «телефон» ----------------------------------------------------

S5=socks5h://127.0.0.1:10808
UP_OPTS=()
tcurl() { phone curl -sS --proxy "$S5" "$@"; }

tunnel_ok() { [ "$(tcurl -m "${1:-10}" "http://$PUB:$TPORT/marker")" = "$MARK" ]; }

# первый запрос после запуска клиента может ждать новых соединений, поэтому с повтором
tunnel_up() { wait_for "${1:-30}" tunnel_ok; }

down_ok() { # down_ok МЕГАБАЙТ [секунд]
	local out=${DOWN_OUT:-$T/down.bin}
	rm -f "$out"
	tcurl -m "${2:-180}" -o "$out" -w '%{http_code} %{size_download} байт за %{time_total} с\n' "http://$PUB:$TPORT/f$1" || return 1
	cmp "$out" "$T/target/files/f$1"
}

up_ok() { # up_ok МЕГАБАЙТ [путь на получателе] [секунд]; ключи curl в UP_OPTS
	local name code
	name=up-$1-$RANDOM
	code=$(tcurl -m "${3:-180}" "${UP_OPTS[@]}" -T "$T/target/files/f$1" -H 'Expect:' -o /dev/null \
		-w '%{http_code}' "http://$PUB:$TPORT/${2:-up}/$name") || { echo "отправка оборвалась, ответ $code"; return 1; }
	case "$code" in 201 | 204) ;; *) echo "получатель ответил $code"; return 1 ;; esac
	cmp "$T/target/up/$name" "$T/target/files/f$1" || return 1
	rm -f "$T/target/up/$name"
}

parallel_ok() { # parallel_ok ВСЕГО ОДНОВРЕМЕННО [ключи curl]
	local d=$T/par i codes
	rm -rf "$d"
	mkdir -p "$d"
	for i in $(seq "$1"); do printf 'url = "http://%s/small?%s"\noutput = "%s/%s"\n' "$PUB:$TPORT" "$i" "$d" "$i"; done >"$T/par.conf"
	codes=$(tcurl -m 120 -Z --parallel-immediate --parallel-max "$2" "${@:3}" -K "$T/par.conf" -w '%{http_code}\n' | sort | uniq -c | xargs)
	i=$(find "$d" -type f -exec cmp -s {} "$T/target/files/small" \; -print | wc -l)
	echo "ответы: $codes; совпало файлов $i из $1"
	[ "$i" = "$1" ]
}

# соединение молчит N секунд и затем продолжает работать, как у мессенджера или SSH
idle_ok() {
	# shellcheck disable=SC2016
	phone bash -c '
		target=$1
		exec 3<>/dev/tcp/127.0.0.1/10809 || exit 1
		ask() {
			local line got=""
			printf "GET /marker HTTP/1.1\r\nHost: %s\r\n\r\n" "$target" >&3
			while IFS= read -r -t 15 -u 3 line; do case "$line" in "$2"*) got=1; break ;; esac; done
			[ -n "$got" ] || { echo "нет ответа: $1"; exit 1; }
		}
		printf "CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n" "$1" "$1" >&3
		IFS= read -r -t 15 -u 3 line; case "$line" in *" 200 "*) ;; *) echo "CONNECT: $line"; exit 1 ;; esac
		ask "сразу" "$2"
		sleep "$3"
		ask "после паузы $3 с" "$2"
	' _ "$PUB:$TPORT" "$MARK" "$1"
}

udp_ok() { # udp_ok [порт]: 5300 ведёт к получателю в интернете, 5301 на 127.0.0.1 сервера
	local got
	# read в bash берёт по одному байту и теряет остаток датаграммы, поэтому head
	# shellcheck disable=SC2016
	got=$(phone bash -c 'exec 3<>"/dev/udp/127.0.0.1/$2"
		for _ in 1 2 3; do echo hi >&3; timeout 5 head -c "$1" <&3 && break; done' _ "${#MARK}" "${1:-5300}")
	[ "$got" = "$MARK" ]
}

edge_mark() { EDGE_LINE=$(wc -l <"$EDGE/access.log") EDGE_ERR=$(wc -l <"$EDGE/error.log"); }

# edge_clean: с последней отметки край не отказывал, не обрывал молчащие ответы и не ставил
# запросы в очередь из-за одинаковых адресов. 499 это отмена самим клиентом
edge_clean() {
	tail -n +$((EDGE_LINE + 1)) "$EDGE/access.log" | awk -v prefix="$LINK_PATH/" '
		{ code[$2]++ }
		$2 != 200 && $2 != 499 { bad++ }
		index($4, prefix) == 1 && seen[$4]++ { rep++ }
		index($4, prefix) == 1 && $11 == 1 { again++ }
		$8 > max { max = $8 }
		END { for (c in code) printf "ответов %s: %d; ", c, code[c]
			printf "повторов адреса: %d; край повторил запросов туннеля: %d; запросов в соединении до %d\n", rep, again, max
			exit bad || rep || again }' || return 1
	if tail -n +$((EDGE_ERR + 1)) "$EDGE/error.log" | grep -c 'timed out' | grep -vqx 0; then
		echo "край обрывал ответы: сервер молчал дольше 5 секунд"
		return 1
	fi
}

# --- установка ------------------------------------------------------------------------

INSTALL_LOG=""
WRAP=() # чем обернуть установку
# run_install [ПЕРЕМЕННАЯ=значение ...] [-- ключи]: установка без терминала и без вопросов
run_install() {
	local vars=() zip
	zip=$(xray_zip "$CORE_NEW")
	while [ $# -gt 0 ] && [ "$1" != -- ]; do vars+=("$1"); shift; done
	[ "${1:-}" = -- ] && shift
	INSTALL_LOG=$T/install.log
	# setsid отбирает терминал: скрипт не сможет спросить и через /dev/tty
	env CDN_XRAY_ZIP="$zip" "${vars[@]}" "${WRAP[@]}" setsid -w timeout 900 bash "$REPO/install/install.sh" "$@" </dev/null >"$INSTALL_LOG" 2>&1
}

# fresh_install [переменные]: обычная первая установка; без неё сценарий не имеет смысла
fresh_install() {
	local t=$SECONDS
	if check "Установка без вопросов завершилась успешно" run_install CDN_HOST="$EDGE_NAME" "$@"; then
		note "заняла $((SECONDS - t)) с"
		secrets_learn
		return 0
	fi
	failed "Журнал установки" "$INSTALL_LOG"
	return 1
}

# cdn_check: при отказе видно и то, что ответил край самому серверу
cdn_check() {
	timeout 300 cdn check && return
	curl -sv -m 10 -o /dev/null "https://$EDGE_NAME/" 2>&1 | tail -n 6
	return 1
}

# crash СЛУЖБА: у остановленной MainPID равен 0, а kill -9 0 убил бы сам тест
crash() {
	local pid
	pid=$(prop "$1" MainPID)
	[ "${pid:-0}" -gt 1 ] && kill -9 "$pid" 2>/dev/null
}

prop() { systemctl show -p "$2" --value "$1" 2>/dev/null; }
active() { systemctl is-active --quiet "$1"; }
both_active() {
	active cdn.service && active cdn-web.service && return
	systemctl status --no-pager cdn cdn-web | head -40
	return 1
}

pids_of() { # pids_of ПРОГРАММА: процессы по пути к файлу
	local p
	for p in /proc/[0-9]*; do
		[ "$(readlink "$p/exe" 2>/dev/null)" = "$1" ] && echo "${p#/proc/}"
	done
	return 0
}

# quick: свежая подписка, клиент, немного данных в обе стороны
quick() {
	json_client "$T/phone.json" && client_start "${1:-$CORE_NEW}" "$T/phone.json" && tunnel_up 40 && down_ok 5 && up_ok 1
}

# basic: то, что обязано работать в любой системе
basic() {
	check "Службы cdn и cdn-web работают" wait_for 15 both_active
	check "cdn status: код 0" cdn status
	check "cdn check: код 0" cdn_check
	check "Туннель по конфигу из подписки: 5 МБ вниз, 1 МБ вверх" quick
	client_stop
}

no_distro_nginx() {
	if active nginx.service; then echo "nginx.service работает"; return 1; fi
	case "$(systemctl is-enabled nginx.service 2>/dev/null)" in
		enabled*) echo "nginx.service включён в автозапуск"; return 1 ;;
	esac
	if ss -Hltn 'sport = :80' | grep -q .; then echo "порт 80 слушают"; return 1; fi
}

cfg_hash() { find /etc/cdn/cdn.env /var/lib/cdn/sub -type f -exec sha256sum {} + 2>/dev/null | sort | sha256sum; }
starts() { journalctl -q -u cdn.service --no-pager | grep -c 'Started '; }

# --- сценарий main: части ----------------------------------------------------------------

part_install() {
	section "Установка"
	system_snapshot "$T/before"
	touch "$T/sampling"
	while [ -e "$T/sampling" ]; do
		cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\0' ' '
		echo
		sleep 0.1
	done | awk '!seen[$0]++' >"$T/ps.log" 2>/dev/null &
	fresh_install CDN_PORT=$PORT
	local rc=$?
	rm -f "$T/sampling"
	[ $rc = 0 ] || return 1
	check "Ссылка и QR-код в конце вывода установки" install_ends_with_link
	check "Проверка через CDN во время установки прошла" not grep -qE '^[^А-Яа-я]*[✗!] ' "$INSTALL_LOG"
	check "Службы работают и включены в автозапуск" enabled_and_active
	check "cdn status: код 0" cdn status
	check "cdn check: код 0" cdn_check
	check "nginx из пакета не запущен и не включён, порт 80 свободен" no_distro_nginx
	check "Открыт только порт CDN_PORT, Xray не слушает TCP" only_our_port
	check "Права: настройки и ключи закрыты, секретов не видно постороннему" permissions_ok
}

enabled_and_active() {
	wait_for 15 both_active || return 1
	[ "$(systemctl is-enabled cdn.service)" = enabled ] || { echo "cdn.service не в автозапуске"; return 1; }
}

install_ends_with_link() {
	grep -qE '^https://[^[:space:]]+$' "$INSTALL_LOG" || { echo "нет строки со ссылкой"; return 1; }
	[ "$(grep -cE '[█▀▄]' "$INSTALL_LOG")" -ge 12 ] || { echo "нет QR-кода"; return 1; }
	# после ссылки не больше нескольких строк: она должна остаться на экране
	[ "$(sed -n '/^https:\/\//,$p' "$INSTALL_LOG" | wc -l)" -le 8 ] || { echo "ссылка не в конце"; return 1; }
}

only_our_port() {
	local pid ports
	for pid in $(pids_of /opt/cdn/xray); do
		if ss -Hltnp | grep "pid=$pid,"; then echo "Xray слушает TCP"; return 1; fi
	done
	pid=$(prop cdn-web.service MainPID)
	ports=$(ss -Hltnp | grep "pid=$pid," | awk '{ sub(/.*:/, "", $4); print $4 }' | sort -u | xargs)
	[ "$ports" = "$PORT" ] || { echo "nginx слушает порты: $ports"; return 1; }
}

mode_is() { [ "$(stat -c %a "$2")" = "$1" ] || { echo "$2: права $(stat -c %a "$2"), нужны $1"; return 1; }; }

permissions_ok() {
	local f rc=0
	mode_is 700 /etc/cdn && mode_is 600 "$ENV_FILE" && mode_is 750 /var/lib/cdn/sub || rc=1
	while IFS= read -r f; do mode_is 600 "$f" || rc=1; done < <(grep -rlE 'BEGIN .*PRIVATE KEY' /etc/cdn)
	while IFS= read -r f; do mode_is 640 "$f" || rc=1; done < <(find /var/lib/cdn/sub -type f)
	# что реально прочитает посторонний пользователь
	awk 'length >= 8' "$T/secrets" >"$T/secrets.long"
	[ -s "$T/secrets.long" ] || { echo "секреты установки неизвестны"; return 1; }
	runuser -u nobody -- grep -rlF -f /dev/stdin /etc/cdn /etc/systemd/system /run/cdn /run/cdn-web \
		/opt/cdn /var/lib/cdn /usr/local/bin/cdn /tmp /var/tmp <"$T/secrets.long" >"$T/readable" 2>/dev/null
	if [ -s "$T/readable" ]; then echo "секреты может прочитать любой пользователь:"; cat "$T/readable"; rc=1; fi
	return $rc
}

part_subscription() {
	section "Подписка"
	local ua
	check "cdn link: ссылка на адрес CDN отдельной строкой" link_line_ok
	check "QR-код содержит именно эту ссылку" qr_ok
	for ua in "Happ/3.8.1/ios" "v2rayNG/2.0.4" "INCY/1.4.0"; do
		check "${ua%%/*} получает JSON" sub_is_json "$ua"
	done
	check "Остальные получают base64 со ссылкой vless://" sub_is_base64
	check "Заголовки подписки: имя, период обновления, запрет кэша" sub_headers_ok
	check "cdn link --vless: ровно одна строка" vless_line_ok
}

link_line_ok() { [ "$(cdn link | grep -cE "^https://$EDGE_NAME/[A-Za-z0-9_-]+/[A-Za-z0-9_-]+$")" = 1 ]; }
vless_line_ok() { [ "$(cdn link --vless | grep -c .)" = 1 ] && [ "$(cdn link --vless | grep -c '^vless://')" = 1 ]; }
sub_is_json() { [ "$(sub_get "$1" "$T/s")" = 200 ] && [ "$(tr -d ' \n\t' <"$T/s" | head -c 2)" = '[{' ]; }
sub_is_base64() {
	[ "$(sub_get "Mozilla/5.0" "$T/s")" = 200 ] || return 1
	base64 -d "$T/s" 2>/dev/null | tr -d '\r' | grep '^vless://' >"$T/s.link"
	[ "$(cat "$T/s.link")" = "$(vless_link)" ] || { echo "в base64 не та ссылка, что в cdn link --vless"; return 1; }
}
sub_headers_ok() {
	local h
	sub_get "Happ/3.8.1" "$T/s" "$T/h" >/dev/null
	for h in '^profile-title: .' '^profile-update-interval: [0-9]' '^cache-control:.*no-store'; do
		grep -qiE "$h" "$T/h" || { echo "нет заголовка: $h"; return 1; }
	done
}

# qr_rows light|dark: рисунок из половинок блоков в строки, где 1 это тёмный модуль. light: блоком
# напечатано светлое, как на тёмном терминале. Поля и отступ отрезаются. Блоки заменяет sed: mawk
# в Debian работает с байтами, а не с символами
qr_rows() {
	sed -e $'s/\x1b\\[[0-9;]*m//g' -e '/[█▀▄]/!d' -e 's/█/F/g; s/▀/T/g; s/▄/B/g' | awk -v mode="$1" '
		{ top = bot = ""
			for (i = 1; i <= length($0); i++) { c = substr($0, i, 1)
				top = top (c == "F" || c == "T" ? 1 : 0); bot = bot (c == "F" || c == "B" ? 1 : 0) }
			row[++n] = top; row[++n] = bot; if (length($0) > w) w = length($0) }
		# crop V: оставить прямоугольник, за которым нет ни одного V
		function crop(v,   i, j, l, r, f, b, m) {
			l = w; r = f = b = 0
			for (i = 1; i <= n; i++) { while (length(row[i]) < w) row[i] = row[i] "0"
				for (j = 1; j <= w; j++) if (substr(row[i], j, 1) == v) {
					if (j < l) l = j; if (j > r) r = j; if (!f) f = i; b = i } }
			for (i = f; i <= b; i++) row[++m] = substr(row[i], l, r - l + 1)
			n = m; w = r - l + 1 }
		END { crop("1"); if (mode == "light") crop("0")
			for (i = 1; i <= n; i++) { if (mode == "light") { gsub("1", "x", row[i]); gsub("0", "1", row[i]); gsub("x", "0", row[i]) }
				print row[i] } }'
}

# qr_ok: код из вывода cdn сравнивается с тем, что для этой ссылки строит qrencode проверки
qr_ok() {
	local url level mode want
	url=$(sub_url)
	cdn link >"$T/link.txt"
	for level in L M Q H; do
		want=$(printf %s "$url" | tool qrencode -t ASCII -m 0 -l $level |
			awk '{ s = ""; for (i = 1; i <= length($0); i += 2) s = s (substr($0, i, 1) == "#" ? 1 : 0); print s }')
		[ -n "$want" ] || { echo "qrencode проверки не работает"; return 1; }
		for mode in light dark; do [ "$(qr_rows $mode <"$T/link.txt")" = "$want" ] && return 0; done
	done
	echo "QR-код не соответствует ссылке"
	return 1
}

part_tunnel() {
	section "Туннель"
	local core
	LINK_PATH="" LINK_ID=""
	check "Ссылка vless:// разбирается по стандарту" vless_client "$(vless_link)" "$T/vless.json" || return 1
	for core in $CORE_NEW $CORE_OLD; do
		edge_mark
		check "Xray $core, конфиг из подписки: соединился" start_json "$core" || continue
		check "Xray $core, подписка: 20 МБ вниз без ошибок" down_ok 20
		check "Xray $core, подписка: 5 МБ вверх без ошибок" up_ok 5
		check "Xray $core, подписка: 200 запросов, по 50 сразу" parallel_ok 200 50
		check "Xray $core, подписка: соединение живёт после 20 с тишины" idle_ok 20
		check "Xray $core, ссылка vless://: соединился" start_vless "$core" || continue
		check "Xray $core, ссылка vless://: 5 МБ вниз, 5 МБ вверх" both_ways 5
		check "Xray $core, ссылка vless://: UDP" udp_ok
		check "Xray $core: край не отказывал и не обрывал ответы" edge_clean
	done
	check "Xray $CORE_NEW, подписка: соединился" start_json "$CORE_NEW"
	check "Отправка 150 МБ: край дважды закрыл соединение после 1000 запросов, а она цела" long_upload
	start_json "$CORE_OLD"
	check "Запрос, на который сервер отвечает через 12 с" slow_answer 12
	check "Запрос, на который сервер отвечает через 70 с" slow_answer 70
	check "Медленная отправка: 1 МБ за 20 с" slow_upload
	check "Отправка 5 МБ получателю, который 12 с не читает" up_ok 5 slow12
	check "Отправка 100 МБ молчащему получателю: Xray не перезапустился" overflow_load
	check "Отправка 100 МБ молчащему получателю: у другого телефона всё работает" none_lost "$OTHER_LOST" "$OTHER_ALL"
	check "Отправка 100 МБ молчащему получателю: у самого отправителя остальное работает" own_works
	note "$(cat "$T/overflow" 2>/dev/null)"
	check "Настоящий сайт в интернете по имени" internet_ok
	client_stop
}

start_json() { json_client "$T/phone.json" && client_start "$1" "$T/phone.json" && tunnel_up 40; }
start_vless() { client_start "$1" "$T/vless.json" && tunnel_up 40; }
both_ways() { down_ok "$1" && up_ok "$1"; }
slow_answer() { [ "$(tcurl -m $(($1 + 20)) "http://$PUB:$TPORT/wait$1/x")" = "$MARK" ]; }
# long_upload: Xray 26.12 рвал собственную отправку, когда менял соединение второй раз
long_upload() {
	local rc worn
	[ -s "$T/target/files/f150" ] || head -c 150000000 /dev/urandom >"$T/target/files/f150"
	edge_mark
	UP_OPTS=(--limit-rate 10M)
	up_ok 150
	rc=$?
	UP_OPTS=()
	rm -f "$T/target/files/f150" "$T"/target/up/up-150-*
	worn=$(tail -n +$((EDGE_LINE + 1)) "$EDGE/access.log" | awk '$8 >= 1000 { print $7 }' | sort -u | wc -l)
	echo "соединений, в которых прошла 1000 запросов: $worn"
	[ $rc = 0 ] && [ "$worn" -ge 2 ]
}
slow_upload() {
	UP_OPTS=(--limit-rate 50k)
	up_ok 1
	local rc=$?
	UP_OPTS=()
	return $rc
}
# overflow_load: получатель молчит, а отправляют больше, чем помещается в очередь (scMaxBufferedPosts).
# Эта отправка может оборваться, но остальные соединения работают. Скорость как у быстрого телефона:
# куски ждут на сервере до 6 секунд, и память зависит от неё. Хватает ли памяти, решает сценарий slow
overflow_load() {
	local pid xray before after t
	OWN_LOST=0 OWN_ALL=0 OTHER_LOST=0 OTHER_ALL=0
	other_start "$CORE_NEW" || { echo "второй клиент не соединился"; return 1; }
	xray=$(prop cdn.service MainPID) before=$(rss_mb)
	truncate -s 100000000 "$T/target/files/f100"
	edge_mark
	t=$SECONDS
	tcurl -m 40 --limit-rate 5M -T "$T/target/files/f100" -H 'Expect:' -o /dev/null "http://$PUB:$TPORT/slow70/over" >/dev/null 2>&1 &
	pid=$!
	while kill -0 $pid 2>/dev/null; do
		other tunnel_ok 10 || OTHER_LOST=$((OTHER_LOST + 1))
		OTHER_ALL=$((OTHER_ALL + 1))
		tunnel_ok 10 || OWN_LOST=$((OWN_LOST + 1))
		OWN_ALL=$((OWN_ALL + 1))
		sleep 1
	done
	after=$(rss_mb)
	other_stop
	echo "отправка закончилась через $((SECONDS - t)) с, Xray занимал ${before:-?} МБ, теперь ${after:-?} МБ" >"$T/overflow"
	[ "$(prop cdn.service MainPID)" = "$xray" ] || { echo "Xray перезапустился"; return 1; }
}
none_lost() { # none_lost НЕ-ПРОШЛО ВСЕГО
	echo "не прошло $1 из $2"
	[ "$2" -gt 0 ] && [ "$1" = 0 ]
}
own_works() {
	echo "в одном соединении клиента было открыто до $(most_streams) запросов разом, край даёт не больше 128"
	none_lost "$OWN_LOST" "$OWN_ALL" && tunnel_ok 10
}
# most_streams: наибольшее число запросов, открытых одновременно в одном соединении, с последней отметки.
# Незаконченных запросов в журнале края ещё нет, поэтому на деле их могло быть больше
most_streams() {
	edge_since | awk '{ printf "%.3f %s 1\n%.3f %s -1\n", $1 - $5, $7, $1, $7 }' | sort -k1,1n -k3,3n |
		awk '{ n[$2] += $3; if (n[$2] > max) max = n[$2] } END { print max + 0 }'
}
internet_ok() {
	local u
	for u in https://www.gstatic.com/generate_204 https://www.cloudflare.com/cdn-cgi/trace https://github.com/robots.txt; do
		tcurl -m 40 -o /dev/null -w '%{http_code} %{time_total}\n' "$u" && return 0
	done
	return 1
}

part_isolation() {
	section "Сеть сервера закрыта от клиентов туннеля"
	local a dest addrs="127.0.0.1 127.8.8.8 0.0.0.0 169.254.169.254 $LOCAL_ADDRS $OWN"
	check "Клиент без своих правил соединился" start_vless "$CORE_NEW" || return 1
	echo "127.0.0.1 inside.cdn-test # cdn-test" >>/etc/hosts
	has_ipv6 && addrs+=" [::1] [fd00:254::1] [::ffff:127.0.0.1] [::] [$OWN6]"
	for a in $addrs localhost inside.cdn-test "$(hostname)"; do
		dest=http://$a:$TPORT/marker
		# в облаке это настоящая служба метаданных на порту 80
		[ "$a" = 169.254.169.254 ] && [ -z "$(ip -o addr show dev lo to "$a")" ] && dest=http://$a/
		# без ответа напрямую отказ через туннель ничего не доказывает
		if ! curl -s -o /dev/null -m 5 --noproxy '*' "$dest"; then
			skip "$a" "с самого сервера тоже не отвечает"
			continue
		fi
		check "$a недоступен" blocked "$dest"
	done
	# домен из заголовка запроса не должен подменить настоящий адрес при проверке
	check "127.0.0.1 недоступен и с чужим именем в Host" blocked "http://127.0.0.1:$TPORT/marker" -H "Host: github.com"
	check "UDP на 127.0.0.1 недоступен" not udp_ok 5301
	check "После отказов туннель работает" tunnel_ok 20
	client_stop
}

blocked() {
	local code
	code=$(tcurl -m 15 -o /dev/null -w '%{http_code}' "$@")
	[ "$code" = 000 ] || { echo "ответ $code"; return 1; }
}

part_probes() {
	section "Чужие запросы не отличают туннель от обычного сайта"
	PROBES_OK=0
	local tun=$LINK_PATH sub token m via p what
	sub=/$(sub_url | cut -d/ -f4)
	token=$(sub_url | cut -d/ -f5)
	(
		umask 077
		cat >"$T/probes" <<EOF
путь туннеля без косой черты|$tun
путь туннеля с косой чертой|$tun/
путь туннеля и случайный сеанс|$tun/3f0c7c1e-6f43-4a44-9d5b-0d5f8d7a1c11
путь туннеля, сеанс и номер|$tun/3f0c7c1e-6f43-4a44-9d5b-0d5f8d7a1c11/0
путь подписки без ключа|$sub
путь подписки с косой чертой|$sub/
неверный ключ подписки|$sub/${token%?}~
ключ подписки и лишнее|$sub/$token/x
EOF
	)
	for via in край сервер; do
		for m in GET HEAD OPTIONS POST; do
			[ "$via-$m" = край-POST ] && continue
			probe "$via" $m /nope-3f0c7c1e >"$T/ref"
			while IFS='|' read -r what p; do
				probe "$via" $m "$p" >"$T/got"
				if ! diff "$T/ref" "$T/got" >"$T/diff" 2>&1; then
					failed "$m, $what ($via): отличается от неизвестной страницы" "$T/diff"
				else
					PROBES_OK=$((PROBES_OK + 1))
				fi
			done <"$T/probes"
		done
	done
	passed "Ответов, одинаковых с неизвестной страницей: $PROBES_OK"
	check "Главная страница открывается" page_ok
	check "Заголовки не называют продукт" neutral_headers
}

# probe край|сервер МЕТОД ПУТЬ: код, заголовки без даты и тело
probe() {
	local args=(-sS -m 15 -i -X "$2")
	[ "$2" = HEAD ] && args=(-sS -m 15 -I)
	(umask 077 && printf 'url = "https://%s%s%s"\n' "$EDGE_NAME" "$([ "$1" = край ] || echo ":$PORT")" "$3" >"$T/url")
	if [ "$1" = край ]; then
		phone curl "${args[@]}" -K "$T/url"
	else
		curl "${args[@]}" -k --connect-to "::$(origin_addr):$PORT" -K "$T/url"
	fi 2>&1 | tr -d '\r' | sed -E '/^date:/Id'
}
origin_addr() { if [ "$EDGE_NETNS" = 1 ]; then echo $IP_HOST; else echo 127.0.0.1; fi; }
page_ok() {
	local code
	code=$(phone curl -s -m 15 -o "$T/page" -w '%{http_code}' "https://$EDGE_NAME/")
	echo "ответ $code, байт: $(wc -c <"$T/page")"
	[ "$code" = 200 ] && [ -s "$T/page" ]
}
neutral_headers() {
	probe край GET / >"$T/page"
	probe сервер GET / >>"$T/page"
	! grep -iE 'xray|vless|xhttp|[^a-z]cdn[^a-z.]|nginx/[0-9]' "$T/page"
}

# mixed_ok: край держит с сервером общие соединения, и после запроса туннеля по тому же соединению
# приходит чужой. Ни один не должен потеряться
mixed_ok() {
	local i sub pid n=0
	sub=/$(sub_url | cut -d/ -f4-)
	(
		umask 077
		for i in $(seq 10); do
			printf 'url = "https://%s%s"\noutput = /dev/null\n' "$EDGE_NAME" "/?$i" "$EDGE_NAME" "$sub?$i" \
				"$EDGE_NAME" "/nope-$i" "$EDGE_NAME" "$LINK_PATH/nope-$i"
		done >"$T/mixed.url"
	)
	edge_mark
	: >"$T/mixed.codes"
	# новое соединение на каждый запрос: после каждого освобождается соединение края с сервером
	parallel_ok 1000 20 -H 'Connection: close' >"$T/mixed.tunnel" 2>&1 &
	pid=$!
	while kill -0 $pid 2>/dev/null; do
		phone curl -s -m 60 --parallel --parallel-max 4 -w '%{http_code}\n' -K "$T/mixed.url" >>"$T/mixed.codes"
		n=$((n + 20))
	done
	wait $pid || { cat "$T/mixed.tunnel"; return 1; }
	sort "$T/mixed.codes" | uniq -c | xargs >"$T/mixed"
	echo "ответы: $(cat "$T/mixed"), должно быть по $n с кодами 200 и 404"
	[ "$(cat "$T/mixed")" = "$n 200 $n 404" ] || return 1
	tail -n +$((EDGE_LINE + 1)) "$EDGE/access.log" | awk '{ n += $11 } END { print n + 0 }' >"$T/mixed.again"
	[ "$(cat "$T/mixed.again")" -gt 0 ] || { echo "ни один чужой запрос не попал в соединение после туннеля: проверка ничего не доказала"; return 1; }
}

# renew_ok: край рвёт соединения старше 30 с. Новые запросы в это время должны проходить
renew_ok() {
	local lost=0 all=0 end
	edge_renew
	end=$((SECONDS + 40))
	while [ $SECONDS -lt $end ]; do
		tunnel_ok 8 >/dev/null 2>&1 || lost=$((lost + 1))
		all=$((all + 1))
		sleep 0.5
	done
	echo "не прошло $lost из $all"
	[ $lost -le 1 ]
}

part_shared_edge() {
	section "Край с общими соединениями и обновлением раз в 10 минут"
	check "Клиент подключён" start_json "$CORE_NEW" || return
	check "Чужие запросы вперемешку с туннелем: все получили свой ответ" mixed_ok
	note "край повторил на новом соединении чужих запросов: $(cat "$T/mixed.again" 2>/dev/null), ответы: $(cat "$T/mixed" 2>/dev/null)"
	check "Край обновился и оборвал прежние соединения: новые запросы проходят" renew_ok
	check "После обновления края: 5 МБ вниз без ошибок" down_ok 5
	client_stop
}

part_healing() {
	section "Сбои и перезапуск"
	local i
	check "Клиент подключён" start_json "$CORE_NEW" || return 1
	crash cdn.service
	check "Xray убит: клиент сам восстановил связь за 40 с" tunnel_up 40
	crash cdn-web.service
	check "nginx убит: клиент сам восстановил связь за 40 с" tunnel_up 40
	for i in 1 2 3 4 5 6 7 8; do
		crash cdn.service
		crash cdn-web.service
		wait_for 20 both_active >/dev/null
	done
	check "Восемь падений обеих служб подряд: всё поднялось" tunnel_up 60
	systemctl restart cdn.service
	check "systemctl restart cdn: связь вернулась" tunnel_up 40
	systemctl stop cdn.service
	check "systemctl stop cdn: остановились обе службы" both_stopped
	check "cdn status при остановленных службах: код не 0" not cdn status
	check "cdn check называет остановленное и команду запуска, без строк журнала" stopped_explained 'Xray|nginx'
	systemctl start cdn.service
	check "systemctl start cdn: поднялись обе службы и туннель" tunnel_up 40
	systemctl stop cdn-web.service
	check "Остановлен только nginx: cdn check называет его и команду запуска" stopped_explained 'nginx'
	systemctl restart cdn
	check "Команда из подсказки поднимает и его" tunnel_up 40
	client_stop
}
both_stopped() { wait_for 15 not active cdn-web.service && ! active cdn.service; }
stopped_explained() { # stopped_explained ЧТО-ОСТАНОВЛЕНО
	if timeout 300 cdn check >"$T/check.txt" 2>&1; then cat "$T/check.txt"; echo "код 0"; return 1; fi
	cat "$T/check.txt"
	grep -qE "$1" "$T/check.txt" || { echo "не названо, что остановлено"; return 1; }
	grep -qF 'systemctl restart cdn' "$T/check.txt" || { echo "нет команды systemctl restart cdn"; return 1; }
	! grep -qE '\[(Debug|Info|Warning|Error)\]|Deactivated|Main process|(Start|Stopp)(ed|ing) |Penetrates' "$T/check.txt" ||
		{ echo "в выводе сырые строки журнала"; return 1; }
}

part_check_explains() {
	section "cdn check объясняет поломку"
	edge_fault origin-down on
	check "Край не доходит до сервера: код не 0, сказано про CDN и сервер" explains 'CDN' 'сервер'
	check "cdn link работает и без CDN" link_line_ok
	edge_fault off
	edge_fault origin-silent on
	check "Сервер не отвечает краю: код не 0" explains 'CDN'
	edge_fault off
	edge_fault cache on
	check "Включено кеширование: код не 0, сказано про кеш" explains '[Кк]еш'
	edge_fault off
	edge_fault latency 700
	check "Задержка 0,7 с на каждый запрос: cdn check проходит" cdn_check
	edge_fault off
	edge_fault ignore-query on
	check "CDN не учитывает параметры запроса: туннель работает" quick
	client_stop
	edge_fault off
	check "Поломки убраны: cdn check снова проходит" cdn_check
	check "cdn check убирает за собой, и после Ctrl+C тоже" check_cleans_up
}
explains() { # explains СЛОВО...: проверка не прошла и в тексте есть каждое слово
	local w
	if timeout 300 cdn check >"$T/check.txt" 2>&1; then cat "$T/check.txt"; echo "код 0"; return 1; fi
	for w in "$@"; do grep -qE "$w" "$T/check.txt" || { cat "$T/check.txt"; echo "нет слова «$w»"; return 1; }; done
}
tmp_list() { find /tmp /var/tmp /run /etc/cdn /var/lib/cdn /root -xdev 2>/dev/null | grep -vE '^/run/(systemd|udev|user|lock|log|sudo|utmp)' | sort; }
check_cleans_up() {
	local n s pid rc=0
	tmp_list >"$T/tmp.before"
	n=$(pids_of /opt/cdn/xray | wc -l)
	timeout 300 cdn check >/dev/null 2>&1
	for s in 0.5 1.5 3 5; do
		# как Ctrl+C в терминале: сигнал получает вся группа, а не одна оболочка (timeout из
		# Ubuntu 26.04 шлёт его только ей). set -m даёт группу и не глушит SIGINT в фоне
		set -m
		cdn check >/dev/null 2>&1 &
		pid=$!
		set +m
		sleep $s
		kill -INT -- -$pid 2>/dev/null
		wait $pid 2>/dev/null
	done
	sleep 2
	tmp_list >"$T/tmp.after"
	diff "$T/tmp.before" "$T/tmp.after" || { echo "остались файлы"; rc=1; }
	[ "$(pids_of /opt/cdn/xray | wc -l)" = "$n" ] || { echo "остался процесс Xray"; rc=1; }
	return $rc
}

part_new_link() {
	section "Новая ссылка"
	local old_url old_id
	old_url=$(sub_url) old_id=$LINK_ID
	cp "$T/vless.json" "$T/old.json"
	check "Клиент со старой ссылкой подключён" client_and_up "$T/old.json" || return 1
	check "cdn link --new: код 0" cdn link --new
	secrets_learn
	check "Ссылка другая" test "$(sub_url)" != "$old_url"
	check "vless:// и uuid другие" new_uuid "$old_id"
	check "Старая ссылка отвечает как неизвестная страница" old_link_dead "$old_url"
	check "Старый клиент больше не проходит" not tunnel_ok 15
	check "Старый клиент не проходит и после перезапуска" old_client_dead
	check "По новой ссылке туннель работает" quick
	check "cdn check: код 0" cdn_check
	client_stop
}
client_and_up() { client_start "$CORE_NEW" "$1" && tunnel_up 40; }
new_uuid() { vless_client "$(vless_link)" "$T/vless.json" && [ -n "$LINK_ID" ] && [ "$LINK_ID" != "$1" ]; }
old_link_dead() {
	local code
	code=$(sub_get "Happ/3.8.1" "$T/s" "$T/h" "$1")
	phone curl -sS -m 15 -o "$T/page" "https://$EDGE_NAME/nope-3f0c7c1e"
	[ "$code" = 404 ] && cmp "$T/s" "$T/page"
}
old_client_dead() { client_start "$CORE_NEW" "$T/old.json" && ! tunnel_ok 15; }

part_settings() {
	section "Настройки"
	local n h0 inv v bad
	check "По умолчанию соединение не меняют ни по числу запросов, ни по времени: подписка" sub_has "${NO_ROTATION[@]}"
	check "То же в ссылке vless://" link_has "${NO_ROTATION[@]}"
	n=$(starts)
	check "cdn set с тремя значениями: код 0" cdn set xmux.maxConcurrency=4-8 scMaxEachPostBytes=300000 scMaxBufferedPosts=32
	check "Новые значения в подписке" sub_has '"maxConcurrency":"4-8"' '"scMaxEachPostBytes":"?300000"?[,}]'
	check "Новые значения в ссылке vless://" link_has '"maxConcurrency":"4-8"' '"scMaxEachPostBytes":"?300000"?[,}]'
	check "На все изменения один перезапуск" test "$(starts)" = $((n + 1))
	check "Туннель с новыми значениями работает" quick
	h0=$(cfg_hash) inv=$(prop cdn.service InvocationID)
	check "cdn set с тем же значением: код 0" cdn set xmux.maxConcurrency=4-8
	check "Без изменений нет и перезапуска" test "$(prop cdn.service InvocationID)" = "$inv"
	# shellcheck disable=SC2016
	for bad in xmux.maxConcurrency=abc xmux.maxConcurrency=9-3 xmux.maxConcurrency=-1 xmux.maxConcurrency= \
		scMaxEachPostBytes=99999999999 scMaxEachPostBytes=0 xPaddingBytes=0 scMinPostsIntervalMs=1.5 \
		xmux.hMaxRequestTimes={1,50,99,901,0-900} xmux.hMaxReusableSecs={1,50,59,3001,0-3000} \
		mode=stream-one uuid=1 нет=1 xmux.maxConcurrency "xmux.hMaxRequestTimes=1 2" 'xPaddingBytes=64-256"' \
		'xPaddingBytes=$(touch /tmp/cdn-test-pwned)' "xPaddingBytes=64';touch /tmp/cdn-test-pwned;'"; do
		check "Неверное «$bad» отклонено, ничего не изменилось" set_refused "$h0" "$inv" "$bad"
	done
	check "Верное вместе с неверным отклонено целиком" set_refused "$h0" "$inv" xmux.cMaxReuseTimes=50 scMaxBufferedPosts=x
	check "maxConnections и maxConcurrency вместе отклонены с объяснением" both_refused "$h0" "$inv" xmux.maxConnections=2 xmux.maxConcurrency=8
	check "В другом порядке тоже" both_refused "$h0" "$inv" xmux.maxConcurrency=8 xmux.maxConnections=2
	check "Оба равны 0: отклонено с объяснением" both_refused "$h0" "$inv" xmux.maxConnections=0 xmux.maxConcurrency=0
	check "И когда второй уже 0" zero_left_refused
	check "Подстановка команд через значения не сработала" test ! -e /tmp/cdn-test-pwned
	check "xmux.maxConnections=0 вместе с xmux.maxConcurrency=8 принято" switch_to_streams
	check "Туннель с maxConcurrency=8 работает" quick
	check "xmux.maxConnections выключает maxConcurrency" switch_to_connections
	check "Туннель с maxConnections работает" quick
	check "Число запросов и время жизни соединения принимаются в прежних пределах" rotation_ranges
	check "0 в cdn set выключает и то и другое" rotation_off cdn set xmux.hMaxRequestTimes=0 xmux.hMaxReusableSecs=0
	check "0 в ответ на вопросы cdn set тоже, а 50 и 1 переспрашивают" rotation_off zero_answers
	check "Обе 0 в ответ на вопросы: переспросил, 0 и 8 принял" zero_both_prompts
	check "cdn set --default: код 0" cdn set --default
	check "Значения по умолчанию вернулись" defaults_back
	inv=$(prop cdn.service InvocationID)
	check "cdn set в терминале: одни Enter ничего не меняют" set_only_enter "$inv"
	check "Туннель со значениями по умолчанию работает" quick
	client_stop
	check "Шесть изменений подряд, каждое с перезапуском: сервер работает" many_changes
	cdn set --default >/dev/null 2>&1
}
NO_ROTATION=('"hMaxRequestTimes":"?0"?[,}]' '"hMaxReusableSecs":"?0"?[,}]')
rotation_ranges() {
	cdn set xmux.hMaxRequestTimes=100 xmux.hMaxReusableSecs=60 && cdn set xmux.hMaxRequestTimes=900 xmux.hMaxReusableSecs=3000 &&
		rotation_on
}
rotation_on() {
	cdn set xmux.hMaxRequestTimes=100-900 xmux.hMaxReusableSecs=60-3000 &&
		sub_has '"hMaxRequestTimes":"100-900"' '"hMaxReusableSecs":"60-3000"'
}
# rotation_off КОМАНДА: команда ставит 0 обеим настройкам, в которых было другое
rotation_off() { rotation_on && "$@" && sub_has "${NO_ROTATION[@]}" && link_has "${NO_ROTATION[@]}"; }
zero_answers() {
	local rc
	PTY_NAMED=([xmux.hMaxRequestTimes]="50 0" [xmux.hMaxReusableSecs]="1 0")
	pty_run "$T/zero.txt" "cdn set"
	rc=$?
	PTY_NAMED=()
	[ "$(grep -cE '✗ .*xmux\.hMax' "$T/zero.txt")" = 2 ] || { echo "неверные ответы не переспросили"; return 1; }
	return $rc
}
many_changes() {
	local i
	for i in 31 32 33 34 35 36; do
		cdn set scMaxBufferedPosts=$i >"$T/set.out" 2>&1 || {
			echo "изменение $i:"
			cat "$T/set.out"
			# systemd больше не поднимет службу сам; без этого остальные проверки бессмысленны
			sleep 15
			both_active >/dev/null || echo "через 15 с службы так и не работают"
			systemctl reset-failed cdn cdn-web
			systemctl restart cdn
			wait_for 20 both_active >/dev/null
			return 1
		}
	done
	wait_for 20 both_active && cdn status
}
sub_flat() { sub_get "Happ/3.8.1" "$T/s" >/dev/null && tr -d ' \t\r\n' <"$T/s"; }
sub_has() { local p; sub_flat >"$T/flat"; for p in "$@"; do grep -qE -- "$p" "$T/flat" || { echo "в подписке нет $p"; return 1; }; done; }
link_has() {
	local p
	urldecode "$(vless_link)" | tr -d ' ' >"$T/flat"
	for p in "$@"; do grep -qE -- "$p" "$T/flat" || { echo "в ссылке нет $p"; return 1; }; done
}
set_refused() {
	local h=$1 inv=$2
	shift 2
	if cdn set "$@"; then echo "код 0"; return 1; fi
	[ "$(cfg_hash)" = "$h" ] || { echo "настройки изменились"; return 1; }
	[ "$(prop cdn.service InvocationID)" = "$inv" ] || { echo "служба перезапущена"; return 1; }
}
both_refused() {
	set_refused "$@" >"$T/both.txt" 2>&1 || { cat "$T/both.txt"; return 1; }
	names_both "$T/both.txt"
}
# при maxConnections=4 вторая уже 0, и ноль в первой оставил бы обе пустыми; потом наоборот
zero_left_refused() {
	cdn set xmux.maxConnections=4 && both_refused "$(cfg_hash)" "$(prop cdn.service InvocationID)" xmux.maxConnections=0 &&
		cdn set xmux.maxConcurrency=4 && both_refused "$(cfg_hash)" "$(prop cdn.service InvocationID)" xmux.maxConcurrency=0
}
switch_to_streams() { cdn set xmux.maxConnections=0 xmux.maxConcurrency=8 && sub_has '"maxConnections":"?0"?[,}]' '"maxConcurrency":"?8"?[,}]'; }
# на вопросы cdn set: сначала обе 0, потом maxConcurrency=8
zero_both_prompts() {
	local rc
	PTY_NAMED=([xmux.maxConnections]=0 [xmux.maxConcurrency]="0 8")
	pty_run "$T/zero.txt" "cdn set"
	rc=$?
	PTY_NAMED=()
	[ $rc = 0 ] || return 1
	sub_has '"maxConnections":"?0"?[,}]' '"maxConcurrency":"?8"?[,}]' && names_both "$T/zero.txt"
}
names_both() {
	grep -q maxConnections "$1" && grep -q maxConcurrency "$1" && return
	cat "$1"
	echo "не сказано, какие настройки мешают друг другу"
	return 1
}
switch_to_connections() { cdn set xmux.maxConnections=4 && sub_has '"maxConnections":"?4"?[,}]' '"maxConcurrency":"?0"?[,}]'; }
defaults_back() { sub_flat >"$T/flat.now" && cmp "$T/flat.default" "$T/flat.now"; }
set_only_enter() {
	local h
	h=$(cfg_hash)
	pty_run "$T/set.txt" "cdn set" || return 1
	[ "$(cfg_hash)" = "$h" ] || { echo "настройки изменились"; return 1; }
	[ "$(prop cdn.service InvocationID)" = "$1" ] || { echo "служба перезапущена"; return 1; }
}

part_update() {
	section "Повторная установка"
	local url vless v
	cdn set xmux.hMaxReusableSecs=1200-1500 >/dev/null 2>&1
	url=$(sub_url) vless=$(vless_link)
	find /opt/cdn/site -name 'index.html' -exec sh -c 'echo "<!-- правка владельца -->" >>"$1"' _ {} \;
	check "Обновление без единой переменной: код 0" trace_install
	check "Ссылка, uuid, путь и настройки прежние" same_link "$url" "$vless"
	check "Правка обложки сайта сохранилась" grep -rq 'правка владельца' /opt/cdn/site
	check "Порт сохранился" only_our_port
	check "Туннель после обновления работает" quick
	check "--reconfigure с другим адресом: код 0" run_install CDN_HOST=cdn.example.com -- --reconfigure
	check "Адрес сменился, путь, ключ и uuid прежние" same_link "${url/$EDGE_NAME/cdn.example.com}" "${vless//$EDGE_NAME/cdn.example.com}"
	check "cdn check с новым адресом: код 0" cdn_check
	check "--reconfigure обратно: код 0" run_install CDN_HOST="$EDGE_NAME" -- --reconfigure
	check "Ссылка снова прежняя" same_link "$url" "$vless"
	check "Обе равны 0 в переменных: отказ, ничего не изменилось" env_refused XMUX_MAX_CONNECTIONS=0 XMUX_MAX_CONCURRENCY=0
	check "Переменные установщика принимают 0" rotation_off run_install XMUX_H_MAX_REQUEST_TIMES=0 XMUX_H_MAX_REUSABLE_SECS=0
	check "Неверное число в переменной установщика: отказ, ничего не изменилось" env_refused XMUX_H_MAX_REQUEST_TIMES=50
	check "Обновление с терминалом, но </dev/null: без вопросов" pty_no_questions
	check "Обновление с maxConnections и maxConcurrency вместе: отказ, ничего не изменилось" env_both_refused
	cdn set --default >/dev/null 2>&1
	client_stop
}
same_link() {
	[ "$(sub_url)" = "$1" ] || { echo "ссылка подписки другая"; return 1; }
	# имя после # может зависеть от адреса и на подключение не влияет
	[ "$(vless_link | cut -d'#' -f1)" = "${2%%#*}" ] || { echo "ссылка vless:// другая"; return 1; }
}
env_refused() {
	local h inv
	h=$(cfg_hash) inv=$(prop cdn.service InvocationID)
	if run_install "$@"; then echo "код 0"; return 1; fi
	[ "$(cfg_hash)" = "$h" ] || { echo "настройки изменились"; return 1; }
	[ "$(prop cdn.service InvocationID)" = "$inv" ] || { echo "служба перезапущена"; return 1; }
}
env_both_refused() { env_refused XMUX_MAX_CONNECTIONS=2 XMUX_MAX_CONCURRENCY=8 && names_both "$INSTALL_LOG"; }
pty_no_questions() {
	PTY_ANSWERS=0
	pty_run "$T/again.txt" "CDN_HOST=$EDGE_NAME CDN_XRAY_ZIP=$(xray_zip $CORE_NEW) bash $REPO/install/install.sh </dev/null" || return 1
	[ "$PTY_ANSWERS" = 0 ] || { echo "вопросов: $PTY_ANSWERS"; return 1; }
}

# traced КОМАНДА: аргументы всех запущенных программ попадают в $T/exec.log
traced() { tool strace -f -qq -s 65536 -e trace=execve -e signal=none -o "$T/exec.one" "$@"; local rc=$?; cat "$T/exec.one" >>"$T/exec.log"; return $rc; }
trace_install() {
	env CDN_XRAY_ZIP="$(xray_zip $CORE_NEW)" setsid -w timeout 900 "${BASH:-bash}" -c "$(declare -f tool traced); T='$T'; traced bash '$REPO/install/install.sh'" </dev/null
}

part_leaks() {
	section "Секреты не попадают наружу"
	secrets_learn
	(umask 077 && : >"$T/exec.log")
	check "Команды cdn под наблюдением работают" traced_commands
	check "В аргументах программ, запущенных командами cdn и установкой, секретов нет" no_leak "$T/exec.log"
	cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\0' '\n' | grep -vaF "$T" >>"$T/ps.log"
	check "В списке процессов секретов нет" no_leak "$T/ps.log"
	journalctl -q --no-pager -o cat >"$T/journal" 2>/dev/null
	find /var/log -type f ! -path '*/journal/*' -exec cat {} + >>"$T/journal" 2>/dev/null
	check "В журналах секретов нет" no_leak "$T/journal"
	check "Адреса клиентов не записываются" no_client_addresses
}
traced_commands() {
	trace_install >/dev/null 2>&1
	traced cdn link >/dev/null && traced cdn link --vless >/dev/null && traced cdn status >/dev/null &&
		traced timeout 300 cdn check >/dev/null && traced cdn set xmux.cMaxReuseTimes=77 >/dev/null &&
		traced cdn set --default >/dev/null
}
no_leak() { [ -s "$1" ] || { echo "проверять нечего"; return 1; }; ! leaks "$1"; }
no_client_addresses() {
	journalctl -q -u cdn.service -u cdn-web.service --no-pager -o cat | grep -E "client: |$IP_PHONE" | head -3 | grep . && return 1
	[ ! -s /var/log/nginx/access.log ] || { echo "есть записи в /var/log/nginx/access.log"; return 1; }
}

# system_snapshot ФАЙЛ: файлы, службы и пакеты до установки и после удаления
system_snapshot() {
	find / -xdev \( -path /proc -o -path /sys -o -path /dev -o -path /tmp -o -path /var/tmp -o -path "$T" \
		-o -path /var/cache -o -path /var/log -o -path /var/lib/apt -o -path /var/lib/dpkg -o -path "$REPO" \) -prune \
		-o -print 2>/dev/null | sort >"$1.files"
	find /run -xdev 2>/dev/null | grep -vE '^/run/(systemd|udev|user|lock|log|sudo|cloud-init|initctl)' | sort >>"$1.files"
	sort -o "$1.files" "$1.files"
	dpkg-query -W -f '${Package}\n' | sort >"$1.pkgs"
	systemctl list-unit-files --no-legend --no-pager | awk '{ print $1, $2 }' | sort >"$1.units"
}

part_uninstall() {
	section "Удаление"
	local url vless
	url=$(sub_url) vless=$(vless_link)
	check "--uninstall: код 0" run_install -- --uninstall
	check "Служб, процессов и порта больше нет" nothing_runs
	check "Файлов не осталось, кроме /etc/cdn, пакетов и страницы, изменённой владельцем" nothing_left /opt/cdn/site
	check "Настройки в /etc/cdn сохранены" test -r "$ENV_FILE"
	check "Маскировка nginx.service снята" test ! -L /etc/systemd/system/nginx.service
	check "nginx из пакета не запущен и не включён" no_distro_nginx
	check "Повторное удаление не падает" run_install -- --uninstall
	rm -rf /opt/cdn
	check "Установка после удаления без адреса: код 0" run_install
	check "Ссылка после возвращения прежняя" same_link "$url" "$vless"
	check "Туннель после возвращения работает" quick
	client_stop
	check "Второе удаление: код 0" run_install -- --uninstall
	check "Файлов не осталось, кроме /etc/cdn и пакетов" nothing_left
}
nothing_runs() {
	if systemctl list-units --all --no-legend 'cdn*' | grep .; then return 1; fi
	[ -z "$(pids_of /opt/cdn/xray)$(pids_of '/opt/cdn/xray (deleted)')$(pids_of /usr/sbin/nginx)" ] || { echo "остались процессы"; return 1; }
	if ss -Hltn "sport = :$PORT" | grep .; then return 1; fi
	[ ! -e /usr/local/bin/cdn ] || { echo "осталась команда cdn"; return 1; }
}
nothing_left() { # nothing_left [каталог, который может остаться]
	local f rc=0
	system_snapshot "$T/after"
	comm -13 "$T/before.files" "$T/after.files" |
		grep -vE '^/etc/cdn(/|$)|^/etc/ld\.so\.cache|^/var/lib/(systemd|ucf|misc|command-not-found|update-notifier|ubuntu-advantage|PackageKit|swcatalog|fwupd|snapd|man-db|private)(/|$)|^/etc/(rc.\.d|alternatives)/|^/usr/share/(info|man)|^/run/(needrestart|motd|reboot|apt)|^/run/ufw\.lock$|^/var/lib/logrotate/status$|^/var/lib/waagent(/|$)|__pycache__' >"$T/new.files"
	while IFS= read -r f; do
		dpkg -S "$f" >/dev/null 2>&1 && continue
		# разметка /usr у пакетов старая (/lib вместо /usr/lib), а служебные каталоги nginx создаёт сам пакет
		dpkg -S "${f#/usr}" >/dev/null 2>&1 && continue
		case "$f" in /var/lib/nginx | /var/lib/nginx/* | /etc/nginx/* | /var/www | /var/www/html | /var/www/html/index.nginx-debian.html) continue ;; esac
		[ -n "${1:-}" ] && case "$1/" in "$f"/*) continue ;; esac
		[ -n "${1:-}" ] && case "$f" in "$1"/*) continue ;; esac
		echo "$f"
		rc=1
	done <"$T/new.files"
	comm -13 "$T/before.units" "$T/after.units" | grep '^cdn' && rc=1
	return $rc
}

# --- терминал ------------------------------------------------------------------------------

PTY_ANSWERS=0
# pty_run ФАЙЛ КОМАНДА [ответ ...]: программа в настоящем терминале. Когда она ждёт ввода,
# получает следующий ответ, а когда ответы кончились, просто Enter. Ответ ^C прерывает её
# PTY_NAMED: ответы на вопросы, в строке которых есть это имя, через пробел на случай переспроса
declare -A PTY_NAMED=()
# PTY_BREAK: через секунду после того, как эта строка появится на экране, нажать Ctrl+C
PTY_BREAK=""
# PTY_HOOK: что сделать перед ответом на вопрос из PTY_NAMED, один раз
PTY_HOOK=""
pty_run() {
	local log=$1 cmd=$2 pid size last=-1 tail_text line name named end=$((SECONDS + ${PTY_LIMIT:-900})) question='[])?>:] *$'
	shift 2
	PTY_ANSWERS=0
	rm -f "$T/pty.in" "$log"
	mkfifo "$T/pty.in"
	# set -m: иначе фоновая программа и её дети не получали бы Ctrl+C
	set -m
	script -qefc "stty cols 100 rows 40; $cmd" "$log" <"$T/pty.in" >/dev/null 2>&1 &
	pid=$!
	set +m
	exec 9>"$T/pty.in"
	while kill -0 "$pid" 2>/dev/null; do
		sleep 0.4
		[ "$SECONDS" -lt "$end" ] || { kill "$pid"; echo "не закончилось за отведённое время"; exec 9>&-; tail -5 "$log"; return 1; }
		if [ -n "$PTY_BREAK" ] && grep -qF "$PTY_BREAK" "$log" 2>/dev/null; then
			PTY_BREAK=""
			sleep 1
			printf '\003' >&9
		fi
		size=$(stat -c %s "$log" 2>/dev/null || echo 0)
		if [ "$size" = "$last" ]; then
			# вопрос это незавершённая строка с двоеточием, скобкой или вопросом в конце
			tail_text=$(tail -c 12 "$log" | tr '\n' '|')
			if [[ $tail_text =~ $question ]]; then
				line=$(tail -n 1 "$log") named=""
				for name in "${!PTY_NAMED[@]}"; do
					[[ $line == *"$name"* ]] && [ -n "${PTY_NAMED[$name]}" ] || continue
					named=${PTY_NAMED[$name]%% *}
					PTY_NAMED[$name]=${PTY_NAMED[$name]#"$named"}
					PTY_NAMED[$name]=${PTY_NAMED[$name]# }
					[ -z "$PTY_HOOK" ] || "$PTY_HOOK" 9>&-
					PTY_HOOK=""
				done
				if [ -z "$named" ] && [ $# -gt 0 ]; then
					named=$1
					shift
				fi
				if [ "$named" = '^C' ]; then printf '\003' >&9; else printf '%s\n' "$named" >&9; fi
				PTY_ANSWERS=$((PTY_ANSWERS + 1))
				size=-1
			fi
		fi
		last=$size
	done
	exec 9>&-
	wait "$pid"
}

installer_pty() { # installer_pty ОТВЕТ...: установка с вопросами; Xray скачивается по-настоящему
	pty_run "$T/install.log" "env -u CDN_HOST CDN_PORT=$PORT bash $REPO/install/install.sh" "$@"
}

# --- сценарии -------------------------------------------------------------------------------

scenario_main() {
	part_install || return
	part_subscription
	sub_flat >"$T/flat.default"
	if part_tunnel; then
		part_isolation
		part_probes
		part_shared_edge
		part_healing
		part_check_explains
		part_new_link
	fi
	sub_flat >"$T/flat.default"
	part_settings
	part_update
	part_leaks
	part_uninstall
}

scenario_port443() {
	# в готовых образах, например у GitHub, порт бывает занят чем-то своим
	if ss -Hltnp 'sport = :443' | grep .; then
		skip "Установка на порт 443" "он занят ещё до проверки"
		return
	fi
	fresh_install || return
	PORT=443
	basic
	check "Открыт только порт 443" only_our_port
	vless_client "$(vless_link)" "$T/vless.json"
	check "Ссылка vless:// работает" client_and_up "$T/vless.json"
	part_probes
	crash cdn-web.service
	check "nginx убит: снова занял порт 443" wait_for 40 tunnel_ok
	client_stop
	check "Обновление поверх работающего сервера не считает порт занятым" run_install
	basic
}

HOLD_PORT=8446
busy_hint() { # busy_hint ОБЯЗАТЕЛЬНО [ЧЕГО-БЫТЬ-НЕ-ДОЛЖНО]
	wait_for 5 busy_port || { echo "порт не заняли: проверка ничего не доказала"; return 1; }
	if run_install CDN_HOST="$EDGE_NAME" CDN_PORT=$HOLD_PORT; then echo "код 0"; return 1; fi
	cat "$INSTALL_LOG"
	if ! grep -qE "$1" "$INSTALL_LOG" || ! grep -q 'CDN_PORT=' "$INSTALL_LOG"; then echo "нет подсказки"; return 1; fi
	[ -z "${2:-}" ] || ! grep -E "$2" "$INSTALL_LOG"
}
busy_port() { ss -Hltn "sport = :$HOLD_PORT" | grep -q .; }

scenario_busy443() {
	# без $ в тексте: systemd подставил бы вместо него свою переменную
	local pid holder=(perl -MIO::Socket::INET -e 'for (IO::Socket::INET->new(LocalPort => 8446, Listen => 5) or die) { sleep 600 }')
	pid=$(cat "$EDGE/nginx.pid")
	system_snapshot "$T/before"
	check "Порт 443 занят: установка отказалась" not run_install CDN_HOST="$EDGE_NAME"
	check "Сказано, какая программа держит порт" grep -qi nginx "$INSTALL_LOG"
	check "Сказано, что делать" grep -qE 'CDN_PORT|порт' "$INSTALL_LOG"
	check "Чужая программа продолжает работать" kill -0 "$pid"
	check "Наши службы не остались запущенными" not active cdn.service
	check "Файлов не осталось, кроме /etc/cdn и пакетов" nothing_left

	systemd-run -q --unit=cdn-test-hold "${holder[@]}"
	check "Порт держит служба: названа она и команда, которая её остановит" busy_hint 'systemctl disable --now cdn-test-hold\.service'
	systemctl stop cdn-test-hold
	if systemctl cat docker.service >/dev/null 2>&1; then
		skip "Порт держит Docker" "здесь стоит настоящий"
	else
		systemd-run -q --unit=docker "${holder[@]}"
		check "Порт держит Docker: предложено остановить контейнер, а не весь Docker" busy_hint 'docker ps' 'disable|kill'
		systemctl stop docker
	fi
	printf '[Socket]\nListenStream=8446\nAccept=yes\n' >/run/systemd/system/cdn-test-hold.socket
	printf '[Service]\nExecStart=/bin/true\n' >/run/systemd/system/cdn-test-hold@.service
	systemctl daemon-reload
	systemctl start cdn-test-hold.socket
	check "Порт держит сам systemd: не предлагает его убить" busy_hint 'CDN_PORT=' 'kill|disable'
	systemctl stop cdn-test-hold.socket
	rm -f /run/systemd/system/cdn-test-hold*
	systemctl daemon-reload
	if ss -Hltn 'sport = :22' | grep -q .; then
		HOLD_PORT=22
		check "Порт держит SSH: не предлагает его остановить" busy_hint 'CDN_PORT=' 'kill|disable'
		HOLD_PORT=8446
	else
		skip "Порт держит SSH" "здесь его нет"
	fi
	fresh_install CDN_PORT=$PORT && basic
}

site_hash() { find /etc/nginx \( -type f -exec sha256sum {} + \) -o -printf '%p %l\n' | sort | sha256sum; }
site_ok() { [ "$(curl -s -m 3 http://127.0.0.1/)" = "сайт владельца" ]; }
nginx_state() { echo "$(prop nginx MainPID) $(prop nginx ActiveEnterTimestamp) $(systemctl is-enabled nginx)"; }

scenario_nginx80() {
	local st h w misses=$T/site.misses
	apt_ready nginx || return
	echo "сайт владельца" >/var/www/html/index.html
	rm -f /var/www/html/index.nginx-debian.html
	systemctl enable --now nginx >/dev/null 2>&1
	check "Сайт на порту 80 отвечает до установки" wait_for 10 site_ok || return
	st=$(nginx_state) h=$(site_hash)
	(while :; do site_ok || echo x; sleep 0.2; done >"$misses") &
	w=$!
	fresh_install CDN_PORT=$PORT || { kill $w; return; }
	basic
	check "Служба nginx та же: процесс, время запуска, автозапуск" test "$(nginx_state)" = "$st"
	check "Файлы /etc/nginx не изменились" test "$(site_hash)" = "$h"
	check "--uninstall: код 0" run_install -- --uninstall
	check "После удаления служба nginx та же" test "$(nginx_state)" = "$st"
	check "Сайт отвечает и после удаления" site_ok
	kill $w
	check "Сайт отвечал всё это время" test ! -s "$misses"
	check "После удаления настройки /etc/nginx те же" test "$(site_hash)" = "$h"
}

scenario_ufw() {
	command -v ufw >/dev/null || apt_ready ufw || return
	ufw allow 22/tcp >/dev/null && ufw --force enable >/dev/null
	check "ufw включён" sh -c 'ufw status | grep -q "Status: active"' || return
	fresh_install || return
	PORT=443
	check "Правило для порта 443 есть" sh -c 'ufw status | grep -qE "^443(/tcp)? .*ALLOW"'
	check "О правиле сказано в выводе" grep -qiE 'ufw|файрвол|фаервол|брандмауэр' "$INSTALL_LOG"
	check "Другие порты для края закрыты" not ip netns exec $NS_EDGE curl -s -m 3 "http://$IP_HOST:$TPORT/marker"
	basic
	check "--uninstall: код 0" run_install -- --uninstall
	check "Наше правило убрано, правило владельца для SSH осталось" sh -c '! ufw status | grep -qE "^443" && ufw status | grep -qE "^22/tcp .*ALLOW"'
	ufw allow 443/tcp >/dev/null
	check "Установка, когда порт уже открыл владелец: код 0" run_install
	check "--uninstall: код 0" run_install -- --uninstall
	check "Правило владельца для 443 осталось" sh -c 'ufw status | grep -qE "^443/tcp .*ALLOW"'
}

scenario_noipv6() {
	if [ -e /proc/net/if_inet6 ]; then
		note "IPv6 отключён настройкой ядра sysctl; полное отсутствие проверяет run-vm.sh"
		sysctl -qw net.ipv6.conf.all.disable_ipv6=1 net.ipv6.conf.default.disable_ipv6=1
	else
		note "IPv6 выключен в ядре"
	fi
	check "IPv6 нет" not has_ipv6
	fresh_install CDN_PORT=$PORT || return
	basic
	crash cdn.service
	check "После падения Xray всё поднялось" wait_for 40 cdn status
	check "cdn check: код 0" cdn_check
}

peak_mb() { awk '{ print int($1 / 1048576) }' "/sys/fs/cgroup/system.slice/${1:-cdn}.service/memory.peak" 2>/dev/null || echo "?"; }
rss_mb() { awk '/^VmRSS/ { print int($2 / 1024) }' "/proc/$(prop cdn.service MainPID)/status" 2>/dev/null; }

scenario_ram512() {
	local mb
	mb=$(awk '/^MemTotal/ { print int($2 / 1024) }' /proc/meminfo)
	if [ -r /sys/fs/cgroup/memory.max ] && [[ $(cat /sys/fs/cgroup/memory.max) =~ ^[0-9]+$ ]]; then
		mb=$(($(cat /sys/fs/cgroup/memory.max) / 1048576))
	fi
	if [ "$mb" -gt 600 ]; then
		skip "512 МБ памяти" "у системы $mb МБ, нужна машина с меньшей памятью"
		return
	fi
	note "памяти $mb МБ, около 200 из них занимает сама проверка: край, телефон и сайт"
	fresh_install CDN_PORT=$PORT || return
	basic
	part_load
	# здесь памяти на всех может не хватить: важно, что сервер поднимается сам
	check "После перегрузки всё поднялось само" wait_for 60 cdn status
	note "перезапусков Xray: $(prop cdn.service NRestarts)"
	check "Туннель работает после перегрузки" tunnel_up 60
	check "cdn check: код 0" cdn_check
	client_stop
}

# Обещанный минимум это 1 ГБ. Сама проверка тоже занимает память, поэтому машина больше, а установка и
# службы видят 1 ГБ: у них свой /proc/meminfo
one_gb_install() {
	local u
	sed -E 's/^(MemTotal: +)[0-9]+/\1977920/' /proc/meminfo >"$T/meminfo"
	for u in cdn cdn-web; do
		mkdir -p /run/systemd/system/$u.service.d
		printf '[Service]\nBindReadOnlyPaths=%s:/proc/meminfo\n' "$T/meminfo" >/run/systemd/system/$u.service.d/cdn-test.conf
	done
	# shellcheck disable=SC2016
	WRAP=(unshare -m sh -c 'mount --bind "$0" /proc/meminfo && exec "$@"' "$T/meminfo")
	fresh_install CDN_PORT=$PORT
	local rc=$?
	WRAP=()
	[ $rc = 0 ] || return 1
	check "Ограничения служб и память под куски отправки как на 1 ГБ" limits_fit 977920
}
# limits_fit КБ: службы рассчитаны на столько памяти
limits_fit() {
	local max hold
	max=$(prop cdn.service MemoryMax)
	# shellcheck disable=SC2016
	hold=$(sed -n 's/.*set \$cdn_hold \([0-9]*\);.*/\1/p' /run/cdn-web/nginx.conf | head -n 1)
	echo "Xray до $((max / 1048576)) МБ, куски до $((${hold:-0} / 1048576)) МБ, nginx до $(($(prop cdn-web.service MemoryMax) / 1048576)) МБ"
	[ "$(prop cdn-web.service MemoryMax)" -le $(($1 * 1024 * 35 / 100)) ] || return 1
	[ "$max" -lt $(($1 * 1024 * 7 / 10)) ] && [ "$max" -gt $(($1 * 1024 * 4 / 10)) ] && [ "${hold:-0}" = $(($1 * 1024 / 6)) ]
}
# настоящая память машины вместо подставленной
real_memory_install() {
	rm -rf /run/systemd/system/cdn{,-web}.service.d
	systemctl daemon-reload
	run_install && systemctl restart cdn && wait_for 20 both_active && limits_fit "$(awk '/^MemTotal/ { print $2 }' /proc/meminfo)"
}

# peaks_reset, peaks_note: наибольшая память каждой службы, без кэша файлов, и сколько раз она упёрлась в предел
peaks_reset() { PEAK_ALL=0 PEAK_XRAY=0 PEAK_WEB=0; }
peaks_reset
peaks_note() {
	local x w
	x=$(unit_mb cdn) w=$(unit_mb cdn-web)
	[ "$x" -le "$PEAK_XRAY" ] || PEAK_XRAY=$x
	[ "$w" -le "$PEAK_WEB" ] || PEAK_WEB=$w
	[ $((x + w)) -le "$PEAK_ALL" ] || PEAK_ALL=$((x + w))
}
unit_mb() { awk '$1 ~ /^(anon|shmem|sock|kernel)$/ { s += $2 } END { print int(s / 1048576) }' "/sys/fs/cgroup/system.slice/$1.service/memory.stat" 2>/dev/null || echo 0; }
events() { awk '$1 ~ /^(max|oom_kill)$/ { printf "%s %s ", $1, $2 }' "/sys/fs/cgroup/system.slice/$1.service/memory.events" 2>/dev/null; }
peaks() {
	echo "память служб вместе до $PEAK_ALL МБ, Xray до $PEAK_XRAY из $(($(prop cdn.service MemoryMax) / 1048576)), nginx до $PEAK_WEB из" \
		"$(($(prop cdn-web.service MemoryMax) / 1048576)); упирались в предел: Xray $(events cdn), nginx $(events cdn-web)"
}
# limits_check НАЗВАНИЕ КОМАНДА: проверка, у которой есть смысл, только если видна память служб.
# В контейнере с Debian 12 её нет, и пределы там не действуют
limits_check() {
	if [ "$PEAK_ALL" = 0 ]; then skip "$1" "память служб здесь не видна, пределы ничего не доказывают"; return; fi
	check "$@"
}
memory_fits() { echo "память служб вместе до $PEAK_ALL МБ"; [ "$PEAK_ALL" -le "${1:-600}" ]; }
# на обычной нагрузке nginx не подходит к своему пределу ближе чем на пятую часть: с ним рвутся все соединения
web_has_room() {
	echo "nginx до $PEAK_WEB МБ, предел $(($(prop cdn-web.service MemoryMax) / 1048576)) МБ"
	[ $((PEAK_WEB * 1048576 * 10)) -lt $(($(prop cdn-web.service MemoryMax) * 8)) ]
}
same_services() { [ "$(prop cdn.service MainPID) $(prop cdn-web.service MainPID)" = "$1" ] || { echo "служба перезапущена"; return 1; }; }

scenario_slow() {
	local core pids try
	one_gb_install || return
	basic
	section "Получатель медленнее телефона"
	for core in $CORE_OLD $CORE_NEW; do
		check "Xray $core: соединился" start_json "$core" || continue
		# обрыв случается не каждый раз, поэтому одной удачи мало
		for try in 1 2 3 4 5; do
			check "Xray $core: 40 МБ получателю, который читает 600 КБ/с, раз $try из 5" slow_dest_ok 40 600
		done
	done

	section "Край теряет соединения с сервером, в которых кусок отправки уже получил 200 и ждёт"
	edge_fault drop-held on
	for core in $CORE_OLD $CORE_NEW; do
		check "Xray $core: соединился" start_json "$core" || continue
		check "Xray $core: 40 МБ получателю, который читает 600 КБ/с, дошли" dropped_ok
	done
	edge_fault off

	section "Край теряет соединения, в которые кусок только что ушёл, и сам повторяет его на другом"
	edge_fault drop-held fresh
	for core in $CORE_OLD $CORE_NEW; do
		check "Xray $core: соединился" start_json "$core" || continue
		check "Xray $core: 40 МБ получателю, который читает 600 КБ/с, дошли" dropped_ok
	done
	edge_fault off

	section "20 отправок по 40 МБ получателям, которые читают 100 КБ/с"
	for core in $CORE_OLD $CORE_NEW; do
		check "Xray $core: соединился" start_json "$core" || continue
		pids="$(prop cdn.service MainPID) $(prop cdn-web.service MainPID)"
		many_slow
		note "Xray $core: $(peaks); других запросов не прошло $MANY_LOST из $MANY_ALL; отправок дожило до конца $MANY_ALIVE из 20"
		limits_check "Xray $core: память служб не больше 600 МБ" memory_fits
		limits_check "Xray $core: у nginx есть запас до предела" web_has_room
		check "Xray $core: все другие запросы прошли" test "$MANY_LOST" = 0
		check "Xray $core: службы не перезапускались" same_services "$pids"
		check "Xray $core: после этого обычная отправка 20 МБ проходит" up_ok 20
		check "Xray $core: и отправка медленному получателю тоже" slow_dest_ok 5 200
	done
	client_stop
	limits_check "Нехватки памяти у служб не было" no_oom
	check "cdn check: код 0" cdn_check
}

scenario_overload() {
	local core pids
	one_gb_install || return
	basic
	section "Отправки обрываются и начинаются снова, пока не займут всю отведённую им память"
	for core in $CORE_OLD $CORE_NEW; do
		check "Xray $core: соединился" start_json "$core" || continue
		check "Xray $core: другой телефон соединился" other_start "$core" || continue
		pids="$(prop cdn.service MainPID) $(prop cdn-web.service MainPID)"
		check "Xray $core: 20 отправок по 0,5 МБ/с дошли до предела памяти" limit_full 500k
		after_load "20 отправок по 0,5 МБ/с"
		check "Xray $core: 20 отправок по 0,5 МБ/с: у другого телефона прошло всё" none_lost "$OTHER_LOST" "$OTHER_ALL"
		check "Xray $core: 20 программ пишут по 4 КБ, 0,5 МБ/с: нагрузка создана" small_full 8
		after_load "20 программ по 4 КБ, 0,5 МБ/с"
		check "Xray $core: 20 программ пишут по 4 КБ, 1 МБ/с: нагрузка создана" small_full 4
		after_load "20 программ по 4 КБ, 1 МБ/с"
		check "Xray $core: службы не перезапускались" same_services "$pids"
	done
	client_stop
	limits_check "Нехватки памяти у служб не было" no_oom
	check "cdn check: код 0" cdn_check

	section "Нагрузка, которой в жизни не бывает: 20 отправок по 2 МБ/с, оборванные сразу начинаются снова"
	for core in $CORE_OLD $CORE_NEW; do
		check "Xray $core: соединился" start_json "$core" || continue
		check "Xray $core: сервер всё время отвечает по SSH" reachable_under_load
		note "$(cat "$T/load.txt")"
		check "Xray $core: через 30 с туннель снова работает" tunnel_up 30
	done
	client_stop
	limits_check "Кроме этих двух служб, система никого не убила" only_ours_killed
	check "cdn check: код 0" cdn_check
}

# Клиент открывает четыре соединения и дальше выбирает из них. В «slow» отправка рвалась, когда ей
# доставалось соединение, по которому несколько минут ничего не шло
scenario_idle() {
	local core try
	fresh_install CDN_PORT=$PORT || return
	basic
	for core in $CORE_OLD $CORE_NEW; do
		check "Xray $core: соединился" start_json "$core" || continue
		for try in 1 2; do
			check "Xray $core: маленькие запросы по всем соединениям" parallel_ok 12 4
			sleep 240
			check "Xray $core: 40 МБ получателю, который читает 600 КБ/с, после 4 минут простоя, раз $try из 2" slow_dest_ok 40 600
		done
	done
	client_stop
	check "cdn check: код 0" cdn_check
}

# числа для документации: сколько выдерживает одна отправка
scenario_capacity() {
	one_gb_install || return
	basic
	section "Замер: 100 МБ получателю, который читает 600 КБ/с"
	check "Службы запущены заново" clean_restart 977920 && big_slow "1 ГБ"
	client_stop
	check "Службы рассчитаны на всю память машины" real_memory_install && big_slow "2 ГБ"
	client_stop
	check "cdn check: код 0" cdn_check
}
clean_restart() { systemctl restart cdn && wait_for 20 cdn status >/dev/null && limits_fit "$1"; }
# строка ядра «oom-kill:…» называет службу, в которой убит процесс; строку «X invoked oom-killer» смотреть нельзя
only_ours_killed() { ! journalctl -qk --no-pager -b | grep -F 'oom-kill:' | grep -vE 'task_memcg=[^,]*/cdn(-web)?\.service'; }
# ssh_answers: сервер отвечает, даже когда ему тяжело. Где SSH нет, просто запускается программа
ssh_answers() {
	local greet
	if ss -Hltn 'sport = :22' | grep -q .; then
		# shellcheck disable=SC2016
		greet=$(timeout 5 bash -c 'read -r x </dev/tcp/127.0.0.1/22; echo "$x"')
	else
		greet=$(timeout 5 echo SSH)
	fi
	# так отвечает новый OpenSSH адресу, который часто подключается и не входит: сервер жив
	[[ $greet == SSH* || $greet == "Not allowed at this time"* ]]
}
reachable_under_load() {
	local end pid lost=0 all=0 kills
	peaks_reset
	kills=$(journalctl -qk --no-pager -b | grep -c 'Killed process')
	end=$((SECONDS + 30))
	big_pieces $end 2M 0.2 >/dev/null 2>&1 &
	pid=$!
	while [ $SECONDS -lt $end ]; do
		ssh_answers || lost=$((lost + 1))
		all=$((all + 1))
		peaks_note
		sleep 0.5
	done
	wait $pid
	kills=$(($(journalctl -qk --no-pager -b | grep -c 'Killed process') - kills))
	echo "$(peaks); убито процессов: $kills; без ответа SSH $lost из $all" | tee "$T/load.txt"
	[ "$lost" = 0 ]
}

# under_load ЧТО-ГРУЗИТ: 30 секунд нагрузки, а рядом маленькие запросы и скачивания новыми соединениями,
# отдельно у самого отправителя и у другого телефона. Сколько не прошло: OWN_LOST из OWN_ALL, OTHER_LOST
# из OTHER_ALL, SSH не ответил: SSH_LOST из SSH_ALL. Что из этого ошибка, решает вызвавший
under_load() { # under_load ЧТО-ГРУЗИТ [параметры]
	local pid own two end load=$1
	shift
	OWN_LOST=0 OWN_ALL=0 OTHER_LOST=0 OTHER_ALL=0 SSH_LOST=0 SSH_ALL=0
	edge_mark
	peaks_reset
	rm -f "$T/own.count" "$T/other.count"
	end=$((SECONDS + 30))
	"$load" $end "$@" >/dev/null 2>&1 &
	pid=$!
	load_probes $end "$T/own.count" >"$T/own.txt" 2>&1 &
	own=$!
	DOWN_OUT=$T/down.other other load_probes $end "$T/other.count" >"$T/other.txt" 2>&1 &
	two=$!
	while [ $SECONDS -lt $end ]; do
		ssh_answers || SSH_LOST=$((SSH_LOST + 1))
		SSH_ALL=$((SSH_ALL + 1))
		peaks_note
		sleep 0.5
	done
	wait $pid $own $two
	read -r OWN_LOST OWN_ALL <"$T/own.count"
	read -r OTHER_LOST OTHER_ALL <"$T/other.count"
	sed 's/^/у отправителя: /' "$T/own.txt"
	sed 's/^/у другого телефона: /' "$T/other.txt"
	[ "$OTHER_ALL" -ge 10 ] || { echo "запросов рядом с нагрузкой всего $OTHER_ALL: проверка ничего не доказала"; return 1; }
}
load_probes() { # load_probes ДО-КОГДА ФАЙЛ-СЧЁТЧИК
	local lost=0 all=0 out
	echo "0 0" >"$2"
	while [ $SECONDS -lt "$1" ]; do
		tunnel_ok 10 || { lost=$((lost + 1)); echo "не прошёл маленький запрос"; }
		out=$(down_ok 1 20 2>&1) || { lost=$((lost + 1)); echo "не прошло скачивание 1 МБ: $out"; }
		all=$((all + 2))
		echo "$lost $all" >"$2"
		sleep 0.5
	done
}
# after_load НАГРУЗКА: что обязано быть верно после любой из них, и числа, которые ошибкой не считаются
after_load() {
	check "Xray $core: $1: сервер всё время отвечал по SSH" none_lost "$SSH_LOST" "$SSH_ALL"
	check "Xray $core: $1: после неё туннель работает не позже чем через 30 с" tunnel_up 30
	# под перегрузкой службы берут больше, но системе на 1 ГБ должно остаться хотя бы 150 МБ
	limits_check "Xray $core: $1: память служб вместе не больше 800 МБ" memory_fits 800
	note "Только числа, не ошибка: не прошло у отправителя $OWN_LOST из $OWN_ALL, у другого телефона $OTHER_LOST из $OTHER_ALL; $(peaks)"
}
edge_since() { tail -n +$((EDGE_LINE + 1)) "$EDGE/access.log"; }

# двадцать отправок получателям, которые почти не читают; оборвалась, начинается заново
big_pieces() { # big_pieces ДО-КОГДА СКОРОСТЬ ПАУЗА
	local pids=()
	for _ in $(seq 20); do
		(while [ $SECONDS -lt "$1" ]; do
			tcurl -m $(($1 - SECONDS + 1)) --limit-rate "$2" -T "$T/target/files/f40" -H 'Expect:' -o /dev/null "http://$PUB:$SPORT/10/-"
			sleep "$3"
		done) &
		pids+=($!)
	done
	wait "${pids[@]}"
}
limit_full() {
	local refused
	under_load big_pieces "$1" 1 || return
	refused=$(edge_since | awk '$2 == 502 && $9 > 16000' | wc -l)
	echo "сервер отказал кускам отправки: $refused"
	[ "$refused" -gt 0 ] || { echo "предел памяти не достигнут: проверка ничего не доказала"; return 1; }
}

# двадцать программ пишут порциями по 4 КБ, получатель читает 100 КБ/с
small_pieces() { # small_pieces ДО-КОГДА МИЛЛИСЕКУНД-МЕЖДУ-ПОРЦИЯМИ
	# shellcheck disable=SC2016
	phone perl -e '
		use Socket;
		my ($ip, $port, $sec, $ms) = @ARGV;
		$SIG{PIPE} = "IGNORE";
		my $end = time + $sec;
		for (1 .. 20) {
			next if fork;
			while (time < $end) {
				socket(my $s, PF_INET, SOCK_STREAM, 0) or die;
				setsockopt($s, IPPROTO_TCP, 1, 1);
				my $ok = connect($s, sockaddr_in(10808, inet_aton("127.0.0.1")));
				my $x;
				$ok &&= syswrite($s, "\5\1\0") && sysread($s, $x, 2);
				$ok &&= syswrite($s, "\5\1\0\1" . inet_aton($ip) . pack("n", $port)) && sysread($s, $x, 10);
				$ok &&= syswrite($s, "PUT /100/- HTTP/1.1\r\nHost: $ip\r\nContent-Length: 1000000000\r\n\r\n");
				while ($ok && time < $end) {
					alarm($end - time + 1);
					$ok = syswrite($s, "x" x 4096);
					select(undef, undef, undef, $ms / 1000);
				}
				sleep 1;
			}
			exit;
		}
		1 while wait > 0;' "$PUB" $SPORT $(($1 - SECONDS)) "$2"
}
small_full() {
	local small
	under_load small_pieces "$1" || return
	small=$(edge_since | awk '$9 > 3000 && $9 < 16000' | wc -l)
	echo "маленьких кусков отправки: $small, из них сервер отказал $(edge_since | awk '$2 == 502 && $9 < 16000' | wc -l)"
	[ "$small" -gt 2000 ] || { echo "маленьких кусков слишком мало: проверка ничего не доказала"; return 1; }
}

dropped_ok() {
	local rc n
	n=$(wc -l <"$EDGE/dropped")
	slow_dest_ok 40 600
	rc=$?
	n=$(($(wc -l <"$EDGE/dropped") - n))
	echo "край оборвал соединений: $n"
	[ $rc = 0 ] || return $rc
	[ $n -ge 10 ] || { echo "слишком мало: проверка ничего не доказала"; return 1; }
}

# Скорость отправки ограничена, как у телефона: без этого по местной сети всё пришло бы сразу
slow_dest_ok() { # slow_dest_ok МЕГАБАЙТ КБ-в-секунду
	local name=slow-$RANDOM code t=$SECONDS line info
	line=$(wc -l <"$EDGE/access.log") info=$(wc -l <"$EDGE/info.log")
	code=$(tcurl -m 240 --limit-rate 2500k -T "$T/target/files/f$1" -H 'Expect:' -o /dev/null \
		-w '%{http_code}' "http://$PUB:$SPORT/$2/$name") || {
		echo "отправка оборвалась через $((SECONDS - t)) с, дошло $(stat -c %s "$T/target/up/$name" 2>/dev/null) байт"
		sleep 5 # открытых запросов в журнале края ещё нет
		echo "в журнале края нет кусков: $(lost_pieces "$line")"
		tail -n +$((info + 1)) "$EDGE/info.log" | grep -v 'prematurely closed' | sed 's/, client: .*//' | head -n 6
		return 1
	}
	[ "$code" = 201 ] || { echo "получатель ответил $code"; return 1; }
	[ $((SECONDS - t)) -ge $(($1 * 800 / $2)) ] || { echo "получатель читал слишком быстро: проверка ничего не доказала"; return 1; }
	cmp "$T/target/up/$name" "$T/target/files/f$1" && rm -f "$T/target/up/$name"
}

# lost_pieces СТРОКА: каких номеров нет у самой длинной отправки в журнале края после этой строки
lost_pieces() {
	tail -n +$(($1 + 1)) "$EDGE/access.log" | awk '
		{ n = split($4, p, "/"); s = p[n - 1] }
		p[n] ~ /^[0-9]+$/ { count[s]++; seen[s, p[n] + 0]; if (p[n] + 0 > last[s]) last[s] = p[n] + 0 }
		END {
			for (s in count) if (count[s] > count[best]) best = s
			for (i = 0; i < last[best]; i++) if (!((best, i) in seen)) { if (lost++ < 10) printf "%d ", i }
			printf "(всего %d из %d)\n", lost, last[best] + 1
		}'
}

# big_slow: не проверка, а число для документации: сколько выдерживает одна отправка
big_slow() { # big_slow ПАМЯТЬ
	local pid t name=big-$RANDOM result
	start_json "$CORE_NEW" || { note "клиент не соединился"; return; }
	[ -s "$T/target/files/f100r" ] || head -c 100000000 /dev/urandom >"$T/target/files/f100r"
	peaks_reset
	t=$SECONDS
	tcurl -m 300 --limit-rate 2500k -T "$T/target/files/f100r" -H 'Expect:' -o /dev/null -w '%{http_code} %{size_upload}' \
		"http://$PUB:$SPORT/600/$name" >"$T/big.out" 2>/dev/null &
	pid=$!
	while kill -0 $pid 2>/dev/null; do
		peaks_note
		sleep 1
	done
	if wait $pid && cmp -s "$T/target/up/$name" "$T/target/files/f100r"; then result="дошла целиком"; else result="оборвалась"; fi
	note "память $1: $result за $((SECONDS - t)) с; клиент отдал $(awk '{ print int($2 / 1000000) }' "$T/big.out") МБ, получатель принял $(($(stat -c %s "$T/target/up/$name" 2>/dev/null || echo 0) / 1000000)) МБ; $(peaks)"
	rm -f "$T/target/files/f100r" "$T/target/up/$name"
}

many_slow() {
	local pids=() end p
	MANY_LOST=0 MANY_ALL=0 MANY_ALIVE=0
	peaks_reset
	for _ in $(seq 20); do
		tcurl -m 60 --limit-rate 500k -T "$T/target/files/f40" -H 'Expect:' -o /dev/null "http://$PUB:$SPORT/100/-" >/dev/null 2>&1 &
		pids+=($!)
	done
	end=$((SECONDS + 58))
	while [ $SECONDS -lt $end ]; do
		tunnel_ok 10 >/dev/null 2>&1 || MANY_LOST=$((MANY_LOST + 1))
		MANY_ALL=$((MANY_ALL + 1))
		peaks_note
		sleep 1
	done
	for p in "${pids[@]}"; do kill -0 "$p" 2>/dev/null && MANY_ALIVE=$((MANY_ALIVE + 1)); done
	wait "${pids[@]}"
}

part_load() {
	local web pids=() i
	check "Клиент подключён" start_json "$CORE_NEW" || return
	check "400 запросов, по 100 сразу" parallel_ok 400 100
	check "Четыре скачивания по 20 МБ сразу" four_downloads
	note "Xray занимает $(rss_mb) МБ"
	web=$(prop cdn-web.service MainPID)
	truncate -s 400000000 "$T/target/files/f400"
	for i in 1 2 3; do
		tcurl -m 30 --limit-rate 3M -T "$T/target/files/f400" -H 'Expect:' -o /dev/null "http://$PUB:$TPORT/slow70/big-$i" >/dev/null 2>&1 &
		pids+=($!)
	done
	wait "${pids[@]}"
	note "После трёх отправок по 400 МБ молчащему получателю Xray занимает $(rss_mb) МБ"
	# оборванные отправки обязаны вернуть память
	for _ in 1 2 3 4 5; do
		pids=()
		for i in 1 2 3 4; do
			tcurl -m 7 -T "$T/target/files/f20" -H 'Expect:' -o /dev/null "http://$PUB:$TPORT/slow70/small-$i" >/dev/null 2>&1 &
			pids+=($!)
		done
		wait "${pids[@]}"
	done
	note "После двадцати оборванных отправок Xray занимает $(rss_mb) МБ. Вместе с буферами ядра наибольшее $(peak_mb) МБ из $(($(prop cdn.service MemoryMax) / 1048576)), nginx $(peak_mb cdn-web) МБ"
	check "nginx не падал" test "$(prop cdn-web.service NRestarts)" = 0
	[ "$(prop cdn-web.service MainPID)" = "$web" ] || note "nginx перезапускался вместе с Xray"
	rm -f "$T/target/files/f400" "$T"/target/up/{big,small}-*
}
four_downloads() {
	local i pids=() rc=0
	for i in 1 2 3 4; do
		tcurl -m 120 -o "$T/d$i" "http://$PUB:$TPORT/f20" &
		pids+=($!)
	done
	for i in 0 1 2 3; do wait "${pids[$i]}" && cmp "$T/d$((i + 1))" "$T/target/files/f20" || rc=1; done
	rm -f "$T"/d[1-4]
	return $rc
}
# в контейнере журнала ядра нет, но systemd пишет о том же в журнал службы
no_oom() {
	! journalctl -qk --no-pager -b | grep -iE 'oom-kill' | grep -E '/cdn(-web)?\.service' &&
		! journalctl -q --no-pager -b -u cdn -u cdn-web | grep 'killed by the OOM killer'
}

scenario_dpkglock() {
	local hold=45 t=$SECONDS second
	# та же блокировка, что держит unattended-upgrades: fcntl, а не flock
	perl -e 'use Fcntl; my @f; for (@ARGV) { open(my $h, ">>", $_) or die; push @f, $h;
		my $l = pack("s s x4 q q i x4", F_WRLCK, 0, 0, 0, 0); fcntl($h, F_SETLKW, $l) or die "lock $_: $!"; }
		$| = 1; print "locked\n"; sleep '$hold';' /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock /var/lib/apt/lists/lock >"$T/lock" &
	check "dpkg занят другой программой" wait_for 10 grep -q locked "$T/lock"
	check "apt-get действительно не может работать" apt_locked
	rm -f "$T/install.log"
	second_installer &
	second=$!
	fresh_install CDN_PORT=$PORT || return
	wait $second
	check "Через $(cat "$T/wait.shown") с сказано, чего ждём" test "$(cat "$T/wait.shown")" -le 20
	check "Второй запуск во время установки сразу остановился с объяснением" second_refused "$T/second.log"
	check "Удаление во время установки тоже" second_refused "$T/third.log"
	check "Установка дождалась освобождения" test $((SECONDS - t)) -ge $((hold - 2))
	basic
}

second_installer() {
	local t=$SECONDS
	echo 999 >"$T/wait.shown"
	wait_for 40 grep -qsF 'Жду, пока система закончит свои обновления' "$T/install.log" && echo $((SECONDS - t)) >"$T/wait.shown"
	CDN_HOST="$EDGE_NAME" CDN_PORT=$PORT setsid -w timeout 25 bash "$REPO/install/install.sh" </dev/null >"$T/second.log" 2>&1
	echo "код $?" >>"$T/second.log"
	setsid -w timeout 25 bash "$REPO/install/install.sh" --uninstall </dev/null >"$T/third.log" 2>&1
	echo "код $?" >>"$T/third.log"
}
second_refused() {
	cat "$1"
	grep -q 'уже идёт' "$1" && grep -qx 'код 1' "$1"
}
apt_locked() {
	apt-get install -y nginx >"$T/apt.log" 2>&1
	cat "$T/apt.log"
	grep -qi 'could not get lock' "$T/apt.log"
}

scenario_emptylists() {
	rm -rf /var/lib/apt/lists/*
	apt-get clean
	check "Списки пакетов пусты" not sh -c 'apt-cache show nginx >/dev/null 2>&1'
	fresh_install CDN_PORT=$PORT || return
	basic
}

scenario_interactive() {
	check "Прерывание на первом вопросе (Ctrl+C): установка остановилась" not installer_pty '^C'
	check "После прерывания служба не запущена" not active cdn.service
	check "Установка: адрес, дальше только Enter" installer_pty "$EDGE_NAME" || { failed "Журнал установки" "$T/install.log"; return; }
	note "ответов понадобилось: $PTY_ANSWERS"
	secrets_learn
	tr -d '\r' <"$T/install.log" >"$T/install.txt"
	INSTALL_LOG=$T/install.txt
	check "Спросил все настройки XHTTP" all_prompts
	check "Ссылка и QR-код в конце вывода" install_ends_with_link
	check "Вывод без секретов, кроме ссылки" no_leak_in_output
	basic
	sub_flat >"$T/flat.asked"
	cdn set --default >/dev/null 2>&1
	sub_flat >"$T/flat.default"
	check "Enter оставил значения по умолчанию" cmp "$T/flat.asked" "$T/flat.default"
	check "--reconfigure: одни Enter оставляют адрес и ссылку" reconfigure_enter
	check "--reconfigure с новым значением: оно в подписке, сказано обновить её в приложении" reconfigure_change
}
reconfigure_change() {
	pty_run "$T/again.log" "env -u CDN_HOST CDN_XRAY_ZIP=$(xray_zip $CORE_NEW) bash $REPO/install/install.sh --reconfigure" "" 50000-55000 || return 1
	sub_has '"scMaxEachPostBytes":"50000-55000"' || return 1
	tr -d '\r' <"$T/again.log" >"$T/again.txt"
	grep -qE '[Оо]бнов.*подписк|[Пп]одписк.*обнов' "$T/again.txt" || { grep -v '^https' "$T/again.txt" | grep -vE '[█▀▄]' | tail -n 15; echo "не сказано обновить подписку"; return 1; }
}
all_prompts() { # maxConnections и maxConcurrency вместе не работают: спрашивают одно или оба
	local s
	grep -qE 'xmux\.maxCon(nections|currency)' "$T/install.txt" || { echo "нет вопроса про число соединений"; return 1; }
	for s in $SETTINGS; do
		case $s in xmux.maxConnections | xmux.maxConcurrency) continue ;; esac
		grep -qF "$s" "$T/install.txt" || { echo "нет вопроса про $s"; return 1; }
	done
}
no_leak_in_output() { grep -vE '^https://' "$T/install.txt" >"$T/install.rest"; no_leak "$T/install.rest"; }
reconfigure_enter() {
	local url
	url=$(sub_url)
	pty_run "$T/again.txt" "env -u CDN_HOST CDN_XRAY_ZIP=$(xray_zip $CORE_NEW) bash $REPO/install/install.sh --reconfigure" || return 1
	[ "$(sub_url)" = "$url" ]
}

scenario_wronghost() {
	# shellcheck disable=SC2016
	local wrong=("" "   " "203.0.113.7" "https://203.0.113.7/" "https://" "/path/only" "top123" "-bad-.example.com"
		"top123..mwscdn.ru" "пример" "top123.mwscdn.ru:8443" 'top$(id).mwscdn.ru' "[::1]")
	local shown host=${EDGE_NAME^^}
	check "Первая установка с maxConnections и maxConcurrency вместе: отказ" fresh_both_refused
	check "Неверные адреса переспрашиваются, верный принят в виде «  https://${host}./  »" \
		installer_pty "${wrong[@]}" "  https://${host}./  " || { failed "Журнал установки" "$T/install.log"; return; }
	secrets_learn
	check "Адрес приведён к обычному виду" link_line_ok
	shown=$(tr -d '\r' <"$T/install.log" | grep -ciE 'не подходит|[✗!] ')
	check "На каждый неверный адрес есть объяснение" test "$shown" -ge ${#wrong[@]}
	basic
	check "Неверный CDN_HOST без терминала: отказ с объяснением" bad_env_host
	basic
}
fresh_both_refused() {
	if run_install CDN_HOST="$EDGE_NAME" CDN_PORT=$PORT XMUX_MAX_CONNECTIONS=2 XMUX_MAX_CONCURRENCY=8; then
		echo "код 0"
		# дальше сценарию нужна система без настроек
		run_install -- --uninstall
		rm -rf /etc/cdn
		return 1
	fi
	[ ! -e "$ENV_FILE" ] || { echo "настройки записаны"; return 1; }
	! active cdn.service && names_both "$INSTALL_LOG"
}
bad_env_host() {
	! run_install CDN_HOST=203.0.113.7 -- --reconfigure && grep -qE '✗' "$INSTALL_LOG" && [ "$(sub_url | cut -d/ -f3)" = "$EDGE_NAME" ]
}

scenario_cdndown() {
	edge_fault origin-down on
	fresh_install CDN_PORT=$PORT || return
	check "О неработающем CDN предупредили" grep -qE '[✗!] .*' "$INSTALL_LOG"
	check "Ссылка и QR-код выданы" install_ends_with_link
	edge_fault off
	basic
	run_install -- --uninstall
	rm -rf /etc/cdn
	edge_fault origin-down on
	check "С вопросами: отказ повторять проверку (n) не мешает установке" installer_skip_check
	secrets_learn
	edge_fault off
	basic

	section "Ctrl+C, когда сервер уже запущен"
	run_install -- --uninstall
	rm -rf /etc/cdn
	edge_fault origin-silent on
	PTY_BREAK="Сервер запущен"
	check "Пока CDN молчит: сказано, что сервер работает, временных папок нет" interrupted_ok "$EDGE_NAME"
	edge_fault off
	secrets_learn
	basic
	# с такой задержкой проверка туннеля точно ещё идёт
	edge_fault latency 1500
	PTY_BREAK="Подписка открывается"
	check "Во время проверки туннеля: то же самое, клиент проверки закрыт" interrupted_ok "" --reconfigure
	PTY_BREAK=""
	edge_fault off
	edge_fault origin-down on
	PTY_NAMED=(["проверить ещё раз"]='^C')
	check "На вопросе «проверить ещё раз»: то же самое" interrupted_ok "" --reconfigure
	PTY_NAMED=(["проверить ещё раз"]='^C')
	check "Пока одно окно ждёт на этом вопросе, вторая установка проходит" waiting_window_ok
	PTY_NAMED=()
	edge_fault off
	basic
}
# забытое окно не держит замок: вторая установка идёт, пока первая ждёт ответа
waiting_window_ok() {
	local rc
	SECOND_RC=""
	PTY_HOOK=second_install
	interrupted_ok "" --reconfigure
	rc=$?
	PTY_HOOK=""
	[ -n "$SECOND_RC" ] || { echo "вопроса не было: проверка ничего не доказала"; return 1; }
	[ "$SECOND_RC" = 0 ] || { echo "вторая установка: код $SECOND_RC"; tail -n 5 "$T/second.log"; return 1; }
	return $rc
}
second_install() {
	run_install
	SECOND_RC=$?
	cp "$INSTALL_LOG" "$T/second.log"
}
interrupted_ok() { # interrupted_ok АДРЕС [ключ установщика]
	local rc text=$T/broken.txt
	PTY_LIMIT=300 pty_run "$T/broken.log" "env -u CDN_HOST CDN_PORT=$PORT CDN_XRAY_ZIP=$(xray_zip $CORE_NEW) bash $REPO/install/install.sh ${2:-}" "$1"
	rc=$?
	tr -d '\r' <"$T/broken.log" | grep -v '^https' >"$text"
	tail -n 6 "$text"
	[ $rc != 0 ] || { echo "код 0: прервать не удалось"; return 1; }
	grep -qF 'Сервер уже работает. Ссылка: cdn link, проверка: cdn check' "$text" || { echo "нет последней строки про работающий сервер"; return 1; }
	! grep -qF 'Установка не завершена' "$text" || { echo "сказано, что установка не завершена"; return 1; }
	sleep 1
	! compgen -G '/run/cdn-check.*' && ! compgen -G '/opt/cdn/.new.*' && ! pgrep -f 'xray run -c /run/cdn-check'
}
# адрес, Enter на каждую настройку, а на вопрос о повторе проверки n
installer_skip_check() {
	local answers=("$EDGE_NAME") _s
	for _s in $SETTINGS; do answers+=(""); done
	# maxConnections не спрашивают, поэтому Enter на одну настройку меньше
	unset 'answers[-1]'
	PTY_LIMIT=400 installer_pty "${answers[@]}" n
}

# start_install: установка в своей группе процессов, номер группы в INSTALL_PID
start_install() {
	CDN_HOST="$EDGE_NAME" CDN_PORT=$PORT CDN_XRAY_ZIP="$(xray_zip $CORE_NEW)" \
		setsid bash "$REPO/install/install.sh" </dev/null >"$T/abort.log" 2>&1 &
	INSTALL_PID=$!
}
masked() { [ -L /etc/systemd/system/nginx.service ]; }

scenario_aborted() {
	local t rc
	system_snapshot "$T/before"
	for t in 1 3 5 7 9 12 15; do
		start_install
		sleep $t
		# обрыв SSH: сигнал получает вся группа процессов, вместе с apt и dpkg
		kill -HUP -- "-$INSTALL_PID" 2>/dev/null
		wait "$INSTALL_PID"
		rc=$?
		check "Обрыв на $t-й секунде (код $rc): маска nginx.service не осталась" not masked
	done
	check "nginx из пакета не запущен и не включён" no_distro_nginx
	fresh_install CDN_PORT=$PORT || return
	basic
	check "Ссылка vless:// и подписка согласованы" sub_is_base64
	run_install -- --uninstall
	check "После удаления файлов не осталось, кроме /etc/cdn и пакетов" nothing_left

	section "Питание пропало, пока ставились пакеты"
	for t in 0 0.5 1 1.5 2 3 5; do
		apt-get -y -qq purge 'nginx*' 'libnginx-mod*' >"$T/apt.log" 2>&1
		apt-get -y -qq --purge autoremove >>"$T/apt.log" 2>&1
		start_install
		for _ in $(seq 600); do masked && break; sleep 0.1; done
		check "Установка дошла до пакетов" masked || return
		sleep "$t"
		kill -KILL -- "-$INSTALL_PID"
		wait "$INSTALL_PID" 2>/dev/null
		# у dpkg своя группа процессов
		pkill -KILL -x 'dpkg|apt-get'
		note "остановлено через $t с, nginx: $(dpkg-query -W -f '${db:Status-Status}' nginx 2>/dev/null || echo не установлен); не настроено пакетов: $(dpkg -l | grep -cE '^i[UFHW]')"
		check "Обрыв через $t с после начала: повторная установка прошла" run_install CDN_HOST="$EDGE_NAME" CDN_PORT=$PORT ||
			{ failed "Журнал установки" "$INSTALL_LOG"; return; }
		secrets_learn
		check "Службы работают, nginx из пакета не запущен" clean_after_loss
		run_install -- --uninstall
		check "После удаления маска nginx.service не осталась" not masked
	done
	fresh_install CDN_PORT=$PORT || return
	basic
	run_install -- --uninstall

	section "Пакет nginx распакован, но не настроен"
	check "Такое состояние получилось" half_unpacked || return
	watch_port80
	fresh_install CDN_PORT=$PORT || return
	check "nginx из пакета ни разу не занял порт 80" port80_never
	check "Маски нет, nginx из пакета не запущен и не включён" clean_nginx
	basic
	run_install -- --uninstall
	check "То же состояние ещё раз" half_unpacked || return
	watch_port80
	check "Удаление: код 0" run_install -- --uninstall
	check "nginx из пакета ни разу не занял порт 80" port80_never
	check "Маски нет, nginx из пакета не запущен и не включён" clean_nginx

	section "Службу nginx закрыл сам владелец"
	apt-get -y -qq purge 'nginx*' 'libnginx-mod*' >"$T/apt.log" 2>&1
	systemctl mask nginx.service >/dev/null 2>&1
	fresh_install CDN_PORT=$PORT || return
	run_install -- --uninstall
	check "Его маска осталась на месте" masked
}
clean_after_loss() { wait_for 20 cdn status && no_distro_nginx && ! dpkg --audit | grep .; }
clean_nginx() {
	if masked || [ -e /opt/cdn/.nginx-masked ]; then echo "осталась маска или её метка"; return 1; fi
	no_distro_nginx
}
# half_unpacked: ровно то, что остаётся, когда dpkg убит между распаковкой и настройкой
half_unpacked() {
	apt-get -y -qq purge 'nginx*' 'libnginx-mod*' >"$T/apt.log" 2>&1
	apt-get clean
	apt-get -y -qq install --download-only --no-install-recommends nginx >>"$T/apt.log" 2>&1 || { tail -n 5 "$T/apt.log"; return 1; }
	mkdir -p /opt/cdn
	: >/opt/cdn/.nginx-masked
	ln -sfn /dev/null /etc/systemd/system/nginx.service
	dpkg --unpack /var/cache/apt/archives/*.deb >>"$T/apt.log" 2>&1
	dpkg-query -W -f '${db:Status-Status}' nginx | grep -E 'unpacked|half'
}
watch_port80() {
	: >"$T/port80"
	(while [ -e "$T/port80" ]; do
		ss -Hltnp 'sport = :80' >>"$T/port80"
		sleep 0.05
	done) >/dev/null 2>&1 &
}
port80_never() {
	local seen
	seen=$(sort -u "$T/port80")
	rm -f "$T/port80"
	[ -z "$seen" ] || { echo "$seen"; return 1; }
}

scenario_strict() {
	local rc su_env=(env -i PATH=/usr/local/bin:/usr/bin:/bin:/usr/local/games:/usr/games HOME=/root)
	(
		umask 077
		"${su_env[@]}" CDN_HOST="$EDGE_NAME" CDN_PORT=$PORT CDN_XRAY_ZIP="$(xray_zip $CORE_NEW)" \
			setsid -w timeout 900 bash "$REPO/install/install.sh" </dev/null >"$T/install.log" 2>&1
	)
	rc=$?
	INSTALL_LOG=$T/install.log
	check "Установка завершилась успешно" test $rc = 0 || { failed "Журнал установки" "$INSTALL_LOG"; return; }
	secrets_learn
	basic
	check "cdn status работает и там, где в PATH нет sbin" "${su_env[@]}" cdn status
	check "cdn check тоже" "${su_env[@]}" timeout 300 cdn check
	check "cdn set тоже" "${su_env[@]}" cdn set scMaxBufferedPosts=64
	vless_client "$(vless_link)" "$T/vless.json" && part_probes
	check "Права: настройки и ключи закрыты, секретов не видно постороннему" permissions_ok
	(umask 077 && cdn set scMaxBufferedPosts=32 && cdn link --new) >/dev/null 2>&1
	secrets_learn
	check "После cdn set и link --new с umask 077 всё работает" wait_for 30 cdn status
	basic
	check "Удаление там же: код 0" "${su_env[@]}" setsid -w bash "$REPO/install/install.sh" --uninstall
	check "Служб, процессов и порта больше нет" nothing_runs
}

# github_up РЕПОЗИТОРИЙ: имитация github.com с файлами релиза на 127.0.0.2, со всеми переадресациями
github_up() {
	local repo=$1 d=$T/github c=$EDGE/tls name=Xray-linux-64.zip
	[ "$(uname -m)" = aarch64 ] && name=Xray-linux-arm64-v8a.zip
	mkdir -p "$d/assets" "$d/tmp"
	cp "$REPO/install/install.sh" "$REPO/agent/cdn" "$d/assets/"
	cp "$(xray_zip $CORE_NEW)" "$d/assets/$name"
	{
		openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -subj /CN=github.com \
			-keyout "$d/key" -out "$d/csr" &&
			printf 'subjectAltName=DNS:github.com\n' >"$d/ext" &&
			openssl x509 -req -in "$d/csr" -CA "$c/ca.crt" -CAkey "$c/ca.key" -CAcreateserial -days 30 -extfile "$d/ext" -out "$d/crt"
	} >/dev/null 2>&1 || return 1
	cat >"$d/nginx.conf" <<EOF
user root;
worker_processes 1;
pid $d/nginx.pid;
error_log $d/error.log;
events { }
http {
	access_log $d/access.log;
	client_body_temp_path $d/tmp/body;
	proxy_temp_path $d/tmp/proxy;
	fastcgi_temp_path $d/tmp/fcgi;
	uwsgi_temp_path $d/tmp/uwsgi;
	scgi_temp_path $d/tmp/scgi;
	server {
		listen 127.0.0.2:443 ssl;
		ssl_certificate $d/crt;
		ssl_certificate_key $d/key;
		location ~ ^/$repo/releases/latest/download/([a-z.]+)\$ { return 302 /$repo/releases/download/v1/\$1; }
		location ~ ^/($repo/releases/download/v1|XTLS/Xray-core/releases/download/$CORE_NEW)/([A-Za-z0-9._-]+)\$ { return 302 /assets/\$2; }
		location /assets/ { root $d; default_type application/octet-stream; }
		location / { return 404; }
	}
}
EOF
	own_nginx "$d" || return 1
	echo "127.0.0.2 github.com # cdn-test" >>/etc/hosts
	curl -fsSL -o /dev/null "https://github.com/$repo/releases/latest/download/install.sh"
}

# one_command ФАЙЛ-ЖУРНАЛ [ПЕРЕМЕННАЯ=значение ...] [-- ключ]: команда из README без терминала
one_command() {
	local log=$1 vars=()
	shift
	while [ $# -gt 0 ] && [ "$1" != -- ]; do vars+=("$1"); shift; done
	[ "${1:-}" = -- ] && shift
	env -u CDN_HOST -u CDN_XRAY_ZIP "${vars[@]}" setsid -w timeout 900 bash "$T/one.sh" "$@" </dev/null >"$log" 2>&1
}
refuses_with() { # refuses_with СЛОВО...: установка отказалась, объяснила и ничего не запустила
	local w
	if one_command "$T/refuse.txt" CDN_HOST="$EDGE_NAME" CDN_PORT=$PORT; then echo "код 0"; return 1; fi
	for w in "$@"; do grep -qE "$w" "$T/refuse.txt" || { cat "$T/refuse.txt"; echo "нет слова «$w»"; return 1; }; done
	! active cdn.service
}

scenario_release() {
	local repo d=$T/github url zip
	# shellcheck disable=SC2016
	repo=$(sed -n 's/^REPO=${CDN_REPO:-\(.*\)}$/\1/p' "$REPO/install/install.sh")
	system_snapshot "$T/before"
	check "Имитация GitHub отдаёт релиз" github_up "$repo" || return
	printf 'bash <(curl -fsSL https://github.com/%s/releases/latest/download/install.sh) "$@"\n' "$repo" >"$T/one.sh"

	mv "$d/assets/cdn" "$d/cdn.away"
	check "В релизе нет файла: отказ с объяснением" refuses_with 'cdn' 'релиз'
	mv "$d/cdn.away" "$d/assets/cdn"
	zip=$(ls "$d"/assets/Xray*)
	cp "$zip" "$T/good.zip"
	truncate -s 5000000 "$zip"
	check "Архив Xray скачался не целиком: отказ с объяснением" refuses_with '[Кк]онтрольная сумма'
	cp "$T/good.zip" "$zip"

	check "Одна команда в терминале, дальше только Enter" pty_run "$T/install.txt" \
		"env -u CDN_HOST -u CDN_XRAY_ZIP CDN_PORT=$PORT bash $T/one.sh" "$EDGE_NAME" || { failed "Журнал установки" "$T/install.txt"; return; }
	secrets_learn
	basic
	url=$(sub_url)
	check "Повторный запуск той же команды: код 0" one_command "$T/again.txt"
	check "Ссылка прежняя" test "$(sub_url)" = "$url"
	basic
	check "Удаление той же командой: код 0" one_command "$T/remove.txt" -- --uninstall
	check "Файлов не осталось, кроме /etc/cdn и пакетов" nothing_left
	nginx_stop "$d"
}

scenario_limits() {
	local v
	fresh_install CDN_PORT=$PORT || return
	basic
	section "Каждое принятое значение обязано работать"
	for v in scMaxEachPostBytes={1000,16000,64000,1000000,5000000} scMinPostsIntervalMs={1,10,100,1000} \
		scMaxBufferedPosts={1,16,64,256,1000} xPaddingBytes={1,50,100-200,2000,16000} \
		xmux.maxConcurrency={1,2-3,16-32,100,1000} xmux.maxConnections={1,2-6,16,64} xmux.cMaxReuseTimes={1,10,1000} \
		xmux.hMaxRequestTimes={0,1,50,100,900,1000} xmux.hMaxReusableSecs={0,1,60,3000,7200} \
		xmux.hKeepAlivePeriod={1,15,60,300}; do
		if cdn set --default >/dev/null 2>&1 && cdn set "$v" >"$T/set.out" 2>&1; then
			check "$v" accepted_works
		else
			note "$v не принято: $(grep -oE '[✗!] .*' "$T/set.out" | head -1)"
		fi
	done
	cdn set --default >/dev/null 2>&1
	client_stop
}
accepted_works() { quick && idle_ok 7 && parallel_ok 60 30; }

scenario_reboot() {
	fresh_install CDN_PORT=$PORT || return
	basic
	(umask 077 && sub_url >"$T/reboot.url")
	cat /proc/sys/kernel/random/boot_id >"$T/reboot.id"
	sync
	# изменение прямо перед перезагрузкой: файл настроек не должен оказаться пустым
	check "cdn set перед перезагрузкой: код 0" cdn set xmux.maxConcurrency=8-16
}

scenario_reboot-after() {
	check "Система действительно перезагружена" not cmp -s /proc/sys/kernel/random/boot_id "$T/reboot.id"
	check "Службы поднялись сами" wait_for 60 both_active
	check "nginx из пакета не запустился" no_distro_nginx
	check "Ссылка прежняя" test "$(sub_url)" = "$(cat "$T/reboot.url")"
	check "Настройка, изменённая перед перезагрузкой, цела" sub_has '"maxConcurrency":"8-16"'
	basic
	cat /proc/sys/kernel/random/boot_id >"$T/reboot.id"
	cdn set --default >/dev/null 2>&1
	sync
	check "cdn set перед следующей перезагрузкой: код 0" cdn set xmux.maxConcurrency=8-16
}

# правила самой имитации: вместо cdn за краем стоит простой сайт с TLS
scenario_edge() {
	local d=$T/target
	sed -i "s|listen $TPORT backlog=1024;|&\n\t\tlisten $PORT ssl; ssl_certificate $EDGE/tls/edge.crt; ssl_certificate_key $EDGE/tls/edge.key;\n\t\tlocation = /plain { default_type text/plain; return 200 \"\$request_id\\\\n\"; }\n\t\tlocation = /nostore { default_type text/plain; add_header Cache-Control no-store always; return 200 \"\$request_id\\\\n\"; }\n\t\tlocation = /conn { add_header Cache-Control no-store always; return 200 \"\$connection\\\\n\"; }\n\t\tlocation = /once { add_header Cache-Control no-store always; if (\$connection_requests != 1) { return 444; } return 200 \"\$connection_requests\\\\n\"; }\n\t\tlocation = /never { return 444; }\n\t\tlocation = /drip { limit_rate 100k; add_header X-Accel-Buffering no; alias $d/files/f20; }\n\t\tlocation = /seen { add_header Cache-Control no-store always; return 200 \"c=\$http_cookie r=\$http_range a=\$http_accept_encoding p=\$server_protocol\\\\n\"; }|" "$d/nginx.conf"
	own_nginx "$d" -s reload
	sleep 1
	check "GET проходит, край говорит HTTP/2" test "$(phone curl -s -o /dev/null -w '%{http_code} %{http_version}' "https://$EDGE_NAME/marker")" = "200 2"
	check "POST: 405" test "$(edge_code -X POST -d x)" = 405
	check "Upgrade: 403" test "$(edge_code --http1.1 -H 'Connection: Upgrade' -H 'Upgrade: websocket')" = 403
	check "GET с телом проходит" test "$(edge_code -X GET --data-binary @"$d/files/f1")" = 200
	check "Cookie, Range и Accept-Encoding срезаны, к серверу HTTP/1.1" test \
		"$(phone curl -s -b a=b -r 0-1 --compressed "https://$EDGE_NAME/seen")" = "c= r= a= p=HTTP/1.1"
	check "Ответ без Cache-Control кэшируется" test "$(edge_body /plain)" = "$(edge_body /plain)"
	check "Ответ с no-store не кэшируется" test "$(edge_body /nostore)" != "$(edge_body /nostore)"
	check "Молчание дольше 5 с: 504" test "$(phone curl -s -o /dev/null -w '%{http_code}' "https://$EDGE_NAME/wait12/x")" = 504
	check "20 одинаковых адресов сразу: очередь около 5 с" same_urls_queue
	check "На тысячном запросе край прощается с соединением: GOAWAY, запросы в пути доходят" goaway_seen
	check "Соединение с сервером используется повторно" same_origin_conn
	check "Сервер закрыл такое соединение без ответа: запрос повторён на новом" test "$(edge_two /conn /once)" = 1
	check "Сервер закрыл новое соединение без ответа: 502" test "$(phone curl -s -o /dev/null -w '%{http_code}' "https://$EDGE_NAME/never")" = 502
	check "Телефон отключился, а запрос к серверу остался" abort_not_told
	check "Обновление края рвёт прежние соединения через 30 с" renew_cuts
	edge_fault cache on
	check "Поломка cache: кэшируется и no-store" test "$(edge_body /nostore)" = "$(edge_body /nostore)"
	edge_fault off
	edge_fault origin-down on
	check "Поломка origin-down: 502" test "$(edge_code)" = 502
	edge_fault off
	edge_fault origin-silent on
	check "Поломка origin-silent: 504" test "$(edge_code)" = 504
	edge_fault off
	edge_fault latency 700
	check "Поломка latency: запрос дольше на 0,7 с" slower_than 0.7
	edge_fault off
	check "Поломки сняты" test "$(edge_code)" = 200
	check "«Телефону» доступен только край" not phone curl -s -m 3 "http://$PUB:$TPORT/marker"
}
edge_code() { phone curl -s -m 20 -o /dev/null -w '%{http_code}' "$@" "https://$EDGE_NAME/nostore"; }
edge_body() { phone curl -s -m 20 "https://$EDGE_NAME$1"; }
# edge_two ПУТЬ ПУТЬ: два запроса в одном соединении с краем, ответ на второй
edge_two() { phone curl -s -m 20 "https://$EDGE_NAME$1" "https://$EDGE_NAME$2" | tail -n 1; }
same_origin_conn() {
	local a
	a=$(phone curl -s -m 20 "https://$EDGE_NAME/conn" "https://$EDGE_NAME/conn" | sort -u)
	echo "номера соединений: $(xargs <<<"$a")"
	[[ $a =~ ^[0-9]+$ ]]
}
# goaway_seen: тысяча запросов в одном соединении HTTP/2, собранных вручную: curl не показывает GOAWAY
goaway_seen() {
	# shellcheck disable=SC2016
	perl -e '
		$| = 1;
		my $host = shift;
		sub frame { my ($type, $flags, $id, $body) = @_; print substr(pack("N", length $body), 1), pack("CCN", $type, $flags, $id), $body }
		sub text { chr(length $_[0]) . $_[0] }
		print "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
		frame(4, 0, 0, "");
		for my $i (0 .. 999) {
			frame(1, 5, 2 * $i + 1, "\x82\x87\x04" . text("/nostore?$i") . "\x01" . text($host));
			select(undef, undef, undef, 0.1) if $i % 50 == 49;
		}
		sleep 2' "$EDGE_NAME" |
		phone openssl s_client -quiet -alpn h2 -servername "$EDGE_NAME" -connect "$EDGE_NAME:443" 2>/dev/null |
		perl -e '
			binmode STDIN;
			local $/;
			my ($in, $last, $err, $done) = (scalar <STDIN>, 0, -1, 0);
			while (length $in >= 9) {
				my ($hi, $lo, $type, $flags) = unpack("nCCC", $in);
				my $len = $hi * 256 + $lo;
				($last, $err) = unpack("NN", substr($in, 9, 8)) if $type == 7;
				$done++ if $type < 2 && $flags & 1;
				substr($in, 0, 9 + $len) = "";
			}
			print "GOAWAY: последний поток $last, код $err; ответов получено $done\n";
			exit !($last == 1999 && $err == 0 && $done == 1000);'
}
# запрос, который телефон бросил через секунду, край держит до своих 5 секунд
abort_not_told() {
	local t
	phone curl -s -m 1 -o /dev/null "https://$EDGE_NAME/wait12/abandoned"
	sleep 6
	t=$(awk '$4 == "/wait12/abandoned" { print $5 }' "$EDGE/access.log" | tail -n 1)
	echo "запрос к серверу длился ${t:-?} с"
	awk -v t="${t:-0}" 'BEGIN { exit !(t > 4) }'
}
renew_cuts() {
	local t=$SECONDS pid rc
	phone curl -s -m 60 -o /dev/null "https://$EDGE_NAME/drip" &
	pid=$!
	sleep 1
	edge_renew
	sleep 1
	[ "$(edge_code)" = 200 ] || { echo "сразу после обновления новые запросы не проходят"; return 1; }
	wait $pid
	rc=$? t=$((SECONDS - t))
	echo "код curl $rc через $t с"
	[ $rc != 0 ] && [ $t -ge 28 ] && [ $t -le 36 ]
}
slower_than() { phone curl -s -o /dev/null -w '%{time_total}' "https://$EDGE_NAME/nostore" | awk -v m="$1" '{ print; exit !($1 >= m && $1 < m + 1) }'; }
same_urls_queue() {
	local t0 t i
	t0=$(date +%s%N)
	for i in $(seq 20); do printf 'url = "https://%s/lag"\noutput = "/dev/null"\n' "$EDGE_NAME"; done >"$T/same.conf"
	phone curl -s --no-progress-meter -m 30 -Z --parallel-immediate --parallel-max 20 -K "$T/same.conf"
	t=$((($(date +%s%N) - t0) / 1000000))
	echo "$t мс"
	[ "$t" -ge 4000 ] && [ "$t" -le 12000 ]
}

# --- подготовка, уборка, запуск ----------------------------------------------------------------

# apt_ready ПАКЕТ...: то, что по сценарию стояло до нас
apt_ready() {
	export DEBIAN_FRONTEND=noninteractive
	local apt=(apt-get -y -qq -o DPkg::Lock::Timeout=300)
	"${apt[@]}" install "$@" >"$T/apt.log" 2>&1 ||
		{ "${apt[@]}" update >"$T/apt.log" 2>&1 && "${apt[@]}" install "$@" >"$T/apt.log" 2>&1; } ||
		{ failed "Подготовка: установка $*" "$T/apt.log"; return 1; }
}

prepare() {
	[ "$(id -u)" = 0 ] || { echo "нужен root" >&2; exit 2; }
	[ -d /run/systemd/system ] || { echo "нужна система с systemd" >&2; exit 2; }
	command -v ip >/dev/null || { echo "нет команды ip" >&2; exit 2; }
	mkdir -p "$T"
	chmod 755 "$T"
	(umask 077 && touch "$T/secrets" "$T/out")
	case "$SCENARIO" in port443 | ufw) EDGE_NETNS=1 EDGE_ORIGIN_PORT=443 ;; *) EDGE_NETNS=0 EDGE_ORIGIN_PORT=$PORT ;; esac
	rm -f "$EDGE/faults"
	edge_up
	[ "$SCENARIO" = edge ] || { core_up "$CORE_NEW" && core_up "$CORE_OLD"; } || { echo "нет архивов Xray" >&2; exit 2; }
	target_up || { echo "не запустился проверочный сайт" >&2; exit 2; }
}

# wipe: между сценариями в одной системе. Возвращает к состоянию до установки
wipe() {
	client_stop
	run_install -- --uninstall
	rm -rf /etc/cdn /var/lib/cdn /opt/cdn "$T/secrets" /run/systemd/system/cdn.service.d
	command -v ufw >/dev/null && ufw --force reset >/dev/null 2>&1
	dpkg-query -W -f '${Package}\n' | sort | comm -13 "$T/pkgs.start" - | xargs -r apt-get -y -qq purge >/dev/null 2>&1
	sysctl -qw net.ipv6.conf.all.disable_ipv6=0 net.ipv6.conf.default.disable_ipv6=0 2>/dev/null
	target_down
}

diagnose() {
	local u
	for u in cdn.service cdn-web.service; do
		journalctl -q -u $u --no-pager -o cat -n 15 >"$T/diag" 2>/dev/null
		[ -s "$T/diag" ] && { echo "  журнал $u:"; redact <"$T/diag" | cut -c1-300 | sed 's/^/      /'; }
	done
	[ -s "$EDGE/error.log" ] && { echo "  журнал края:"; tail -5 "$EDGE/error.log" | redact | cut -c1-300 | sed 's/^/      /'; }
}

main() {
	local s before first=1
	case "${1:-main}" in
		--list) awk -F: '{ printf "  %-12s %s\n", $1, $2 }' <<<"$SCENARIOS"; return ;;
		-*) sed -n '2,/^set -/{/^set -/d;s/^# \{0,1\}//;p;}' "$0"; exit 2 ;;
	esac
	[ $# -gt 0 ] || set -- main
	for s in "$@"; do
		declare -F "scenario_$s" >/dev/null || { echo "нет сценария $s, список: e2e.sh --list" >&2; exit 2; }
	done
	mkdir -p "$T"
	[ "${1%-after}" != "$1" ] || dpkg-query -W -f '${Package}\n' | sort >"$T/pkgs.start"
	trap 'client_stop; exec 9>&- 2>/dev/null' EXIT
	for SCENARIO in "$@"; do
		[ $first = 1 ] || wipe
		first=0 PORT=8443 before=$FAILED
		# shellcheck disable=SC1091
		section "Сценарий $SCENARIO: $(sed -n "s/^${SCENARIO%-after}://p" <<<"$SCENARIOS") ($(. /etc/os-release && echo "$PRETTY_NAME"), $(uname -m))"
		prepare
		"scenario_$SCENARIO"
		client_stop
		[ "$FAILED" = "$before" ] || diagnose
	done
	printf '\nПроверок пройдено: %s, не пройдено: %s, пропущено: %s. Время: %s с\n' "$PASSED" "$FAILED" "$SKIPPED" "$SECONDS"
	if [ "$FAILED" -gt 0 ]; then
		echo "Не пройдены:"
		printf '  ✗ %s\n' "${FAILS[@]}"
		exit 1
	fi
}

main "$@"
