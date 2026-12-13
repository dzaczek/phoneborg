#!/usr/bin/env bash
# PhoneBorg installer and checker (docs/INSTALL.md#installer).
#
#   deploy/install.sh host     Debian/Ubuntu: systemd services (a PC, a NUC or a VM with USB passthrough)
#                              macOS: launchd agents for your user, built in the checkout
#   deploy/install.sh docker   Debian/Ubuntu: the same cluster in Docker containers
#   deploy/install.sh doctor   runs deploy/doctor.sh: what is ready and what blocks
#   deploy/install.sh autostart on|off
#                              macOS: whether the launchd agents start at login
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
#   AUTOSTART=0          macOS: the agents run now but do not start at login or restart
#                        when they stop (switch later: install.sh autostart on|off)
#   BRANCH=<branch>      the branch to clone and take doctor.sh from (default main); give
#                        it to bash: curl ... | BRANCH=<branch> bash -s -- host
set -euo pipefail

MODE=${1:-}
REPO=${REPO:-https://github.com/dzaczek/phoneborg}
BRANCH=${BRANCH:-main}
DOCTOR_URL=https://raw.githubusercontent.com/dzaczek/phoneborg/$BRANCH/deploy/doctor.sh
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
autostart) [ "${2:-}" = on ] || [ "${2:-}" = off ] || die "usage: install.sh autostart on|off" ;;
*) die "usage: install.sh host|docker|doctor|autostart (see the top of this file for settings)" ;;
esac

# doctor: the doctor.sh next to this script, else the one on GitHub.
if [ "$MODE" = doctor ]; then
	src=${BASH_SOURCE[0]:-}
	if [ -f "$src" ] && [ -f "$(dirname "$src")/doctor.sh" ]; then
		exec bash "$(dirname "$src")/doctor.sh"
	fi
	curl -fsSL "$DOCTOR_URL" | bash
	exit
fi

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
		git clone -b "$BRANCH" "$REPO" "$APP"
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
		curl -fsS -o /dev/null http://127.0.0.1:18080/healthz 2>/dev/null && break
		sleep 2
	done
	curl -fsS -o /dev/null http://127.0.0.1:18080/healthz || die "the controller does not answer on :18080; $1"
	echo "controller: ok"
}

# run_doctor: the checks, from the checkout just installed.
run_doctor() {
	echo
	if [ -f "$APP/deploy/doctor.sh" ]; then
		PHONEBORG_DIR=$APP bash "$APP/deploy/doctor.sh" || true
	else
		echo "no deploy/doctor.sh in $APP; check with: curl -fsSL $DOCTOR_URL | PHONEBORG_DIR=$APP bash"
	fi
}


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
rule. Check what is ready at any point with: deploy/doctor.sh
EOF
	exit 1
}

# ---- macOS: Homebrew, the checkout, launchd agents for this user.

install_macos() {
	local brew_prefix minor s
	[ "$MODE" = host ] || die "docker mode needs Linux: Docker on macOS cannot pass USB phones to containers; use: install.sh host"
	case ${AUTOSTART:-1} in 0 | 1) ;; *) die "AUTOSTART is 0 or 1" ;; esac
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
			elif command -v podman >/dev/null; then
				# Not colima next to podman: a second VM would take its memory.
				# shellcheck disable=SC2016 # the command is printed, not run
				die 'docker does not reach podman: podman machine start; export DOCKER_HOST=unix://$(podman machine inspect --format "{{.ConnectionInfo.PodmanSocket.Path}}"), then run this again (or skip the build with LLAMA_FROM)'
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

	step "launchd agents"
	write_agent controller "$APP/bin/controller" -listen :18080 -ollama-listen :11434 -upstream-timeout 600s \
		-admin-token-file "$TOKEN" -state-dir "$STATE" -firmware-check -gateway-access local -trusted-cidrs "$TRUSTED"
	write_agent pcprov "$APP/bin/pcprov" watch -model "$MODELS/$MODEL" -agent-args "-ctx-size 16384" \
		-admin-token-file "$TOKEN" -adb "$(command -v adb)"
	# Kept plists get AUTOSTART only when it is given.
	[ -z "${AUTOSTART:-}" ] || set_autostart "$AUTOSTART"
	for s in controller pcprov; do
		if launchctl print "gui/$(id -u)/phoneborg.$s" >/dev/null 2>&1; then
			launchctl kickstart -k "gui/$(id -u)/phoneborg.$s"
		else
			launchctl bootstrap "gui/$(id -u)" "$AGENTS/phoneborg.$s.plist"
			# Without RunAtLoad, loading does not start it.
			[ "${AUTOSTART:-1}" = 1 ] || launchctl kickstart "gui/$(id -u)/phoneborg.$s"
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
	local name=$1 f=$AGENTS/phoneborg.$1.plist a at=true
	shift
	if [ -e "$f" ]; then
		echo "kept $f"
		return
	fi
	[ "${AUTOSTART:-1}" = 1 ] || at=false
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
	<key>RunAtLoad</key><$at/>
	<key>KeepAlive</key><$at/>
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

# set_autostart 1|0: whether the agents start at login and restart when
# they stop. launchd reads a plist when it loads it: a loaded agent is
# reloaded, and keeps running.
set_autostart() {
	local b=false s f svc
	[ "$1" != 1 ] || b=true
	for s in controller pcprov; do
		f=$AGENTS/phoneborg.$s.plist
		svc=gui/$(id -u)/phoneborg.$s
		[ -e "$f" ] || die "no $f: install first with install.sh host"
		[ "$(plutil -extract RunAtLoad raw -o - "$f" 2>/dev/null)" != $b ] ||
			[ "$(plutil -extract KeepAlive raw -o - "$f" 2>/dev/null)" != $b ] || continue
		plutil -replace RunAtLoad -bool $b "$f"
		plutil -replace KeepAlive -bool $b "$f"
		launchctl print "$svc" >/dev/null 2>&1 || continue
		launchctl bootout "$svc"
		for _ in 1 2 3 4 5 6 7 8 9 10; do
			launchctl print "$svc" >/dev/null 2>&1 || break
			sleep 1
		done
		launchctl bootstrap "gui/$(id -u)" "$f"
		launchctl kickstart "$svc"
	done
}

if [ "$MODE" = autostart ]; then
	[ "$OS" = macos ] || die "autostart is for the macOS agents; on Linux: sudo systemctl enable|disable phoneborg-controller phoneborg-pcprov"
	if [ "$2" = on ]; then set_autostart 1; else set_autostart 0; fi
	echo "phoneborg.controller and phoneborg.pcprov: start at login $2"
	exit
fi

case $OS in
macos)
	install_macos
	run_doctor
	exit
	;;
other) other_help ;;
esac

# ---- Debian and Ubuntu.

HOST_IP=${HOST_IP:-$(hostname -I | awk '{print $1}')}
# Not sudo -v: with a NOPASSWD rule and a locked password (cloud images)
# it still asks for the password.
sudo true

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
run_doctor
