#!/usr/bin/env bash
# Прогон e2e.sh в одноразовых виртуальных машинах Lima (limactl) на Mac.
#
#   run-vm.sh [ключи] СИСТЕМА ...      например: run-vm.sh u24 u26 d12 d13
#
#   -s СЦЕНАРИЙ[,СЦЕНАРИЙ]   только эти сценарии (список: e2e.sh --list), без ключа все
#   -q                       быстрый прогон: все сценарии, кроме долгих
#   -j ЧИСЛО                 сколько машин работает сразу, по умолчанию 2
#   -k                       не удалять машины, в которых что-то не прошло
#
# Каждая пара «система и сценарий» получает свою копию эталонного образа и удаляет её после
# прогона. Сами образы только копируются и должны быть остановлены: свежая система без наших
# следов, 1 процессор, 1 ГБ памяти. Работает с bash 3.2 из macOS.
#
# Переменные: CDN_VM_IMAGES (начало имён образов, «cdn-»: cdn-u24, cdn-u26, cdn-d12, cdn-d13),
# CDN_VM_PREFIX (начало имён копий, «t-test-»), CDN_TEST_FILES (папка с архивами Xray),
# CDN_TEST_LOGS (папка для журналов).
set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
SELF=$REPO/tests/$(basename "$0")
export CDN_VM_IMAGES=${CDN_VM_IMAGES:-cdn-}
export CDN_VM_PREFIX=${CDN_VM_PREFIX:-t-test-}
export CDN_TEST_FILES=${CDN_TEST_FILES:-${TMPDIR:-/tmp}/cdn-test-files}
export CDN_TEST_LOGS=${CDN_TEST_LOGS:-${TMPDIR:-/tmp}/cdn-test-logs/$(date +%Y%m%d-%H%M%S)}
export KEEP=${KEEP:-0}

die() { printf '✗ %s\n' "$*" >&2; exit 2; }
# limactl внутри машины переходит в текущую папку Mac, которой там нет
in_vm() { limactl shell --workdir / "$VM" sudo "$@" </dev/null; }

files() { # архивы Xray скачиваются один раз; контрольные суммы сверяет e2e.sh
	local v name=Xray-linux-64.zip
	[ "$(uname -m)" = arm64 ] && name=Xray-linux-arm64-v8a.zip
	mkdir -p "$CDN_TEST_FILES"
	ls "$CDN_TEST_FILES"/*.zip >/dev/null 2>&1 && return
	sed -n 's/^CORE_[A-Z]*=\(v[0-9.]*\).*/\1/p' "$REPO/tests/e2e.sh" | while read -r v; do
		curl -fsSL --retry 5 -o "$CDN_TEST_FILES/$v-$name" \
			"https://github.com/XTLS/Xray-core/releases/download/$v/$name" || exit 1
	done || die "не скачались архивы Xray"
}

vm_start() { limactl start --tty=false --timeout 5m "$VM" >>"$LOG.vm" 2>&1; }
vm_stop() { limactl stop "$@" "$VM" >>"$LOG.vm" 2>&1; }

vm_up() {
	local memory=1 f
	case "$SCEN" in ram512) memory=0.5 ;; slow | overload | capacity) memory=2 ;; esac
	for _ in 1 2; do
		limactl clone --tty=false --memory "$memory" "$CDN_VM_IMAGES$SYS" "$VM" >>"$LOG.vm" 2>&1 || return 1
		CREATED=1
		vm_start && break
		# виртуализация иногда не поднимает машину: это не результат проверки, пробуем новый клон
		limactl delete -f "$VM" >>"$LOG.vm" 2>&1
		CREATED=0
	done
	[ $CREATED = 1 ] || return 1
	in_vm mkdir -p /root/repo /root/files && in_vm chmod 777 /root/files || return 1
	limactl shell --workdir / "$VM" sudo tar -C /root/repo --no-same-owner -xf - <"$CDN_TEST_LOGS/repo.tar" || return 1
	for f in "$CDN_TEST_FILES"/*.zip; do
		# shellcheck disable=SC2094
		limactl shell --workdir / "$VM" sudo tee "/root/files/$(basename "$f")" <"$f" >/dev/null || return 1
	done
}

e2e() { in_vm env CDN_TEST_FILES=/root/files bash /root/repo/tests/e2e.sh "$1" >>"$LOG" 2>&1; }

run_scenario() {
	case "$SCEN" in
		noipv6)
			# IPv6 выключается в ядре, как у некоторых хостингов, а не только в настройках сети
			# shellcheck disable=SC2016
			in_vm sh -c 'echo "GRUB_CMDLINE_LINUX_DEFAULT=\"\$GRUB_CMDLINE_LINUX_DEFAULT ipv6.disable=1\"" >/etc/default/grub.d/99-cdn-test.cfg && update-grub' >>"$LOG.vm" 2>&1 &&
				vm_stop && vm_start && e2e noipv6
			;;
		reboot)
			# сначала обычная перезагрузка, потом как при отключении питания
			e2e reboot || return 1
			vm_stop && vm_start && e2e reboot-after || return 1
			vm_stop -f
			vm_start && e2e reboot-after
			;;
		*) e2e "$SCEN" ;;
	esac
}

one() { # one СИСТЕМА:СЦЕНАРИЙ
	SYS=${1%%:*} SCEN=${1#*:}
	VM=$CDN_VM_PREFIX$SYS-$SCEN LOG=$CDN_TEST_LOGS/$SYS-$SCEN.log CREATED=0
	local rc=0 t=$SECONDS sum
	# удаляем только машину, которую создали сами
	trap '[ "$CREATED" = 0 ] || limactl delete -f "$VM" >/dev/null 2>&1' EXIT
	trap 'exit 130' INT TERM
	: >"$LOG"
	: >"$LOG.vm"
	if vm_up; then
		run_scenario || rc=1
	else
		rc=1
		{ echo "машина не запустилась:"; tail -5 "$LOG.vm"; } >>"$LOG"
	fi
	sum=$(sed -n 's/^Проверок \(пройдено.*\)\. Время.*/\1/p' "$LOG" | paste -sd'|' - | sed 's/|/; /g')
	printf '%s %s %s: %s, %s с\n' "$([ $rc = 0 ] && echo ✓ || echo ✗)" "$SYS" "$SCEN" "${sum:-не дошло до итога}" $((SECONDS - t))
	[ $rc = 0 ] || sed -nE "s/^  ✗ $SCEN(-after)?: /      ✗ /p" "$LOG"
	echo $rc >"$LOG.rc"
	if [ $rc != 0 ] && [ "$KEEP" = 1 ] && [ $CREATED = 1 ]; then
		CREATED=0
		echo "    машина оставлена: $VM"
	fi
	return $rc
}

usage() { sed -n '2,/^set -/{/^set -/d;s/^# \{0,1\}//;p;}' "$SELF"; exit 2; }

main() {
	local opt jobs=2 scen="" quick=0 sys s list="" bad=0 total=0 f
	while getopts s:j:qkh opt; do
		case $opt in
			s) scen=${OPTARG//,/ } ;;
			j) jobs=$OPTARG ;;
			q) quick=1 ;;
			k) KEEP=1 ;;
			*) usage ;;
		esac
	done
	shift $((OPTIND - 1))
	[ $# -gt 0 ] || usage
	command -v limactl >/dev/null || die "нет limactl: brew install lima"
	[ -n "$scen" ] || scen=$(bash "$REPO/tests/e2e.sh" --list | awk -v q=$quick '!(q && /долгий/) { print $1 }')
	for sys in "$@"; do
		limactl list -q 2>/dev/null | grep -qx "$CDN_VM_IMAGES$sys" || die "нет образа $CDN_VM_IMAGES$sys"
		for s in $scen; do list="$list$sys:$s
"; done
	done
	mkdir -p "$CDN_TEST_LOGS"
	files
	# один снимок на все машины: правки во время долгого прогона в него не попадут
	COPYFILE_DISABLE=1 tar --no-xattrs -C "$REPO" -cf "$CDN_TEST_LOGS/repo.tar" install agent tests || die "не собрался снимок репозитория"
	echo "Журналы: $CDN_TEST_LOGS"
	printf '%s' "$list" | xargs -P "$jobs" -I '{}' bash "$SELF" --one '{}'
	for f in "$CDN_TEST_LOGS"/*.log; do
		total=$((total + 1))
		[ "$(cat "$f.rc" 2>/dev/null)" = 0 ] || bad=$((bad + 1))
	done
	printf '\nПрогонов: %s, с ошибками: %s\n' "$total" "$bad"
	[ "$bad" = 0 ]
}

cd / || exit 2
if [ "${1:-}" = --one ]; then one "$2"; else main "$@"; fi
