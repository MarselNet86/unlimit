#!/usr/bin/env bash
# Имитация края MTS CDN для проверок: свой nginx, TLS и HTTP/2, перед сервером cdn.
# Запускать под root в одноразовой системе: меняет /etc/hosts и хранилище сертификатов.
#
#   fake-edge.sh up                       поднять край и «телефон»
#   fake-edge.sh fault                    показать включённые поломки
#   fake-edge.sh fault ИМЯ on|off|ЧИСЛО   включить или выключить поломку
#   fake-edge.sh fault off                выключить все
#   fake-edge.sh renew                    край обновляется: через 30 с рвёт все прежние соединения
#   fake-edge.sh down                     убрать всё, что создано
#
# Поломки:
#   origin-down    край не может подключиться к серверу, ответ 502
#   origin-silent  сервер принимает соединение и молчит, ответ 504
#   cache          в панели включено кэширование без оглядки на заголовки сервера
#   ignore-query   в панели включено «не учитывать параметры запроса»
#   drop-held      раз в секунду край теряет одно соединение с сервером, в котором кусок отправки
#                  получил ответ 200 и ждёт дальше (не работает с EDGE_NETNS=1). Со значением fresh:
#                  соединение, в которое кусок только что ушёл; край повторяет его на другом
#   keep-cancelled край не сообщает серверу, что телефон отменил запрос, и запрос остаётся открытым.
#                  В nginx такой запрос ещё и занимает один из 128 потоков соединения с телефоном
#   latency ЧИСЛО  каждый запрос идёт дольше на столько миллисекунд
#
# Переменные: EDGE_NAMES (имена через пробел, первое основное), EDGE_ORIGIN_PORT (8443),
# EDGE_NETNS=1 (край в своём сетевом пространстве: порт 443 системы остаётся свободным,
# а запросы края приходят на сервер снаружи и проходят через его файрвол).
#
# Что повторено по замерам на настоящем крае:
#   - методы кроме GET, HEAD, OPTIONS: 405; Upgrade: 403
#   - ответ, в котором 5 секунд нет новых байтов, обрывается; без заголовков ответа это 504
#   - запросы с одинаковым ключом кэша ждут друг друга (proxy_cache_lock)
#   - ответ без Cache-Control попадает в кэш, с no-store не попадает
#   - тело запроса сначала собирается целиком, потом уходит серверу
#   - Cookie, Range, If-None-Match и Accept-Encoding до сервера не доходят
#   - к серверу HTTP/1.1 и TLS без проверки сертификата; соединения с сервером используются
#     повторно и закрываются после 40 с простоя
#   - если сервер закрыл такое соединение, не ответив, запрос повторяется на новом
#   - серверу добавляются X-Real-IP, X-Forwarded-*, CDN-Loop
#   - 128 потоков в соединении, после 1000 запросов соединение закрывается
#   - раз в 10 минут край обновляется и рвёт соединения старше 30 с, здесь по команде renew
# Иначе, чем измерено: настоящий край не сообщает серверу, что телефон отключился, здесь это включает
# keep-cancelled. Занимают ли там отменённые запросы потоки телефона, не измерено.
# Строже, чем измерено: без X-Accel-Buffering: no ответ буферизуется, как в nginx по умолчанию.
set -uo pipefail

T=${CDN_TEST_DIR:-/var/lib/cdn-test}
EDGE=$T/edge
EDGE_NAMES=${EDGE_NAMES:-top123.mwscdn.ru cdn.example.com}
EDGE_NAME=${EDGE_NAMES%% *}
EDGE_ORIGIN_PORT=${EDGE_ORIGIN_PORT:-8443}
EDGE_NETNS=${EDGE_NETNS:-0}
EDGE_CA=/usr/local/share/ca-certificates/cdn-test-ca.crt
FAULTS="origin-down origin-silent cache ignore-query drop-held keep-cancelled latency"

# Адреса имитации. «Телефон» живёт в своём сетевом пространстве без маршрута по умолчанию:
# ему доступен только край, поэтому всё, что он скачал, прошло через туннель
NS_PHONE=cdn-phone
NS_EDGE=cdn-edge
IP_EDGE=10.203.0.1
IP_PHONE=10.203.0.2
IP_HOST=10.203.1.1
IP_EDGE_IN=10.203.1.2

edge_die() { printf '✗ fake-edge: %s\n' "$*" >&2; exit 1; }

# --- программы -------------------------------------------------------------------

# Свой nginx и утилиты распаковываются из пакетов в $T/root без установки:
# система под проверкой остаётся такой, какой была, вместе со списками пакетов
tools_up() {
	local pkgs=(nginx libnginx-mod-stream unzip strace libunwind8 qrencode libqrencode4)
	local opts=(-qq -o APT::Sandbox::User=root)
	local own=(-o "Dir::State::lists=$T/apt/lists" -o "Dir::Cache=$T/apt/cache")
	local d
	[ -e "$T/root/.ready" ] && return
	mkdir -p "$T/apt/lists/partial" "$T/apt/cache/archives/partial" "$T/debs" "$T/root"
	(
		cd "$T/debs" || exit 1
		apt-get "${opts[@]}" "${own[@]}" update && apt-get "${opts[@]}" "${own[@]}" download "${pkgs[@]}"
	) >"$T/tools.log" 2>&1 || { tail -5 "$T/tools.log" >&2; edge_die "не скачались пакеты для проверки"; }
	for d in "$T"/debs/*.deb; do
		dpkg -x "$d" "$T/root" || edge_die "не распаковался $d"
	done
	rm -rf "$T/apt" "$T/debs"
	touch "$T/root/.ready"
}

# tool ИМЯ аргументы: утилита из распакованных пакетов
tool() {
	local name=$1 libs
	shift
	libs=$(find "$T/root/usr/lib" "$T/root/lib" -name '*.so.*' -printf '%h\n' 2>/dev/null | sort -u | paste -sd: -)
	LD_LIBRARY_PATH=$libs "$T/root/usr/bin/$name" "$@"
}

# own_nginx КАТАЛОГ ключи: nginx из распакованного пакета со своими файлами
own_nginx() {
	local dir=$1
	shift
	"$T/root/usr/sbin/nginx" -p "$dir" -e "$dir/error.log" -c "$dir/nginx.conf" "$@"
}

nginx_stop() {
	local dir=$1 pid
	pid=$(cat "$dir/nginx.pid" 2>/dev/null) || return 0
	# после отключения питания файл остаётся, а его номер достаётся чужому процессу
	[ "$(readlink "/proc/${pid:-0}/exe")" = "$T/root/usr/sbin/nginx" ] || return 0
	kill -TERM "$pid" 2>/dev/null
	for _ in $(seq 50); do
		kill -0 "$pid" 2>/dev/null || return 0
		sleep 0.1
	done
	kill -KILL "$pid" 2>/dev/null
}

# nginx_new_http2: с 1.25.1 HTTP/2 включается отдельной директивой
nginx_new_http2() {
	local v
	v=$("$T/root/usr/sbin/nginx" -v 2>&1 | sed -E 's|.*nginx/([0-9.]+).*|\1|')
	[ "$(printf '%s\n1.25.1\n' "$v" | sort -V | head -1)" = 1.25.1 ]
}

# --- сеть ------------------------------------------------------------------------

veth() { # veth ИМЯ1 ПРОСТРАНСТВО1 АДРЕС1 ИМЯ2 ПРОСТРАНСТВО2 АДРЕС2; пространство «-» это система
	ip link add "$1" type veth peer name "$4" || edge_die "не создаётся пара veth"
	local name ns addr
	while read -r name ns addr; do
		if [ "$ns" = - ]; then
			ip addr add "$addr/30" dev "$name" && ip link set "$name" up
		else
			ip link set "$name" netns "$ns" && ip -n "$ns" addr add "$addr/30" dev "$name" &&
				ip -n "$ns" link set "$name" up
		fi || edge_die "не настроился $name"
	done <<<"$1 $2 $3
$4 $5 $6"
}

net_up() {
	local n ns ip_name
	net_down
	ip netns add "$NS_PHONE" || edge_die "нет сетевых пространств (ip netns)"
	ip -n "$NS_PHONE" link set lo up
	if [ "$EDGE_NETNS" = 1 ]; then
		ip netns add "$NS_EDGE" && ip -n "$NS_EDGE" link set lo up
		veth cdnt-host - "$IP_HOST" cdnt-edge "$NS_EDGE" "$IP_EDGE_IN"
		veth cdnt-link "$NS_EDGE" "$IP_EDGE" cdnt-phone "$NS_PHONE" "$IP_PHONE"
		ip_name=$IP_EDGE_IN
	else
		veth cdnt-link - "$IP_EDGE" cdnt-phone "$NS_PHONE" "$IP_PHONE"
		ip_name=127.0.0.1
	fi
	mkdir -p "/etc/netns/$NS_PHONE"
	echo "nameserver 127.0.0.1" >"/etc/netns/$NS_PHONE/resolv.conf"
	echo "127.0.0.1 localhost" >"/etc/netns/$NS_PHONE/hosts"
	for n in $EDGE_NAMES; do
		echo "$IP_EDGE $n" >>"/etc/netns/$NS_PHONE/hosts"
		echo "$ip_name $n # cdn-test" >>/etc/hosts
	done
}

net_down() {
	local ns
	for ns in "$NS_PHONE" "$NS_EDGE"; do
		ip netns del "$ns" 2>/dev/null
		rm -rf "/etc/netns/$ns"
	done
	rmdir /etc/netns 2>/dev/null
	# пара veth исчезает вместе с пространством не сразу
	ip link del cdnt-link 2>/dev/null
	ip link del cdnt-host 2>/dev/null
	# sed -i заменил бы файл новым, а в контейнере /etc/hosts смонтирован отдельно
	if grep -q '# cdn-test$' /etc/hosts; then
		local rest
		rest=$(grep -v '# cdn-test$' /etc/hosts)
		printf '%s\n' "$rest" >/etc/hosts
	fi
	return 0
}

phone() { ip netns exec "$NS_PHONE" "$@"; }

# --- сертификат ------------------------------------------------------------------

ca_up() {
	local d=$EDGE/tls n san=""
	[ -r "$d/edge.crt" ] && [ -r "$EDGE_CA" ] && [ "$(cat "$d/names" 2>/dev/null)" = "$EDGE_NAMES" ] && return
	command -v update-ca-certificates >/dev/null || edge_die "нет update-ca-certificates (пакет ca-certificates)"
	mkdir -p "$d"
	for n in $EDGE_NAMES; do san+="${san:+,}DNS:$n"; done
	{
		openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 30 \
			-subj "/CN=cdn test CA" -keyout "$d/ca.key" -out "$d/ca.crt" \
			-addext basicConstraints=critical,CA:TRUE -addext keyUsage=critical,keyCertSign,cRLSign &&
			openssl req -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
				-subj "/CN=$EDGE_NAME" -keyout "$d/edge.key" -out "$d/edge.csr" &&
			printf 'subjectAltName=%s\nextendedKeyUsage=serverAuth\n' "$san" >"$d/ext" &&
			openssl x509 -req -in "$d/edge.csr" -CA "$d/ca.crt" -CAkey "$d/ca.key" -CAcreateserial \
				-days 30 -extfile "$d/ext" -out "$d/edge.crt"
	} >"$EDGE/openssl.log" 2>&1 || edge_die "не создался сертификат, см. $EDGE/openssl.log"
	cp "$d/ca.crt" "$EDGE_CA"
	update-ca-certificates >/dev/null 2>&1 || edge_die "тестовый корневой сертификат не добавился"
	printf '%s' "$EDGE_NAMES" >"$d/names"
}

# --- край ------------------------------------------------------------------------

fault_get() { sed -n "s/^$1=//p" "$EDGE/faults" 2>/dev/null; }

edge_conf() {
	local listen http2="" origin key ignore="" delay="" ms pass=https://origin pieces="" again="" cancelled=off
	if [ "$EDGE_NETNS" = 1 ]; then
		listen="listen 443 ssl" origin=$IP_HOST:$EDGE_ORIGIN_PORT
	else
		listen="listen 127.0.0.1:443 ssl;listen $IP_EDGE:443 ssl" origin=127.0.0.1:$EDGE_ORIGIN_PORT
	fi
	if nginx_new_http2; then
		http2="http2 on;"
	else
		listen="${listen//ssl/ssl http2}"
	fi
	[ -n "$(fault_get origin-down)" ] && origin=127.0.0.1:9
	[ -n "$(fault_get origin-silent)" ] && origin=127.0.0.1:18444
	# shellcheck disable=SC2016
	key='$host$request_uri'
	# shellcheck disable=SC2016
	[ -n "$(fault_get ignore-query)" ] && key='$host$uri'
	[ -n "$(fault_get cache)" ] &&
		ignore="proxy_ignore_headers Cache-Control Expires X-Accel-Expires Set-Cookie; proxy_cache_valid any 1h;"
	ms=$(fault_get latency)
	[ -n "$ms" ] && delay="auth_request /__delay;"
	[ -z "$(fault_get keep-cancelled)" ] || cancelled=on
	if [ -n "$(fault_get drop-held)" ]; then
		# тот же адрес ещё три раза: край повторяет кусок, даже если соединение оборвалось несколько раз подряд
		[ "$(fault_get drop-held)" != fresh ] || again="server $origin max_fails=0; server $origin max_fails=0; server $origin max_fails=0;"
		# куски отправки (/путь/сессия/номер) идут с отдельного адреса и со своим запасом соединений,
		# чтобы не перепутать их со скачиваниями
		pass="https://\$up"
		pieces="map \$uri \$up { default origin; ~/[0-9]+\$ pieces; }
	map \$uri \$from { default 127.0.0.1; ~/[0-9]+\$ 127.0.0.2; }
	upstream pieces { server $origin max_fails=0; $again keepalive 64; keepalive_requests 100000; keepalive_timeout 40s; }
	proxy_bind \$from;"
	fi
	cat <<EOF
user www-data;
# один процесс: запас соединений с сервером у каждого свой, а здесь он должен быть общим для всех
worker_processes 1;
worker_rlimit_nofile 65535;
pid $EDGE/nginx.pid;
error_log $EDGE/error.log warn;
# здесь видно, кто закрыл соединение: телефон или край
error_log $EDGE/info.log info;
events { worker_connections 30000; }
http {
	# 1: запрос ушёл серверу повторно
	map \$upstream_status \$repeated { default 0; "~," 1; }
	# без адресов клиентов; файл закрыт: в адресах запросов секретный путь туннеля
	log_format edge '\$msec \$status \$request_method \$uri \$request_time \$upstream_cache_status'
		' \$connection \$connection_requests \$request_length \$bytes_sent \$repeated';
	access_log $EDGE/access.log edge;
	$pieces
	server_tokens off;
	client_body_temp_path $EDGE/tmp/body;
	proxy_temp_path $EDGE/tmp/proxy;
	fastcgi_temp_path $EDGE/tmp/fcgi;
	uwsgi_temp_path $EDGE/tmp/uwsgi;
	scgi_temp_path $EDGE/tmp/scgi;
	proxy_cache_path $EDGE/cache keys_zone=edge:10m max_size=200m inactive=1h;

	upstream origin {
		server $origin;
		keepalive 64;
		keepalive_requests 100000;
		keepalive_timeout 40s;
	}
	server {
		${listen//;/;
		};
		$http2
		server_name $EDGE_NAMES;
		ssl_certificate $EDGE/tls/edge.crt;
		ssl_certificate_key $EDGE/tls/edge.key;
		ssl_protocols TLSv1.2 TLSv1.3;
		http2_max_concurrent_streams 128;
		keepalive_requests 1000;
		large_client_header_buffers 4 32k;
		client_max_body_size 0;
		client_body_buffer_size 256k;

		if (\$request_method !~ ^(GET|HEAD|OPTIONS)\$) { return 405; }
		if (\$http_upgrade) { return 403; }

		location / {
			$delay
			proxy_pass $pass;
			proxy_http_version 1.1;
			proxy_ssl_server_name on;
			proxy_ssl_name \$host;
			proxy_ssl_verify off;
			proxy_set_header Host \$host;
			proxy_set_header Connection "";
			proxy_set_header X-Real-IP \$remote_addr;
			proxy_set_header X-Real-Port \$remote_port;
			proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
			proxy_set_header X-Forwarded-Host \$host;
			proxy_set_header X-Forwarded-Proto \$scheme;
			proxy_set_header X-Mwscdn-Trace-Id \$request_id;
			proxy_set_header CDN-Loop mwscdn;
			proxy_set_header Cookie "";
			proxy_set_header Range "";
			proxy_set_header If-None-Match "";
			proxy_set_header Accept-Encoding "";
			proxy_connect_timeout 5s;
			proxy_read_timeout 5s;
			proxy_request_buffering on;
			proxy_ignore_client_abort $cancelled;
			proxy_cache edge;
			proxy_cache_key $key;
			proxy_cache_lock on;
			proxy_cache_lock_timeout 5s;
			proxy_cache_valid 200 10m;
			$ignore
			add_header X-Cache-Status \$upstream_cache_status always;
		}
		# задержка: подзапрос к серверу, который не ответит, пока не выйдет время ожидания
		location = /__delay {
			internal;
			proxy_pass http://unix:$EDGE/hold.sock:/;
			proxy_pass_request_body off;
			proxy_set_header Content-Length 1;
			proxy_read_timeout ${ms:-1}ms;
			error_page 504 =204 /__delayed;
		}
		location = /__delayed { internal; return 204; }
	}
	# принимает запрос и ждёт тело, которое никогда не придёт
	server {
		listen unix:$EDGE/hold.sock;
		access_log off;
		location / { proxy_pass http://127.0.0.1:9; }
	}
	server {
		listen 127.0.0.1:18444 ssl;
		ssl_certificate $EDGE/tls/edge.crt;
		ssl_certificate_key $EDGE/tls/edge.key;
		access_log off;
		location / {
			proxy_pass http://unix:$EDGE/hold.sock:/;
			proxy_pass_request_body off;
			proxy_set_header Content-Length 1;
			proxy_read_timeout 1h;
		}
	}
}
EOF
}

edge_run() {
	if [ "$EDGE_NETNS" = 1 ]; then
		ip netns exec "$NS_EDGE" "$@"
	else
		"$@"
	fi
}

# edge_restart: полный перезапуск, чтобы новые правила действовали и для открытых соединений
edge_restart() {
	nginx_stop "$EDGE"
	rm -rf "$EDGE/cache" "$EDGE/hold.sock"
	edge_conf >"$EDGE/nginx.conf"
	edge_run bash -c "$(declare -f own_nginx); T='$T'; own_nginx '$EDGE'" 2>"$EDGE/start.log" || {
		cat "$EDGE/start.log" >&2
		edge_die "край не запустился"
	}
	# на POST край отвечает сам, не обращаясь к серверу, поэтому ответ есть при любой поломке
	for _ in $(seq 50); do
		[ "$(phone curl -s -o /dev/null -m 2 -w '%{http_code}' -X POST "https://$EDGE_NAME/")" = 405 ] && return 0
		sleep 0.1
	done
	edge_die "край не отвечает «телефону»"
}

edge_up() {
	[ "$(id -u)" = 0 ] || edge_die "нужен root"
	mkdir -p "$EDGE/tmp" && chmod 755 "$T" "$EDGE" && touch "$EDGE/faults"
	(umask 077 && touch "$EDGE/access.log")
	tools_up
	ca_up
	nginx_stop "$EDGE"
	net_up
	edge_restart
}

edge_fault() {
	local name=${1:-} value=${2:-on}
	case " $FAULTS " in
		*" $name "*) ;;
		*)
			case "$name" in
				'') cat "$EDGE/faults"; return ;;
				off) : >"$EDGE/faults"; edge_restart; return ;;
				*) edge_die "нет поломки $name, есть: $FAULTS" ;;
			esac
			;;
	esac
	[ "$name" != latency ] || [[ $value =~ ^(off|[0-9]+)$ ]] || edge_die "latency: число миллисекунд или off"
	sed -i "/^$name=/d" "$EDGE/faults"
	[ "$value" = off ] || echo "$name=$value" >>"$EDGE/faults"
	edge_restart
	[ "$name" != drop-held ] || [ "$value" = off ] || drop_held >/dev/null 2>&1 &
}
# drop_held: пока поломка включена, раз в секунду рвёт одно соединение, по которому край ничего не слал
# больше 4 секунд, а от сервера недавно что-то пришло: кусок ждёт, и сервер держит его нулями
drop_held() {
	local port fresh=0
	[ "$(fault_get drop-held)" != fresh ] || fresh=1
	: >>"$EDGE/dropped"
	while [ -n "$(fault_get drop-held)" ]; do
		port=$(ss -OHtni state established "src 127.0.0.2 and dport = :$EDGE_ORIGIN_PORT" | awk -v fresh=$fresh '
			match($0, /lastsnd:[0-9]+/) { sent = substr($0, RSTART + 8, RLENGTH - 8) }
			match($0, /lastrcv:[0-9]+/) { got = substr($0, RSTART + 8, RLENGTH - 8) }
			(fresh ? sent < 700 && got > sent + 100 && got < 60000 : sent > 4000 && got < 3500) { n = split($3, a, ":"); print a[n] }
			{ sent = 0; got = 99999 }' | shuf -n 1)
		if [ -n "$port" ]; then
			ss -K state established "src 127.0.0.2 and sport = :$port" && echo "$port" >>"$EDGE/dropped"
		fi
		sleep 1
	done
}

# новые соединения сразу принимают новые процессы, прежние через 30 с останавливаются. Не
# worker_shutdown_timeout: nginx 1.22 не рвёт по нему HTTP/2
edge_renew() {
	local master old p
	master=$(cat "$EDGE/nginx.pid")
	old=$(pgrep -P "$master") || edge_die "край не запущен"
	kill -HUP "$master"
	(
		sleep 30
		for p in $old; do
			[ "$(ps -o ppid= -p "$p" | tr -d ' ')" = "$master" ] && kill -TERM "$p"
		done
	) >/dev/null 2>&1 &
}

edge_down() {
	nginx_stop "$EDGE"
	net_down
	if [ -e "$EDGE_CA" ]; then
		rm -f "$EDGE_CA"
		update-ca-certificates --fresh >/dev/null 2>&1
	fi
	rm -rf "$EDGE"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	case "${1:-}" in
		up) edge_up ;;
		fault) shift; edge_fault "$@" ;;
		renew) edge_renew ;;
		down) edge_down ;;
		*) sed -n '2,/^set -/{/^set -/d;s/^# \{0,1\}//;p;}' "$0"; exit 2 ;;
	esac
fi
