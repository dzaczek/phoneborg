#!/usr/bin/env bash
# PhoneBorg installer and checker (docs/INSTALL.md#installer).
#
#   deploy/install.sh host     Debian/Ubuntu: systemd services (a PC, a NUC or a VM with USB passthrough)
#                              macOS: launchd agents for your user, built in the checkout
#   deploy/install.sh docker   Debian/Ubuntu: the same cluster in Docker containers
#   deploy/install.sh doctor   any system: what is ready and what blocks, with the fix
#                              for each; changes nothing, exits 1 if a check fails
#
# Without a checkout:
#   curl -fsSL https://raw.githubusercontent.com/dzaczek/phoneborg/main/deploy/install.sh | bash -s -- host
#
# Run it as the normal user whose adb key the phones will accept, not as
# root; it asks for sudo where needed. Running it again is safe and is how
# you update: it keeps what exists (admin token, models, service files,
# Prometheus and Grafana config, compose.env), pulls the code if the
# checkout is clean, rebuilds and restarts.
#
# Settings (environment variables):
#   LAN=192.168.1.0/24   networks that may use the endpoint without an API key, comma separated
#   HOST_IP=<ip>         the address you open the panel at (default: the host's first address)
#   GRAFANA=0            skip Prometheus and Grafana (Linux)
#   LLAMA_FROM=<dir>     llama.cpp for the phones built elsewhere (a bin/llama directory, local
#                        or user@host:path for rsync); skips the Docker build
#   PHONEBORG_DIR=<dir>  macOS: the checkout to use (default: the one this script is in,
#                        else ~/phoneborg, cloned)
#   DEV=1                doctor: also check the emulated phones (deploy/docker-compose.yml)
set -euo pipefail

MODE=${1:-}
REPO=${REPO:-https://github.com/dzaczek/phoneborg}
GO_VERSION=${GO_VERSION:-1.27.1}
MODEL=qwen2.5-0.5b-instruct-q4_k_m.gguf
MODEL_URL=https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF/resolve/main/$MODEL
LLAMA_VARIANTS="armv8.2-a+dotprod+fp16 armv8.2-a+fp16 armv8-a"
GRAFANA=${GRAFANA:-1}
TRUSTED=127.0.0.0/8,::1/128${LAN:+,$LAN}
USER=${USER:-$(id -un)}
RELOGIN=

step() { printf '\n==> %s\n' "$*"; }
die() { printf 'install.sh: %s\n' "$*" >&2; exit 1; }
apt_get() { sudo env DEBIAN_FRONTEND=noninteractive apt-get -q "$@"; }

case $MODE in
host | docker | doctor) ;;
*) die "usage: install.sh host|docker|doctor (see the top of this file for settings)" ;;
esac

# The system: macos, debian (anything with apt-get) or other.
ARCH=$(uname -m)
OS_ID=
case $(uname -s) in
Darwin)
	OS=macos
	OS_NAME="macOS $(sw_vers -productVersion 2>/dev/null)"
	;;
Linux)
	OS=other
	OS_NAME=Linux
	if [ -r /etc/os-release ]; then
		# shellcheck source=/dev/null
		OS_NAME=$(. /etc/os-release && echo "${PRETTY_NAME:-$NAME}")
		# shellcheck source=/dev/null
		OS_ID=$(. /etc/os-release && echo "$ID ${ID_LIKE:-}")
	fi
	! command -v apt-get >/dev/null || OS=debian
	;;
*) die "unsupported system $(uname -s): PhoneBorg runs on Linux and macOS" ;;
esac

# Where things live. Linux: everything under /srv/phoneborg. macOS: in the
# checkout, run as your user, the token where docs/QUICKSTART.md keeps it.
if [ "$OS" = macos ]; then
	src=${BASH_SOURCE[0]:-}
	OWN_CHECKOUT=
	if [ -n "${PHONEBORG_DIR:-}" ]; then
		APP=$PHONEBORG_DIR
	elif [ -f "$src" ] && grep -qs '^module github.com/dzaczek/phoneborg' "$(dirname "$src")/../go.mod"; then
		APP=$(cd "$(dirname "$src")/.." && pwd)
		OWN_CHECKOUT=1
	else
		APP=$HOME/phoneborg
	fi
	STATE=$APP/state
	TOKEN=$HOME/.config/phoneborg/admin-token
	LOGS=$HOME/Library/Logs/phoneborg
	AGENTS=$HOME/Library/LaunchAgents
else
	PB=/srv/phoneborg
	APP=$PB/app
	STATE=$PB/state
	TOKEN=$PB/admin-token
	COMPOSE=(docker compose --env-file "$PB/compose.env" -f "$APP/deploy/docker-compose.linux.yml")
fi
MODELS=$STATE/models

have_llama() {
	for v in $LLAMA_VARIANTS; do
		[ -x "$APP/bin/llama/$v/llama-server" ] || return 1
	done
}

# get_code: clones the code into $APP, or pulls it if the checkout is clean.
get_code() {
	step "Code in $APP"
	if [ -d "$APP/.git" ]; then
		if [ -z "$(git -C "$APP" status --porcelain --untracked-files=no)" ]; then
			git -C "$APP" pull --ff-only
		else
			echo "local changes in $APP: building them as they are, not pulling"
		fi
	elif [ -e "$APP" ]; then
		die "$APP exists but is not a git checkout"
	else
		git clone "$REPO" "$APP"
	fi
}

get_model_and_token() {
	step "Bootstrap model and admin token"
	if [ ! -s "$MODELS/$MODEL" ]; then
		curl -fL --retry 3 -o "$MODELS/$MODEL.part" "$MODEL_URL"
		mv "$MODELS/$MODEL.part" "$MODELS/$MODEL"
	fi
	if [ ! -s "$TOKEN" ]; then
		(umask 077 && openssl rand -hex 32 >"$TOKEN")
	fi
}

wait_controller() {
	step "Check"
	for _ in $(seq 30); do
		curl -fsS -o /dev/null http://127.0.0.1:18080/healthz && break
		sleep 2
	done
	curl -fsS -o /dev/null http://127.0.0.1:18080/healthz || die "the controller does not answer on :18080; $1"
	echo "controller: ok"
}

# ---------------------------------------------------------------- doctor

FAILS=0
DK_SUDO=0
ok() { printf 'OK    %-20s %s\n' "$1" "$2"; }
warn() { printf 'WARN  %-20s %s%s\n' "$1" "$2" "${3:+  -> $3}"; }
fail() {
	printf 'FAIL  %-20s %s%s\n' "$1" "$2" "${3:+  -> $3}"
	FAILS=$((FAILS + 1))
}
# bad NEEDED NAME DETAIL [FIX]: a FAIL when NEEDED is 1, else a WARN.
bad() {
	if [ "$1" = 1 ]; then
		shift
		fail "$@"
	else
		shift
		warn "$@"
	fi
}
# by_os MACOS DEBIAN OTHER: the fix for this system.
by_os() {
	case $OS in
	macos) echo "$1" ;;
	debian) echo "$2" ;;
	*) echo "$3" ;;
	esac
}
dk() {
	if [ "$DK_SUDO" = 1 ]; then sudo -n docker "$@"; else docker "$@"; fi
}
# container PROJECT SERVICE FORMAT: a compose service's container, by labels.
container() {
	dk ps -a --filter "label=com.docker.compose.project=$1" --filter "label=com.docker.compose.service=$2" \
		--format "$3" 2>/dev/null | head -1
}
# plugin_fix NAME: wires a Homebrew docker CLI plugin (macOS), or installs it.
plugin_fix() {
	local brew_prefix link
	[ "$OS" = macos ] || return 0
	brew_prefix=$(brew --prefix 2>/dev/null || echo /opt/homebrew)
	link="mkdir -p ~/.docker/cli-plugins && ln -sfn $brew_prefix/lib/docker/cli-plugins/docker-$1 ~/.docker/cli-plugins/docker-$1"
	if [ -x "$brew_prefix/lib/docker/cli-plugins/docker-$1" ]; then
		echo "$link"
	else
		echo "brew install docker-$1 && $link"
	fi
}

doctor() {
	set +e +o pipefail
	local kinds="" dev=${DEV:-0} docker_ok=0 need_go=1 need_adb=1 need_build=0 need_docker=0 need_compose=0
	local gomod want have minor fix st missing s label plist units upfix id out serial state phones=0 su=""

	case $OS in
	macos) kinds=launchd ;;
	*)
		[ ! -e /etc/systemd/system/phoneborg-controller.service ] || kinds="$kinds systemd"
		[ ! -e "$PB/compose.env" ] || kinds="$kinds docker"
		;;
	esac
	# The Docker install builds and runs everything in containers.
	if [ "$kinds" = " docker" ]; then
		need_go=0
		need_adb=0
		need_compose=1
	fi
	have_llama || need_build=1
	[ "$OS" = macos ] || PATH=$PATH:/usr/local/go/bin

	if command -v docker >/dev/null; then
		if docker info >/dev/null 2>&1; then
			docker_ok=1
		elif [ "$OS" != macos ] && sudo -n docker info >/dev/null 2>&1; then
			docker_ok=1
			DK_SUDO=1
			su="sudo "
		fi
	fi
	if [ "$docker_ok" = 1 ] && [ -n "$(dk ps -aq --filter label=com.docker.compose.project=phoneborg 2>/dev/null)" ]; then
		dev=1
	fi
	[ "$dev" != 1 ] || need_compose=1
	[ "$need_build" = 0 ] && [ "$need_compose" = 0 ] || need_docker=1

	echo "PhoneBorg doctor: $APP${kinds:+ (install:$kinds)}"
	echo

	case $OS in
	macos | debian) ok system "$OS_NAME, $ARCH" ;;
	*) warn system "$OS_NAME, $ARCH: the installer installs packages only on Debian, Ubuntu and macOS" "deploy/install.sh host prints the packages for this system" ;;
	esac

	# Go, against go.mod.
	gomod=$(sed -nE 's/^go ([0-9.]+).*/\1/p' "$APP/go.mod" 2>/dev/null)
	gomod=${gomod:-1.25.0}
	want=$(echo "$gomod" | cut -d. -f2)
	have=$(go env GOVERSION 2>/dev/null)
	minor=$(echo "$have" | sed -nE 's/^go1\.([0-9]+).*/\1/p')
	case $ARCH in x86_64) s=amd64 ;; *) s=arm64 ;; esac
	fix=$(by_os "brew install go || brew upgrade go" \
		"sudo rm -rf /usr/local/go && curl -fsSL https://go.dev/dl/go$GO_VERSION.linux-$s.tar.gz | sudo tar -C /usr/local -xz" \
		"install Go $gomod or newer: https://go.dev/dl/")
	if [ -z "$have" ]; then
		bad $need_go go "not found (go.mod wants $gomod)" "$fix"
	elif [ "${minor:-0}" -lt "$want" ]; then
		bad $need_go go "$have is older than go.mod's $gomod" "$fix"
	else
		ok go "$have (go.mod: $gomod)"
	fi

	if command -v adb >/dev/null; then
		ok adb "$(adb version 2>/dev/null | sed -n 2p)"
	else
		bad $need_adb adb "not found" "$(by_os "brew install --cask android-platform-tools" "sudo apt install adb" \
			"install android-tools with your package manager")"
	fi

	# Docker: builds llama.cpp, runs the Docker install and the emulated phones.
	if ! command -v docker >/dev/null; then
		bad $need_docker docker "not installed (builds llama.cpp; runs docker mode and the emulated phones)" \
			"$(by_os "brew install docker colima && colima start --cpu 4 --memory 6" \
				"deploy/install.sh docker installs it from Docker's repository" \
				"install Docker Engine with the buildx and compose plugins: https://docs.docker.com/engine/install/")"
	else
		if [ "$docker_ok" = 1 ]; then
			ok docker "daemon $(dk version --format '{{.Server.Version}}' 2>/dev/null) reachable (context $(docker context show 2>/dev/null))"
			[ "$DK_SUDO" = 0 ] || warn docker-group "Docker works only with sudo for $USER" "sudo usermod -aG docker $USER, then log out and in"
		elif [ "$OS" = macos ]; then
			if command -v colima >/dev/null; then fix="colima start"; elif [ -d /Applications/Docker.app ]; then fix="open -a Docker"; else fix="brew install colima && colima start --cpu 4 --memory 6"; fi
			bad $need_docker docker "daemon not reachable" "$fix"
		else
			bad $need_docker docker "daemon not reachable as $USER" "sudo systemctl start docker; then sudo docker info"
		fi
		if [ "$OS" = macos ] && command -v colima >/dev/null; then
			if colima status >/dev/null 2>&1; then
				ok colima "running"
			elif [ "$docker_ok" = 1 ]; then
				ok colima "stopped (Docker runs elsewhere)"
			else
				bad $need_docker colima "stopped" "colima start"
			fi
		fi
		if docker buildx version >/dev/null 2>&1; then
			ok buildx "$(docker buildx version 2>/dev/null | awk '{print $2}')"
		else
			if dpkg -s docker.io >/dev/null 2>&1; then fix="sudo apt install docker-buildx (none on Debian 12: sudo apt remove docker.io, then deploy/install.sh uses Docker's repository)"; else fix="sudo apt install docker-buildx-plugin"; fi
			bad $need_docker buildx "docker buildx: unknown command (make llama-all and image builds need it)" \
				"$(by_os "$(plugin_fix buildx)" "$fix" "install your distribution's docker-buildx package")"
		fi
		if docker compose version >/dev/null 2>&1; then
			ok compose "$(docker compose version --short 2>/dev/null)"
		else
			if ! dpkg -s docker.io >/dev/null 2>&1; then
				fix="sudo apt install docker-compose-plugin"
			else
				case $OS_ID in
				ubuntu*) fix="sudo apt install docker-compose-v2" ;;
				*) fix="sudo apt install docker-compose (v2 on Debian 13)" ;;
				esac
			fi
			bad $need_compose compose "docker compose: unknown command (docker mode and the emulated phones need it)" \
				"$(by_os "$(plugin_fix compose)" "$fix" "install your distribution's docker-compose package (v2)")"
		fi
		if [ "$OS" = macos ] && grep -qs '"credsStore": *"osxkeychain"' "$HOME/.docker/config.json" &&
			! command -v docker-credential-osxkeychain >/dev/null; then
			warn docker-creds "$HOME/.docker/config.json uses osxkeychain, which is not installed: image pulls fail" \
				"brew install docker-credential-helper (or remove the credsStore line)"
		fi
		# The phones are arm64: an x86-64 host builds under QEMU.
		if [ "$need_build" = 1 ] && [ "$ARCH" = x86_64 ]; then
			fix="${su}docker run --privileged --rm tonistiigi/binfmt --install arm64"
			if [ "$OS" != macos ]; then
				if [ -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]; then ok qemu "arm64 emulation registered"; else fail qemu "no arm64 emulation: make llama-all fails with exec format error" "$fix"; fi
			elif colima status >/dev/null 2>&1; then
				if colima ssh -- test -e /proc/sys/fs/binfmt_misc/qemu-aarch64 2>/dev/null; then ok qemu "arm64 emulation registered in colima"; else fail qemu "no arm64 emulation in colima: make llama-all fails" "$fix"; fi
			fi
		fi
	fi

	# Files.
	if [ -f "$APP/go.mod" ]; then
		ok code "$APP"
	else
		fail code "no checkout at $APP" "deploy/install.sh host"
	fi
	if [ "$kinds" != " docker" ]; then
		missing=
		for s in controller pcprov pbctl node-agent-android-arm64; do
			[ -x "$APP/bin/$s" ] || missing="$missing $s"
		done
		if [ -z "$missing" ]; then ok binaries "bin/controller, pcprov, pbctl, node-agent-android-arm64"; else fail binaries "missing in $APP/bin:$missing" "make -C $APP agent pcprov controller pbctl"; fi
	fi
	missing=
	for s in $LLAMA_VARIANTS; do
		[ -x "$APP/bin/llama/$s/llama-server" ] || missing="$missing $s"
	done
	if [ -n "$missing" ]; then
		fail llama "missing in bin/llama:$missing" "${su}make -C $APP llama-all (or LLAMA_FROM=<dir|user@host:path> deploy/install.sh host)"
	elif command -v file >/dev/null && ! file -L "$APP/bin/llama/armv8-a/llama-server" | grep -q aarch64; then
		fail llama "bin/llama is not arm64" "rm -rf $APP/bin/llama && ${su}make -C $APP llama-all"
	else
		ok llama "3 arm64 variants in bin/llama"
	fi
	if [ -s "$MODELS/$MODEL" ]; then
		ok model "$MODELS/$MODEL ($(du -h "$MODELS/$MODEL" | cut -f1))"
	else
		fail model "no bootstrap model in $MODELS" "mkdir -p $MODELS && curl -fL -o $MODELS/$MODEL $MODEL_URL"
	fi
	# shellcheck disable=SC2012 # the mode bits, portable to macOS
	if [ ! -s "$TOKEN" ]; then
		fail token "no admin token at $TOKEN" "mkdir -p $(dirname "$TOKEN") && (umask 077; openssl rand -hex 32 > $TOKEN)"
	elif [ "$(ls -l "$TOKEN" | cut -c5-10)" != "------" ]; then
		warn token "$TOKEN is readable by others" "chmod 600 $TOKEN"
	else
		ok token "$TOKEN"
	fi

	# Services.
	case $kinds in
	*launchd*)
		for s in controller pcprov; do
			label=phoneborg.$s
			plist=$AGENTS/$label.plist
			if [ ! -e "$plist" ]; then
				warn "$s" "no launchd agent (fine if you start it by hand)" "deploy/install.sh host"
				continue
			fi
			st=$(launchctl print "gui/$(id -u)/$label" 2>/dev/null | awk '$1 == "state" {print $3; exit}')
			case $st in
			running) ok "$s" "launchd agent running" ;;
			"") fail "$s" "launchd agent not loaded" "launchctl bootstrap gui/$(id -u) $plist" ;;
			*) fail "$s" "launchd agent $st" "launchctl kickstart -k gui/$(id -u)/$label; tail -50 $LOGS/$s.log" ;;
			esac
		done
		plist=$AGENTS/phoneborg.pcprov.plist
		[ ! -e "$plist" ] || grep -q admin-token-file "$plist" ||
			warn pcprov "runs without -admin-token-file: the panel's Devices view stays empty" "add it to $plist, then launchctl bootout gui/$(id -u)/phoneborg.pcprov; launchctl bootstrap gui/$(id -u) $plist"
		;;
	esac
	case $kinds in
	*systemd*)
		units="phoneborg-controller phoneborg-pcprov"
		[ ! -e /etc/systemd/system/grafana-server.service.d/phoneborg.conf ] || units="$units prometheus grafana-server"
		for s in $units; do
			st=$(systemctl is-active "$s" 2>/dev/null)
			if [ "$st" = active ]; then ok "$s" "systemd service active"; else fail "$s" "systemd service ${st:-unknown}" "sudo systemctl restart $s; journalctl -u $s -n 50"; fi
		done
		grep -q -- -admin-token-file /etc/systemd/system/phoneborg-pcprov.service 2>/dev/null ||
			warn pcprov "runs without -admin-token-file: the panel's Devices view stays empty" "add -admin-token-file $TOKEN to ExecStart in /etc/systemd/system/phoneborg-pcprov.service, then sudo systemctl daemon-reload && sudo systemctl restart phoneborg-pcprov"
		;;
	esac
	case $kinds in
	*docker*)
		upfix="sudo ${COMPOSE[*]} up -d"
		units="controller pcprov"
		! grep -qs '^COMPOSE_PROFILES=monitoring' "$PB/compose.env" || units="$units prometheus grafana"
		for s in $units; do
			[ "$docker_ok" = 1 ] || {
				fail "$s" "cannot ask Docker for the container" "see the docker line above"
				continue
			}
			st=$(container phoneborg-linux "$s" '{{.State}}')
			case $st in
			running) ok "$s" "container running" ;;
			"") fail "$s" "no container" "$upfix" ;;
			*) fail "$s" "container $st" "$upfix; sudo ${COMPOSE[*]} logs $s" ;;
			esac
		done
		;;
	esac
	if [ "$dev" = 1 ]; then
		for s in phone-low phone-mid controller; do
			st=$([ "$docker_ok" = 1 ] && container phoneborg "$s" '{{.State}}')
			if [ "$st" = running ]; then ok "dev $s" "container running"; else fail "dev $s" "container ${st:-missing}" "make -C $APP cluster-up"; fi
		done
		if [ "$OS" = macos ]; then
			if colima status >/dev/null 2>&1; then
				if colima ssh -- grep -qw binder_linux /proc/modules 2>/dev/null; then ok binder "binder_linux loaded in colima"; else fail binder "no binder module in colima: redroid cannot boot" "sh $APP/deploy/colima-binder.sh"; fi
			fi
		elif grep -qw binder_linux /proc/modules 2>/dev/null || grep -qw binder /proc/filesystems 2>/dev/null; then
			ok binder "binder available"
		else
			fail binder "no binder module: redroid cannot boot" "sudo modprobe binder_linux devices=binder,hwbinder,vndbinder"
		fi
	fi

	# Running.
	if curl -fsS -m 3 -o /dev/null http://127.0.0.1:18080/healthz 2>/dev/null; then
		ok healthz "controller answers on http://127.0.0.1:18080"
	else
		case $kinds in
		*launchd*) fix="tail -50 $LOGS/controller.log" && [ -e "$AGENTS/phoneborg.controller.plist" ] || fix="deploy/install.sh host" ;;
		*systemd*) fix="journalctl -u phoneborg-controller -n 50" ;;
		*docker*) fix="sudo ${COMPOSE[*]} logs controller" ;;
		*) fix="deploy/install.sh host" ;;
		esac
		fail healthz "no controller on http://127.0.0.1:18080" "$fix"
	fi

	# Phones, from the adb server pcprov uses. With the Docker install that
	# is the container's: a host adb server would take the phones from it.
	out=
	case $kinds in
	*docker*)
		id=$([ "$docker_ok" = 1 ] && container phoneborg-linux pcprov '{{if eq .State "running"}}{{.ID}}{{end}}')
		if [ -n "$id" ]; then out=$(dk exec "$id" adb devices 2>/dev/null); else warn phones "pcprov container not running: not asking adb"; fi
		;;
	*) command -v adb >/dev/null && out=$(adb devices 2>/dev/null) ;;
	esac
	while IFS=$'\t' read -r serial state; do
		[ -n "$state" ] || continue
		phones=$((phones + 1))
		case $state in
		device) ok phone "$serial ready" ;;
		unauthorized) warn phone "$serial unauthorized" "unlock it, tap Allow and tick Always allow (no prompt: revoke USB debugging authorisations, replug)" ;;
		offline) warn phone "$serial offline" "replug it; check the cable" ;;
		no\ permissions*) fail phone "$serial: no permissions (USB access)" "$(by_os "" "log out and in for the plugdev group, then " "add a udev rule for the phone, then ")adb kill-server and replug" ;;
		*) warn phone "$serial $state" "boot it into Android" ;;
		esac
	done <<<"$(echo "$out" | sed 1d)"
	if [ "$phones" = 0 ] && { command -v adb >/dev/null || [ -n "$out" ]; }; then
		warn phone "no phones seen by adb" "plug one in with USB debugging on (charge-only cables do not work)"
	fi

	echo
	if [ "$FAILS" -gt 0 ]; then
		echo "$FAILS check(s) failed: fix them from the top, then run doctor again."
		return 1
	fi
	echo "Nothing blocks."
}

if [ "$MODE" = doctor ]; then
	doctor
	exit
fi

# ---------------------------------------------------------------- install

[ "$(id -u)" -ne 0 ] || die "run it as the normal user that owns the phones' adb key, not as root"

# other_help: what to install by hand on a system without apt-get.
other_help() {
	local pkgs
	case $OS_ID in
	*fedora* | *rhel* | *centos*) pkgs="sudo dnf install git make curl openssl rsync file android-tools golang; Docker: https://docs.docker.com/engine/install/fedora/" ;;
	*arch*) pkgs="sudo pacman -S --needed git make curl openssl rsync file android-tools android-udev go docker docker-buildx docker-compose" ;;
	*suse*) pkgs="sudo zypper install git make curl openssl rsync file android-tools go docker docker-buildx docker-compose" ;;
	*) pkgs="git make curl openssl rsync file, adb (android-tools), Go 1.25+, Docker with the buildx and compose plugins" ;;
	esac
	cat <<EOF
install.sh: $OS_NAME has no apt-get: this installer installs packages only on
Debian, Ubuntu and macOS. Install these yourself (Go 1.25 or newer; take it
from https://go.dev/dl/ if your distribution's is older):

  $pkgs

Then follow docs/INSTALL.md from step 3: the service files in deploy/host/
and deploy/docker-compose.linux.yml work on any systemd distribution. Without
a plugdev group, give the service user USB access to the phones with a udev
rule. Check what is ready at any point with: deploy/install.sh doctor
EOF
	exit 1
}

# ---- macOS: Homebrew, the checkout, launchd agents for this user.

install_macos() {
	local brew_prefix minor s
	[ "$MODE" = host ] || die "docker mode needs Linux: Docker on macOS cannot pass USB phones to containers; use: install.sh host"
	# shellcheck disable=SC2016 # the command is printed, not run
	command -v brew >/dev/null ||
		die 'needs Homebrew (https://brew.sh): /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)", then run this again'
	xcode-select -p >/dev/null 2>&1 || die "needs the Xcode command line tools (git, make): xcode-select --install, then run this again"
	brew_prefix=$(brew --prefix)

	step "Packages (Homebrew)"
	minor=$( (go env GOVERSION 2>/dev/null || true) | sed -nE 's/^go1\.([0-9]+).*/\1/p')
	if [ "${minor:-0}" -lt 25 ]; then
		if brew list go >/dev/null 2>&1; then brew upgrade go; else brew install go; fi
	fi
	command -v adb >/dev/null || brew install --cask android-platform-tools
	go version
	adb version | sed -n 2p

	if [ -n "$OWN_CHECKOUT" ]; then
		step "Code in $APP"
		echo "using this checkout as it is (git is up to you)"
	else
		get_code
	fi

	step "llama.cpp for the phones"
	if have_llama; then
		echo "already built in $APP/bin/llama"
	elif [ -n "${LLAMA_FROM:-}" ]; then
		mkdir -p "$APP/bin/llama"
		rsync -a "${LLAMA_FROM%/}/" "$APP/bin/llama/"
		have_llama || die "LLAMA_FROM=$LLAMA_FROM lacks one of: $LLAMA_VARIANTS"
	else
		command -v docker >/dev/null || brew install docker
		if ! docker info >/dev/null 2>&1; then
			if command -v colima >/dev/null; then
				colima start
			elif [ -d /Applications/Docker.app ]; then
				die "Docker Desktop is not running: open -a Docker, wait until it is up, then run this again"
			else
				brew install colima
				colima start --cpu 4 --memory 6 --disk 40
			fi
		fi
		# Homebrew's plugins are not where the docker CLI looks for them.
		for s in buildx compose; do
			docker "$s" version >/dev/null 2>&1 && continue
			brew list "docker-$s" >/dev/null 2>&1 || brew install "docker-$s"
			mkdir -p "$HOME/.docker/cli-plugins"
			ln -sfn "$brew_prefix/lib/docker/cli-plugins/docker-$s" "$HOME/.docker/cli-plugins/docker-$s"
			docker "$s" version >/dev/null
		done
		if grep -qs '"credsStore": *"osxkeychain"' "$HOME/.docker/config.json" &&
			! command -v docker-credential-osxkeychain >/dev/null; then
			brew install docker-credential-helper
		fi
		if [ "$ARCH" = x86_64 ]; then
			docker run --privileged --rm tonistiigi/binfmt --install arm64
			echo "building under QEMU: about an hour"
		fi
		make -C "$APP" llama-all
	fi

	step "Build"
	make -C "$APP" agent pcprov controller pbctl

	mkdir -p "$MODELS" "$(dirname "$TOKEN")" "$LOGS" "$AGENTS"
	get_model_and_token

	step "launchd agents (start at login, restart if they stop)"
	write_agent controller "$APP/bin/controller" -listen :18080 -ollama-listen :11434 -upstream-timeout 600s \
		-admin-token-file "$TOKEN" -state-dir "$STATE" -firmware-check -gateway-access local -trusted-cidrs "$TRUSTED"
	write_agent pcprov "$APP/bin/pcprov" watch -model "$MODELS/$MODEL" -agent-args "-ctx-size 16384" \
		-admin-token-file "$TOKEN" -adb "$(command -v adb)"
	for s in controller pcprov; do
		if launchctl print "gui/$(id -u)/phoneborg.$s" >/dev/null 2>&1; then
			launchctl kickstart -k "gui/$(id -u)/phoneborg.$s"
		else
			launchctl bootstrap "gui/$(id -u)" "$AGENTS/phoneborg.$s.plist"
		fi
	done

	wait_controller "see $LOGS/controller.log"
	cat <<EOF

PhoneBorg is installed (macOS, launchd agents for $USER).

  Web panel     http://127.0.0.1:18080/ui/
  Admin token   cat $TOKEN   (sign in to the panel with it)
  API           http://127.0.0.1:18080/v1  (OpenAI-compatible, model "auto")
  Logs          $LOGS/
  Stop          launchctl bootout gui/\$(id -u)/phoneborg.pcprov; launchctl bootout gui/\$(id -u)/phoneborg.controller

Next: plug in a phone with USB debugging on, unlock it and tap Allow
(tick "Always allow from this computer"). Within two minutes:

  adb devices -l                                    # the phone shows "device"
  $APP/bin/pbctl -token-file $TOKEN nodes   # BENCHMARKING, then ACTIVE
  tail -f $LOGS/pcprov.log            # provisioning as it happens

Then give the phones real models: docs/INSTALL.md#11-models-pools-and-the-router
EOF
}

# write_agent NAME ARGS...: ~/Library/LaunchAgents/phoneborg.NAME.plist,
# unless it exists (your edits are kept).
write_agent() {
	local name=$1 f=$AGENTS/phoneborg.$1.plist a
	shift
	if [ -e "$f" ]; then
		echo "kept $f"
		return
	fi
	{
		cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<!-- PhoneBorg $name, written by deploy/install.sh. After editing:
     launchctl bootout gui/\$(id -u)/phoneborg.$name; launchctl bootstrap gui/\$(id -u) $f -->
<plist version="1.0">
<dict>
	<key>Label</key><string>phoneborg.$name</string>
	<key>ProgramArguments</key>
	<array>
EOF
		for a in "$@"; do printf '\t\t<string>%s</string>\n' "$a"; done
		cat <<EOF
	</array>
	<key>WorkingDirectory</key><string>$APP</string>
	<key>EnvironmentVariables</key>
	<dict><key>PATH</key><string>$(brew --prefix)/bin:/usr/bin:/bin:/usr/sbin:/sbin</string></dict>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><true/>
	<key>ThrottleInterval</key><integer>5</integer>
	<key>StandardOutPath</key><string>$LOGS/$name.log</string>
	<key>StandardErrorPath</key><string>$LOGS/$name.log</string>
</dict>
</plist>
EOF
	} >"$f"
	plutil -lint -s "$f" || die "wrote an invalid $f"
	echo "wrote $f"
}

case $OS in
macos)
	install_macos
	echo
	doctor || true
	exit
	;;
other) other_help ;;
esac

# ---- Debian and Ubuntu.

HOST_IP=${HOST_IP:-$(hostname -I | awk '{print $1}')}
sudo -v

# The two modes share ports and the phones' adb server: only one may run.
if [ "$MODE" = docker ]; then
	for s in phoneborg-controller phoneborg-pcprov prometheus grafana-server; do
		! systemctl is-active -q "$s" ||
			die "$s runs on this host; stop it first: sudo systemctl disable --now $s"
	done
elif command -v docker >/dev/null &&
	[ -n "$(sudo docker ps -q --filter label=com.docker.compose.project=phoneborg-linux)" ]; then
	die "the Docker install runs; stop it first: sudo ${COMPOSE[*]} --profile monitoring down"
fi

step "System packages"
apt_get update
apt_get install -y --no-upgrade git make curl ca-certificates openssl adb rsync file
if ! id -nG "$USER" | grep -qw plugdev; then
	sudo usermod -aG plugdev "$USER"
	RELOGIN=1
fi

step "Folders in $PB"
sudo mkdir -p "$PB/state/models"
sudo chown "$USER": "$PB" "$PB/state" "$PB/state/models"
mkdir -p "$HOME/.android"

get_code

docker_ready() {
	sudo docker buildx version >/dev/null 2>&1 &&
		{ [ "$MODE" != docker ] || sudo docker compose version >/dev/null 2>&1; }
}

install_docker() {
	if command -v docker >/dev/null && docker_ready; then
		return
	fi
	step "Docker"
	# Docker from the distribution (docker.io): add its plugin packages, as
	# Docker's own packages would conflict with it.
	if dpkg -s docker.io >/dev/null 2>&1; then
		apt_get install -y --no-upgrade docker-buildx || true
		if [ "$MODE" = docker ]; then
			apt_get install -y --no-upgrade docker-compose-v2 || apt_get install -y --no-upgrade docker-compose || true
		fi
		docker_ready && return
		die "docker.io from $OS_NAME lacks the buildx or compose v2 plugin (Debian 12 has neither). Remove it (sudo apt remove docker.io) and run this again to get Docker from Docker's repository, or skip the build with LLAMA_FROM"
	fi
	# shellcheck source=/dev/null
	. /etc/os-release
	sudo install -m 0755 -d /etc/apt/keyrings
	sudo curl -fsSL "https://download.docker.com/linux/$ID/gpg" -o /etc/apt/keyrings/docker.asc
	echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/$ID $VERSION_CODENAME stable" |
		sudo tee /etc/apt/sources.list.d/docker.list >/dev/null
	apt_get update
	apt_get install -y --no-upgrade docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
	sudo usermod -aG docker "$USER"
	RELOGIN=1
}

step "llama.cpp for the phones"
if have_llama; then
	echo "already built in $APP/bin/llama"
elif [ -n "${LLAMA_FROM:-}" ]; then
	mkdir -p "$APP/bin/llama"
	rsync -a "${LLAMA_FROM%/}/" "$APP/bin/llama/"
	have_llama || die "LLAMA_FROM=$LLAMA_FROM lacks one of: $LLAMA_VARIANTS"
else
	install_docker
	# The phones are arm64: on an x86-64 host the build runs under QEMU.
	if [ "$ARCH" = x86_64 ]; then
		sudo docker run --privileged --rm tonistiigi/binfmt --install arm64
		echo "building under QEMU: about an hour"
	fi
	sudo make -C "$APP" llama-all
	sudo chown -R "$USER": "$APP/bin/llama"
fi

get_model_and_token

# put_file DST: installs stdin as DST unless DST exists (your edits are kept).
put_file() {
	if sudo test -e "$1"; then
		echo "kept $1"
		cat >/dev/null
	else
		sudo tee "$1" >/dev/null
		echo "wrote $1"
	fi
}

grafana_url=http://127.0.0.1:3000
[ "$GRAFANA" = 1 ] || grafana_url=

if [ "$MODE" = host ]; then
	step "Go"
	export PATH=$PATH:/usr/local/go/bin
	minor=$( (go env GOVERSION 2>/dev/null || true) | sed -nE 's/^go1\.([0-9]+).*/\1/p')
	if [ "${minor:-0}" -lt 25 ]; then
		sudo rm -rf /usr/local/go
		curl -fsSL "https://go.dev/dl/go$GO_VERSION.linux-$(dpkg --print-architecture).tar.gz" |
			sudo tar -C /usr/local -xz
		# shellcheck disable=SC2016 # $PATH expands at login
		grep -qs /usr/local/go/bin "$HOME/.profile" ||
			echo 'export PATH=$PATH:/usr/local/go/bin' >>"$HOME/.profile"
	fi
	go version

	step "Build"
	make -C "$APP" agent pcprov controller pbctl

	step "Services"
	for s in phoneborg-controller phoneborg-pcprov; do
		sed -e "s/__USER__/$USER/" \
			-e "s|-trusted-cidrs 127.0.0.0/8,::1/128|-trusted-cidrs $TRUSTED|" \
			-e "s|-grafana-url http://127.0.0.1:3000|${grafana_url:+-grafana-url $grafana_url}|" \
			"$APP/deploy/host/$s.service" | put_file "/etc/systemd/system/$s.service"
	done
	sudo systemctl daemon-reload
	sudo systemctl enable -q phoneborg-controller phoneborg-pcprov
	sudo systemctl restart phoneborg-controller phoneborg-pcprov
	# A plain file, never through an old link to bin/pbctl.
	sudo rm -f /usr/local/bin/pbctl
	printf '#!/bin/sh\nexec %s/bin/pbctl -token-file %s/admin-token "$@"\n' "$APP" "$PB" |
		sudo tee /usr/local/bin/pbctl >/dev/null
	sudo chmod 755 /usr/local/bin/pbctl

	if [ "$GRAFANA" = 1 ]; then
		step "Prometheus and Grafana"
		apt_get install -y --no-upgrade prometheus gpg
		if [ ! -e /etc/apt/sources.list.d/grafana.list ]; then
			sudo mkdir -p /etc/apt/keyrings
			curl -fsSL https://apt.grafana.com/gpg.key | gpg --dearmor | sudo tee /etc/apt/keyrings/grafana.gpg >/dev/null
			echo "deb [signed-by=/etc/apt/keyrings/grafana.gpg] https://apt.grafana.com stable main" |
				sudo tee /etc/apt/sources.list.d/grafana.list >/dev/null
			apt_get update
		fi
		apt_get install -y --no-upgrade grafana
		# The package's own prometheus.yml does not scrape PhoneBorg: replace it once.
		if ! grep -qs phoneborg-controller /etc/prometheus/prometheus.yml; then
			sudo cp -n /etc/prometheus/prometheus.yml /etc/prometheus/prometheus.yml.orig 2>/dev/null || true
			sudo cp "$APP/deploy/host/prometheus.yml" /etc/prometheus/prometheus.yml
		fi
		grep -qs created-timestamp-zero-ingestion /etc/default/prometheus ||
			sudo sed -i 's|^ARGS="|ARGS="--enable-feature=created-timestamp-zero-ingestion |' /etc/default/prometheus
		put_file /etc/grafana/provisioning/datasources/phoneborg.yml <"$APP/deploy/host/grafana-datasource.yml"
		put_file /etc/grafana/provisioning/dashboards/phoneborg.yml <"$APP/deploy/host/grafana-dashboards.yml"
		sudo mkdir -p /etc/systemd/system/grafana-server.service.d
		sed "s/__HOST__/$HOST_IP/" "$APP/deploy/host/grafana-phoneborg.conf" |
			put_file /etc/systemd/system/grafana-server.service.d/phoneborg.conf
		sudo systemctl daemon-reload
		sudo systemctl enable -q prometheus grafana-server
		sudo systemctl restart prometheus grafana-server
	fi
else
	install_docker
	step "Containers"
	put_file "$PB/compose.env" <<EOF
# Settings for deploy/docker-compose.linux.yml, written by deploy/install.sh.
PB_UID=$(id -u)
PB_GID=$(id -g)
PB_PLUGDEV_GID=$(getent group plugdev | cut -d: -f3)
PB_ADB_HOME=$HOME/.android
PB_HOST=$HOST_IP
PB_TRUSTED=$TRUSTED
PB_GRAFANA_URL=$grafana_url
COMPOSE_PROFILES=${grafana_url:+monitoring}
EOF
	sudo chown "$USER": "$PB/compose.env"
	# A host adb server would hold the phones' USB interfaces.
	adb kill-server 2>/dev/null || true
	sudo env PB_VERSION="$(date +%Y%m%d%H%M)" "${COMPOSE[@]}" up -d --build
	sudo rm -f /usr/local/bin/pbctl
	# shellcheck disable=SC2016 # expands in the wrapper
	printf '#!/bin/sh\n# pbctl inside the controller container (deploy/install.sh docker).\nD=docker; docker info >/dev/null 2>&1 || D="sudo docker"\nexec $D compose --env-file %s/compose.env -f %s/deploy/docker-compose.linux.yml exec -T controller pbctl -token-file %s/admin-token "$@"\n' "$PB" "$APP" "$PB" |
		sudo tee /usr/local/bin/pbctl >/dev/null
	sudo chmod 755 /usr/local/bin/pbctl
fi

wait_controller "see the logs (docs/INSTALL.md#if-something-is-off)"

if [ "$MODE" = host ]; then
	logs="journalctl -u phoneborg-pcprov -f"
	devices="adb devices -l"
else
	logs="sudo ${COMPOSE[*]} logs -f pcprov"
	devices="sudo ${COMPOSE[*]} exec pcprov adb devices -l"
fi
cat <<EOF

PhoneBorg is installed ($MODE).

  Web panel     http://$HOST_IP:18080/ui/
  Admin token   cat $PB/admin-token   (sign in to the panel with it)
  API           http://$HOST_IP:18080/v1  (OpenAI-compatible, model "auto")

Next: plug in a phone with USB debugging on, unlock it and tap Allow
(tick "Always allow from this computer"). Within two minutes:

  $devices     # the phone shows "device"
  pbctl nodes                          # BENCHMARKING, then ACTIVE
  $logs   # provisioning as it happens

Then give the phones real models: docs/INSTALL.md#11-models-pools-and-the-router
EOF
if [ -n "$RELOGIN" ]; then
	echo
	echo "Log out and in once: you were added to the plugdev or docker group."
fi
echo
doctor || true
