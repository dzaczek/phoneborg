#!/usr/bin/env bash
# PhoneBorg doctor (docs/INSTALL.md#doctor): what is ready and what blocks,
# one OK, WARN or FAIL line per check with the command that fixes it.
# It changes nothing and exits 1 if a check fails.
#
#   deploy/doctor.sh
#   curl -fsSL https://raw.githubusercontent.com/dzaczek/phoneborg/main/deploy/doctor.sh | bash
#
# It checks one of two layouts and names it on its first line:
#   installer  what deploy/install.sh made: /srv/phoneborg on Linux; on macOS
#              a checkout run by the launchd agents phoneborg.controller/pcprov
#   clone      a plain clone as in docs/QUICKSTART.md: bin/ and models/ in the
#              clone, the token in ~/.config/phoneborg/admin-token, the
#              controller started by hand
#
# Settings (environment variables):
#   PHONEBORG_DIR=<dir>  the checkout to check (default: the one this script is in,
#                        else the current directory if it is one, else
#                        /srv/phoneborg/app on Linux, else ~/phoneborg)
#   DEV=1                also check the emulated phones (deploy/docker-compose.yml)

# Shared with install.sh (copied, so that both work through curl).
GO_VERSION=${GO_VERSION:-1.27.1}
MODEL=qwen2.5-0.5b-instruct-q4_k_m.gguf
MODEL_URL=https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF/resolve/main/$MODEL
LLAMA_VARIANTS="armv8.2-a+dotprod+fp16 armv8.2-a+fp16 armv8-a"
USER=${USER:-$(id -un)}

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
*)
	echo "doctor.sh: unsupported system $(uname -s): PhoneBorg runs on Linux and macOS" >&2
	exit 1
	;;
esac

# is_checkout DIR: DIR holds the PhoneBorg code.
is_checkout() { grep -qs '^module github.com/dzaczek/phoneborg' "$1/go.mod"; }

src=${BASH_SOURCE[0]:-}
if [ -n "${PHONEBORG_DIR:-}" ]; then
	APP=${PHONEBORG_DIR%/}
elif [ -f "$src" ] && is_checkout "$(dirname "$src")/.."; then
	APP=$(cd "$(dirname "$src")/.." && pwd)
elif is_checkout "$PWD"; then
	APP=$PWD
elif [ "$OS" != macos ] && [ -d /srv/phoneborg/app ]; then
	APP=/srv/phoneborg/app
else
	APP=$HOME/phoneborg
fi

# The layout, and where it keeps things.
AGENTS=$HOME/Library/LaunchAgents
LOGS=$HOME/Library/Logs/phoneborg
TOKEN=$HOME/.config/phoneborg/admin-token
MODELS=$APP/models
LAYOUT=clone
if [ "$OS" = macos ]; then
	if grep -qs "<string>$APP</string>" "$AGENTS/phoneborg.controller.plist"; then
		LAYOUT=installer
		MODELS=$APP/state/models
	fi
elif [ "$APP" -ef /srv/phoneborg/app ]; then
	LAYOUT=installer
	PB=/srv/phoneborg
	MODELS=$PB/state/models
	TOKEN=$PB/admin-token
	COMPOSE=(docker compose --env-file "$PB/compose.env" -f "$APP/deploy/docker-compose.linux.yml")
fi
# How the controller is started by hand (docs/QUICKSTART.md).
BY_HAND="cd $APP && bin/controller -admin-token-file $TOKEN -state-dir state"
# The installer, by absolute path; without a checkout, from GitHub.
INSTALL="$APP/deploy/install.sh"
[ -f "$INSTALL" ] || INSTALL="curl -fsSL https://raw.githubusercontent.com/dzaczek/phoneborg/main/deploy/install.sh | bash -s --"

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
	local kinds="" dev=${DEV:-0} docker_ok=0 need_go=1 need_adb=1 need_build=0 need_docker=0 need_compose=0
	local gomod want have minor fix st missing s label plist at units upfix id out serial state phones=0 su="" llama_missing="" adb_was where asked
	local gopath="" mode=host

	if [ "$LAYOUT" = installer ]; then
		case $OS in
		macos) kinds=" launchd" ;;
		*)
			[ ! -e /etc/systemd/system/phoneborg-controller.service ] || kinds="$kinds systemd"
			[ ! -e "$PB/compose.env" ] || kinds="$kinds docker"
			;;
		esac
	fi
	# The Docker install builds and runs everything in containers.
	if [ "$kinds" = " docker" ]; then
		need_go=0
		need_adb=0
		need_compose=1
	fi
	for s in $LLAMA_VARIANTS; do
		[ -x "$APP/bin/llama/$s/llama-server" ] || llama_missing="$llama_missing $s"
	done
	[ -z "$llama_missing" ] || need_build=1
	[ "$kinds" != " docker" ] || mode=docker
	# Go in /usr/local/go is on PATH only in login shells (~/.profile): the
	# fixes that run go say so.
	if [ "$OS" != macos ]; then
		# shellcheck disable=SC2016 # expands where the fix is pasted
		command -v go >/dev/null || [ ! -x /usr/local/go/bin/go ] || gopath='PATH=$PATH:/usr/local/go/bin '
		PATH=$PATH:/usr/local/go/bin
	fi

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

	case $LAYOUT in
	installer) where=${PB:-$APP} ;;
	*) where=$APP ;;
	esac
	echo "PhoneBorg doctor: $LAYOUT layout, $where${kinds:+ (install:$kinds)}"
	echo

	case $OS in
	macos | debian) ok system "$OS_NAME, $ARCH" ;;
	*) warn system "$OS_NAME, $ARCH: the installer installs packages only on Debian, Ubuntu and macOS" "$INSTALL host prints the packages for this system" ;;
	esac

	# Go, against go.mod. The Docker install builds in containers.
	gomod=$(sed -nE 's/^go ([0-9.]+).*/\1/p' "$APP/go.mod" 2>/dev/null)
	gomod=${gomod:-1.25.0}
	want=$(echo "$gomod" | cut -d. -f2)
	have=$(go env GOVERSION 2>/dev/null)
	minor=$(echo "$have" | sed -nE 's/^go1\.([0-9]+).*/\1/p')
	case $ARCH in x86_64) s=amd64 ;; *) s=arm64 ;; esac
	fix=$(by_os "brew install go || brew upgrade go" \
		"sudo rm -rf /usr/local/go && curl -fsSL https://go.dev/dl/go$GO_VERSION.linux-$s.tar.gz | sudo tar -C /usr/local -xz" \
		"install Go $gomod or newer: https://go.dev/dl/")
	if [ "$need_go" = 0 ]; then
		:
	elif [ -z "$have" ]; then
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
		# Debian, Ubuntu: Docker's packages, as install.sh installs them.
		fix=
		if [ "$OS" = debian ]; then
			# shellcheck source=/dev/null
			fix=$(. /etc/os-release && echo "sudo install -m 0755 -d /etc/apt/keyrings && sudo curl -fsSL https://download.docker.com/linux/$ID/gpg -o /etc/apt/keyrings/docker.asc && echo 'deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/$ID $VERSION_CODENAME stable' | sudo tee /etc/apt/sources.list.d/docker.list && sudo apt-get update && sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin && sudo usermod -aG docker $USER")
		fi
		bad $need_docker docker "not installed (builds llama.cpp; runs docker mode and the emulated phones)" \
			"$(by_os "brew install docker colima && colima start --cpu 4 --memory 6" \
				"$fix" \
				"install Docker Engine with the buildx and compose plugins: https://docs.docker.com/engine/install/")"
	else
		if [ "$docker_ok" = 1 ]; then
			ok docker "daemon $(dk version --format '{{.Server.Version}}' 2>/dev/null) reachable (context $(docker context show 2>/dev/null))"
			if [ "$DK_SUDO" = 0 ]; then
				:
			elif id -nG "$USER" | grep -qw docker && ! id -nG | grep -qw docker; then
				# In the group, but this login session predates it.
				warn docker-group "Docker works only with sudo in this session: $USER joined the docker group after logging in" "log out and in (or newgrp docker)"
			else
				warn docker-group "Docker works only with sudo for $USER" "sudo usermod -aG docker $USER, then log out and in"
			fi
		elif [ "$OS" = macos ]; then
			# shellcheck disable=SC2016 # expands where the fix is pasted
			if command -v colima >/dev/null; then fix="colima start"; elif [ -d /Applications/Docker.app ]; then fix="open -a Docker"; elif command -v podman >/dev/null; then fix='podman machine start; export DOCKER_HOST=unix://$(podman machine inspect --format "{{.ConnectionInfo.PodmanSocket.Path}}")'; else fix="brew install colima && colima start --cpu 4 --memory 6"; fi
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
	elif [ "$LAYOUT" = installer ]; then
		fail code "no checkout at $APP" "$INSTALL $mode"
	else
		fail code "no checkout at $APP" "git clone https://github.com/dzaczek/phoneborg $APP (or set PHONEBORG_DIR to your clone)"
	fi
	if [ "$kinds" != " docker" ]; then
		missing=
		for s in controller pcprov pbctl node-agent-android-arm64; do
			[ -x "$APP/bin/$s" ] || missing="$missing $s"
		done
		if [ -z "$missing" ]; then ok binaries "bin/controller, pcprov, pbctl, node-agent-android-arm64"; else fail binaries "missing in $APP/bin:$missing" "${gopath}make -C $APP agent pcprov controller pbctl"; fi
	fi
	if [ -n "$llama_missing" ]; then
		if [ "$LAYOUT" = installer ]; then
			fix="${su}make -C $APP llama-all (needs Docker with buildx), or LLAMA_FROM=<dir|user@host:path> $APP/deploy/install.sh $mode"
		else
			fix="${su}make -C $APP llama-all (needs Docker with buildx), or copy a bin/llama directory built elsewhere to $APP/bin/llama"
		fi
		fail llama "missing in bin/llama:$llama_missing" "$fix"
	elif command -v file >/dev/null && ! file -L "$APP/bin/llama/armv8-a/llama-server" | grep -q aarch64; then
		fail llama "bin/llama is not arm64" "rm -rf $APP/bin/llama && ${su}make -C $APP llama-all"
	else
		ok llama "3 arm64 variants in bin/llama"
	fi
	if [ -s "$MODELS/$MODEL" ]; then
		ok model "$MODELS/$MODEL ($(du -h "$MODELS/$MODEL" | cut -f1))"
	elif [ "$LAYOUT" = clone ]; then
		fail model "no bootstrap model in $MODELS" "make -C $APP models/$MODEL"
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
				warn "$s" "no launchd agent (fine if you start it by hand)" "$INSTALL host"
				continue
			fi
			if [ "$(plutil -extract RunAtLoad raw -o - "$plist" 2>/dev/null)" = true ]; then
				at="starts at login"
			else
				at="not at login: $APP/deploy/install.sh autostart on to change"
			fi
			st=$(launchctl print "gui/$(id -u)/$label" 2>/dev/null | awk '$1 == "state" {sub(/^[^=]*= /, ""); print; exit}')
			case $st in
			running) ok "$s" "launchd agent running ($at)" ;;
			"") fail "$s" "launchd agent not loaded" "launchctl bootstrap gui/$(id -u) $plist" ;;
			*) fail "$s" "launchd agent $st ($at)" "launchctl kickstart -k gui/$(id -u)/$label; tail -50 $LOGS/$s.log" ;;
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
			# pcprov Requires= the controller: restart them together.
			case $s in phoneborg-*) fix="sudo systemctl restart phoneborg-controller phoneborg-pcprov" ;; *) fix="sudo systemctl restart $s" ;; esac
			if [ "$st" = active ]; then ok "$s" "systemd service active"; else fail "$s" "systemd service ${st:-unknown}" "$fix; journalctl -u $s -n 50"; fi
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
		*launchd*) fix="tail -50 $LOGS/controller.log" && [ -e "$AGENTS/phoneborg.controller.plist" ] || fix="$INSTALL host" ;;
		*systemd*) fix="journalctl -u phoneborg-controller -n 50" ;;
		*docker*) fix="sudo ${COMPOSE[*]} logs controller" ;;
		*) if [ "$LAYOUT" = clone ]; then fix="start it: $BY_HAND"; else fix="$INSTALL $mode"; fi ;;
		esac
		fail healthz "no controller on http://127.0.0.1:18080" "$fix"
	fi

	# Phones, from the adb server pcprov uses. With the Docker install that
	# is the container's: a host adb server would take the phones from it.
	out=
	asked=1
	case $kinds in
	*docker*)
		id=$([ "$docker_ok" = 1 ] && container phoneborg-linux pcprov '{{if eq .State "running"}}{{.ID}}{{end}}')
		if [ -n "$id" ]; then out=$(dk exec "$id" adb devices 2>/dev/null); else
			warn phones "pcprov container not running: not asking adb"
			asked=0
		fi
		;;
	*)
		if command -v adb >/dev/null; then
			# adb devices starts a server if none runs: stop it again after.
			adb_was=$(pgrep -x adb)
			out=$(adb devices 2>/dev/null)
			[ -n "$adb_was" ] || adb kill-server >/dev/null 2>&1
		fi
		;;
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
	if [ "$phones" = 0 ] && [ "$asked" = 1 ] && { command -v adb >/dev/null || [ -n "$out" ]; }; then
		warn phone "no phones seen by adb" "plug one in with USB debugging on (charge-only cables do not work)"
	fi

	echo
	if [ "$FAILS" -gt 0 ]; then
		echo "$FAILS check(s) failed: fix them from the top, then run doctor again."
		return 1
	fi
	echo "Nothing blocks."
}

doctor
