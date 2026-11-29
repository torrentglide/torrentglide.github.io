#!/bin/sh
# Sets up TorrentGlide's torrent service on macOS and Linux: downloads rqbit
# (https://github.com/ikatson/rqbit), checks it against the sha256 GitHub
# publishes for it, installs TorrentGlide's native messaging host
# (io.github.torrentglide) for Chrome, Edge, Brave, Vivaldi, Chromium and
# Firefox, and starts rqbit, whose HTTP API is then on http://127.0.0.1:3030.
#
# Nothing starts at login. The extension asks the host to start rqbit when
# its page finds it not running, and rqbit runs until you log out.
#
#   macOS  ~/Library/Application Support/TorrentGlide
#   Linux  ~/.local/share/torrentglide
#
#   sh install.sh                 install, update or repair, and start rqbit
#   sh install.sh --rqbit <file>  the same with that rqbit binary, no download
#                                 (the macOS .pkg, which carries a signed one)
#   sh install.sh --uninstall     remove the host, its manifests and rqbit
#   sh install.sh --host-only     write the host and its manifests, nothing else
#
# TorrentGlide's Start window runs it from the landing page's site:
#   curl -fsSL https://torrentglide.github.io/install.sh | sh
#   curl -fsSL https://torrentglide.github.io/install.sh | sh -s -- --uninstall
#   (on Linux it shows `wget -qO-`: a fresh Ubuntu has no curl)
#
# Environment (optional):
#   TORRENTGLIDE_RQBIT_VERSION  rqbit release to install (default v9.1.0)
#   TORRENTGLIDE_URL            where rqbit listens (default http://127.0.0.1:3030)
#
# Everything happens in main, so a `curl | sh` cut off mid-download runs nothing.

set -eu

name=torrentglide
host_name=io.github.torrentglide
host_version=1.0.0
repo=ikatson/rqbit
default_version=v9.1.0
# Who may run the host: the Chrome Web Store's TorrentGlide (Edge, Brave and
# Vivaldi install it from there too), and the Firefox add-on's gecko id.
chrome_origin=chrome-extension://ankgbfpkdlajgojmgijifehjbkfekhpb/
firefox_id=@rangeglide

say() { printf '%s: %s\n' "$name" "$*"; }
warn() { printf '%s: warning: %s\n' "$name" "$*" >&2; }
die() {
	printf '%s: error: %s\n' "$name" "$*" >&2
	exit 1
}

usage() {
	cat <<EOF
Usage: install.sh [--rqbit <file> | --uninstall | --host-only]

Downloads rqbit $default_version, installs TorrentGlide's native messaging host
($host_name) for Chrome, Edge, Brave, Vivaldi, Chromium and Firefox,
and starts rqbit with its HTTP API on http://127.0.0.1:3030. Nothing starts at
login: TorrentGlide asks the host to start rqbit when it needs it.

  --rqbit <file>  install that rqbit binary instead of downloading one
  --uninstall     remove the host, its manifests and rqbit
                  (downloaded files and rqbit's torrent list are kept)
  --host-only     write the host and its manifests, nothing else

Environment:
  TORRENTGLIDE_RQBIT_VERSION  rqbit release to install (default $default_version)
  TORRENTGLIDE_URL            where rqbit listens (default http://127.0.0.1:3030)
EOF
}

setup_paths() {
	case $(uname -s) in
	Darwin)
		os=macos
		asset=rqbit-osx-universal
		app_dir="$HOME/Library/Application Support/TorrentGlide"
		;;
	Linux)
		os=linux
		case $(uname -m) in
		x86_64 | amd64) asset=rqbit-linux-amd64 ;;
		aarch64 | arm64) asset=rqbit-linux-arm64 ;;
		armv7* | armv8l) asset=rqbit-linux-arm-v7 ;;
		*) die "rqbit has no Linux build for $(uname -m)" ;;
		esac
		config_home=${XDG_CONFIG_HOME:-$HOME/.config}
		app_dir=${XDG_DATA_HOME:-$HOME/.local/share}/$name
		;;
	*) die "unsupported system $(uname -s); on Windows, use install.ps1" ;;
	esac
	bin="$app_dir/rqbit"
	host="$app_dir/torrentglide-host"
	log="$app_dir/rqbit.log"
}

setup_fetch() {
	if command -v curl >/dev/null 2>&1; then
		fetch() { curl -fsSL --retry 3 --connect-timeout 20 "$1"; }
		if [ -t 2 ]; then progress=--progress-bar; else progress=-sS; fi
		fetch_file() { curl -fL --retry 3 --connect-timeout 20 "$progress" -o "$2" "$1"; }
	elif command -v wget >/dev/null 2>&1; then
		fetch() { wget -q -T 20 -O - "$1"; }
		fetch_file() { wget -q -T 20 -O "$2" "$1"; }
	else
		die "curl or wget is needed to download rqbit"
	fi
}

sha256() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$1"
	elif command -v shasum >/dev/null 2>&1; then
		shasum -a 256 "$1"
	fi | awk '{ print $1 }'
}

# Sets tag, url and digest (the sha256 GitHub recorded for the asset, or
# empty when the API is out of reach).
resolve_release() {
	version=${TORRENTGLIDE_RQBIT_VERSION:-$default_version}
	tag=v${version#v}
	url="https://github.com/$repo/releases/download/$tag/$asset"
	digest=
	release_url="https://api.github.com/repos/$repo/releases/tags/$tag"
	if json=$(fetch "$release_url" 2>/dev/null); then
		# One "key": value per line; the digest is the one that follows the
		# asset's name (an asset without one says null).
		# shellcheck disable=SC2020 # each of , { } becomes a newline
		asset_digest=$(printf '%s\n' "$json" | tr ',{}' '\n\n\n' | awk -v want="\"$asset\"" '
			/"name":/ { v = $0; sub(/.*"name": */, "", v); found = (v == want); seen = seen || found; next }
			found && /"digest":/ { v = $0; sub(/.*"digest": */, "", v); gsub(/"/, "", v); digest = v }
			END { if (seen) print (digest == "" ? "null" : digest) }')
		case $asset_digest in
		"") die "rqbit $tag has no $asset download" ;;
		sha256:*) digest=${asset_digest#sha256:} ;;
		*) warn "GitHub has no sha256 for $asset, so the download isn't checked" ;;
		esac
	else
		warn "couldn't reach the GitHub API, so the download can't be checked against its published sha256"
	fi
}

# Leaves a checked, runnable binary in $new_bin, or sets new_bin empty when
# the installed one is already that version.
download_rqbit() {
	new_bin=
	installed=$("$bin" --version 2>/dev/null) || installed=
	if [ "$installed" = "rqbit ${tag#v}" ]; then
		say "rqbit ${tag#v} is already installed"
		return
	fi
	mkdir -p "$app_dir"
	tmp="$app_dir/rqbit.download"
	say "downloading $url"
	fetch_file "$url" "$tmp" || die "couldn't download $url"
	if [ -n "$digest" ]; then
		actual=$(sha256 "$tmp")
		if [ -z "$actual" ]; then
			warn "neither sha256sum nor shasum is installed, so the download isn't checked"
		elif [ "$actual" != "$digest" ]; then
			die "$asset doesn't match its published sha256 (expected $digest, got $actual)"
		else
			say "its sha256 matches the one GitHub published"
		fi
	fi
	chmod 755 "$tmp"
	"$tmp" --version >/dev/null 2>&1 || die "the downloaded rqbit ($asset) doesn't run on this system"
	new_bin=$tmp
}

# The same for --rqbit <file>: a copy of it in $new_bin, or new_bin empty
# when the installed one is that same file.
copy_rqbit() {
	new_bin=
	[ -f "$local_rqbit" ] || die "there's no rqbit at $local_rqbit"
	if cmp -s "$local_rqbit" "$bin"; then
		say "$("$bin" --version 2>/dev/null) is already installed"
		return
	fi
	mkdir -p "$app_dir"
	tmp="$app_dir/rqbit.download"
	cp -f "$local_rqbit" "$tmp" || die "couldn't copy $local_rqbit"
	chmod 755 "$tmp"
	"$tmp" --version >/dev/null 2>&1 || die "$local_rqbit doesn't run on this system"
	new_bin=$tmp
}

# --- the native messaging host ---------------------------------------------

# The browser runs it for each message TorrentGlide sends. It's plain sh, so
# it needs nothing installed; it finds rqbit next to itself.
write_host() {
	mkdir -p "$app_dir"
	{
		printf '#!/bin/sh\n# TorrentGlide native messaging host %s, written by install.sh.\nhost_version=%s\n' "$host_name" "$host_version"
		cat <<'EOF'
#
# The browser starts it for each message: 4 bytes of length in native byte
# order, then that much JSON. It answers the same way and exits.
#
#   {"type":"ping"}   -> {"ok":true,"host":"<its version>","rqbit":"<rqbit's>"|null}
#   {"type":"start","url":"http://localhost:3030"}
#                     -> {"ok":true,"started":true|false,"version":"9.1.0"}
#                        {"ok":false,"error":"<code>","message":"<text>"}
#
# start runs `rqbit server start <Downloads>` in a session of its own when
# nothing answers at the address, so it outlives the host, which the browser
# stops after the answer; rqbit runs until you log out.
#
#   torrentglide-host --start [url]   the same from a terminal (install.sh)

set -u
dir=$(cd "$(dirname "$0")" && pwd)
bin="$dir/rqbit"
log="$dir/rqbit.log"
default_url=http://127.0.0.1:3030
# rqbit's own crate logs a line per torrent every second at info.
rust_log=info,rqbit=warn

json_str() { printf '"%s"' "$(printf '%s' "$1" | tr -d '\000-\037' | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"; }

rqbit_version() { "$bin" --version 2>/dev/null | awk 'NR == 1 { print $2 }'; }

downloads_dir() {
	d=
	if [ "$(uname -s)" = Linux ]; then
		d=$(xdg-user-dir DOWNLOAD 2>/dev/null) || d=
		# xdg-user-dir answers $HOME when no Downloads folder is configured.
		case $d in "$HOME" | "$HOME/") d= ;; esac
	fi
	printf '%s\n' "${d:-$HOME/Downloads}"
}

# Sets addr, what rqbit listens on, from a local http:// URL.
parse_url() {
	rest=${1#http://}
	[ "$rest" != "$1" ] || return 1
	hostport=${rest%%/*}
	case $hostport in
	\[::1\]:*) ip='[::1]' port=${hostport#\[::1\]:} ;;
	\[::1\]) ip='[::1]' port=80 ;;
	*:*) ip=${hostport%:*} port=${hostport##*:} ;;
	*) ip=$hostport port=80 ;;
	esac
	case $ip in
	'[::1]') ;;
	localhost | *.localhost | 127.0.0.1) ip=127.0.0.1 ;;
	*) return 1 ;;
	esac
	case $port in "" | *[!0-9]*) return 1 ;; esac
	addr="$ip:$port"
}

# What answers at $addr: prints the answer; fails when nothing does.
probe() {
	if command -v curl >/dev/null 2>&1; then
		curl -s --max-time 2 "http://$addr/" 2>/dev/null
	else
		out=$(wget -q -T 2 -O - "http://$addr/" 2>/dev/null)
		code=$?
		printf '%s' "$out"
		# 8: the server answered with an error status.
		[ $code = 0 ] || [ $code = 8 ]
	fi
}

rqbit_answer() {
	case $1 in *'"server":"rqbit"'*) ;; *) return 1 ;; esac
	printf '%s' "$1" | sed -n 's/.*"version":"\([^"]*\)".*/\1/p'
}

# Runs its arguments in a new session, away from the host's process group.
detach() {
	if command -v setsid >/dev/null 2>&1; then
		exec setsid "$@"
	elif command -v perl >/dev/null 2>&1; then
		# macOS has no setsid command.
		exec perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV or exit 127' "$@"
	else
		exec nohup "$@"
	fi
}

# Sets started (true|false) and version, or error and message and fails.
start() {
	started=false version='' error='' message=''
	if ! parse_url "${1:-$default_url}"; then
		error=bad-url message="not a local http:// address: ${1:-}"
		return 1
	fi
	if answer=$(probe); then
		if version=$(rqbit_answer "$answer"); then return 0; fi
		error=port-taken message="something other than rqbit answers at $addr"
		return 1
	fi
	if [ ! -x "$bin" ]; then
		error=no-rqbit message="rqbit isn't installed in $dir; run install.sh again"
		return 1
	fi
	downloads=$(downloads_dir)
	mkdir -p "$downloads"
	set -- --http-api-listen-addr "$addr"
	session=
	# Another port gets a peer port, a session and DHT of its own: with rqbit's
	# defaults it would want the port, session and DHT file of the rqbit on
	# 3030, and exit ("Address already in use") while that one runs.
	if [ "$port" != "${default_url##*:}" ]; then
		peer=$((port + 1210))
		[ "$peer" -le 65535 ] || peer=$((port - 1210))
		session="$dir/sessions/$port"
		log="$dir/rqbit-$port.log"
		set -- "$@" --listen-port "$peer" --disable-dht-persistence
	fi
	set -- "$@" server start
	[ -z "$session" ] || set -- "$@" --persistence-location "$session"
	if [ -s "$log" ]; then mv -f "$log" "$log.1"; fi
	export NO_COLOR=1 RUST_LOG="$rust_log"
	detach "$bin" "$@" "$downloads" </dev/null >>"$log" 2>&1 &
	pid=$!
	i=0
	while [ $i -lt 30 ]; do
		if answer=$(probe) && version=$(rqbit_answer "$answer"); then
			started=true
			return 0
		fi
		if ! kill -0 "$pid" 2>/dev/null; then
			error=exited message="rqbit stopped: $(tail -n 3 "$log" 2>/dev/null | tr '\n' ' ')"
			return 1
		fi
		sleep 1
		i=$((i + 1))
	done
	error=not-answering message="rqbit started but doesn't answer at $addr; see $log"
	return 1
}

send() {
	n=$(printf '%s' "$1" | wc -c | tr -d ' ')
	# shellcheck disable=SC2059 # the format is the four length bytes
	printf "$(printf '\\%03o\\%03o\\%03o\\%03o' $((n & 255)) $((n >> 8 & 255)) $((n >> 16 & 255)) $((n >> 24 & 255)))"
	printf '%s' "$1"
}

native() {
	n=$(dd bs=1 count=4 2>/dev/null | od -An -tu4 | tr -d ' \n')
	[ -n "$n" ] || exit 0
	request=$(dd bs=1 count="$n" 2>/dev/null)
	type=$(printf '%s' "$request" | sed -n 's/.*"type" *: *"\([a-z]*\)".*/\1/p')
	url=$(printf '%s' "$request" | sed -n 's/.*"url" *: *"\([^"]*\)".*/\1/p')
	case $type in
	ping)
		v=$(rqbit_version)
		send "{\"ok\":true,\"host\":$(json_str "$host_version"),\"rqbit\":$(if [ -n "$v" ]; then json_str "$v"; else printf null; fi)}"
		;;
	start)
		if start "$url"; then
			send "{\"ok\":true,\"started\":$started,\"version\":$(json_str "$version")}"
		else
			send "{\"ok\":false,\"error\":$(json_str "$error"),\"message\":$(json_str "$message")}"
		fi
		;;
	*) send "{\"ok\":false,\"error\":\"unknown-type\",\"message\":$(json_str "unknown message: $type")}" ;;
	esac
}

case ${1:-} in
--start)
	if start "${2:-}"; then
		if [ "$started" = true ]; then
			printf 'started rqbit %s at http://%s (log: %s)\n' "$version" "$addr" "$log"
		else
			printf 'rqbit %s is already running at http://%s\n' "$version" "$addr"
		fi
	else
		printf '%s\n' "$message" >&2
		exit 1
	fi
	;;
--version) printf '%s\n' "$host_version" ;;
# The browser passes the extension's origin (Chrome) or the manifest's path (Firefox).
*) native ;;
esac
EOF
	} >"$host.tmp"
	chmod 755 "$host.tmp"
	mv -f "$host.tmp" "$host"
}

# One "<browser>|<chrome|firefox>|<its folder>|<manifest folder>" line per
# browser. A browser gets the manifest when its folder exists.
browser_dirs() {
	case $os in
	macos)
		s="$HOME/Library/Application Support"
		printf '%s\n' \
			"Chrome|chrome|$s/Google/Chrome|$s/Google/Chrome/NativeMessagingHosts" \
			"Edge|chrome|$s/Microsoft Edge|$s/Microsoft Edge/NativeMessagingHosts" \
			"Brave|chrome|$s/BraveSoftware/Brave-Browser|$s/BraveSoftware/Brave-Browser/NativeMessagingHosts" \
			"Vivaldi|chrome|$s/Vivaldi|$s/Vivaldi/NativeMessagingHosts" \
			"Chromium|chrome|$s/Chromium|$s/Chromium/NativeMessagingHosts" \
			"Firefox|firefox|$s/Firefox|$s/Mozilla/NativeMessagingHosts"
		;;
	linux)
		c=$config_home
		printf '%s\n' \
			"Chrome|chrome|$c/google-chrome|$c/google-chrome/NativeMessagingHosts" \
			"Edge|chrome|$c/microsoft-edge|$c/microsoft-edge/NativeMessagingHosts" \
			"Brave|chrome|$c/BraveSoftware/Brave-Browser|$c/BraveSoftware/Brave-Browser/NativeMessagingHosts" \
			"Vivaldi|chrome|$c/vivaldi|$c/vivaldi/NativeMessagingHosts" \
			"Chromium|chrome|$c/chromium|$c/chromium/NativeMessagingHosts" \
			"Firefox|firefox|$HOME/.mozilla|$HOME/.mozilla/native-messaging-hosts"
		# Ubuntu's Firefox is a snap; it reads ~/.mozilla's manifests through a portal.
		if [ -d "$HOME/snap/firefox" ] && [ ! -d "$HOME/.mozilla" ]; then
			printf '%s\n' "Firefox|firefox|$HOME/snap/firefox|$HOME/.mozilla/native-messaging-hosts"
		fi
		;;
	esac
}

json_path() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

manifest() {
	if [ "$1" = chrome ]; then allowed="\"allowed_origins\": [\"$chrome_origin\"]"; else allowed="\"allowed_extensions\": [\"$firefox_id\"]"; fi
	cat <<EOF
{
  "name": "$host_name",
  "description": "TorrentGlide: starts the torrent service (rqbit)",
  "path": "$(json_path "$host")",
  "type": "stdio",
  $allowed
}
EOF
}

register_host() {
	added=
	while IFS='|' read -r browser kind folder dir; do
		[ -n "$dir" ] && [ -d "$folder" ] || continue
		if mkdir -p "$dir" && manifest "$kind" >"$dir/$host_name.json"; then
			case ", $added, " in *", $browser, "*) ;; *) added="$added${added:+, }$browser" ;; esac
		else
			warn "couldn't add the host to $browser ($dir)"
		fi
	done <<EOF
$(browser_dirs)
EOF
	if [ -n "$added" ]; then
		say "installed the native messaging host $host_name for $added"
	else
		warn "found none of Chrome, Edge, Brave, Vivaldi, Chromium or Firefox; run this again after installing one"
	fi
}

unregister_host() {
	while IFS='|' read -r browser kind folder dir; do
		[ -n "$dir" ] && [ -f "$dir/$host_name.json" ] || continue
		rm -f "$dir/$host_name.json"
		rmdir "$dir" 2>/dev/null || true
		say "removed the native messaging host from $browser"
	done <<EOF
$(browser_dirs)
EOF
}

# This user's `rqbit server` processes running $bin (through an interpreter
# too, as the tests' stand-in). (Not pgrep: busybox's differs.)
our_rqbit_pids() {
	if [ -r /proc/self/status ]; then
		for f in /proc/[0-9]*/cmdline; do
			args=$(tr '\0' ' ' <"$f" 2>/dev/null) || continue
			case $args in
			*"$bin "*" server "*)
				p=${f#/proc/}
				printf '%s\n' "${p%/cmdline}"
				;;
			esac
		done
	else
		ps -U "$(id -u)" -o pid= -o args= | while read -r p args; do
			case "$args " in *"$bin "*" server "*) printf '%s\n' "$p" ;; esac
		done
	fi
}

stop_our_rqbit() {
	pids=$(our_rqbit_pids)
	for p in $pids; do
		kill "$p" 2>/dev/null && say "stopped rqbit (pid $p)"
	done
	i=0
	for p in $pids; do
		while kill -0 "$p" 2>/dev/null && [ $i -lt 10 ]; do
			sleep 1
			i=$((i + 1))
		done
		kill -9 "$p" 2>/dev/null || true
	done
}

# --- install / uninstall ----------------------------------------------------

install() {
	if [ -n "$local_rqbit" ]; then
		copy_rqbit
	else
		setup_fetch
		resolve_release
		download_rqbit
	fi
	if [ -n "$new_bin" ]; then
		stop_our_rqbit
		mv -f "$new_bin" "$bin"
	fi
	write_host
	register_host
	"$host" --start "${TORRENTGLIDE_URL:-}" || die "rqbit $("$bin" --version | awk '{ print $2 }') is installed, but didn't start"
	printf '  folder     %s\n' "$app_dir"
	if command -v curl >/dev/null 2>&1; then get='curl -fsSL'; else get='wget -qO-'; fi
	printf '  uninstall  %s https://torrentglide.github.io/install.sh | sh -s -- --uninstall\n' "$get"
	say "done. Nothing starts at login: TorrentGlide starts rqbit when it needs it."
}

uninstall() {
	unregister_host
	stop_our_rqbit
	rm -f "$bin" "$host" "$host.tmp" "$app_dir/rqbit.download" "$log" "$log.1" "$app_dir"/rqbit-*.log "$app_dir"/rqbit-*.log.1
	# sessions/, the torrent lists of the rqbits on other ports than 3030, stays.
	rmdir "$app_dir" 2>/dev/null || true
	say "uninstalled. Downloaded files and rqbit's own session data were kept."
}

main() {
	action=install
	local_rqbit=
	while [ $# -gt 0 ]; do
		case $1 in
		--uninstall) action=uninstall ;;
		--host-only) action=host ;;
		--rqbit)
			[ $# -gt 1 ] || die "--rqbit needs a file"
			local_rqbit=$2
			shift
			;;
		-h | --help)
			usage
			exit 0
			;;
		*)
			usage >&2
			die "unknown option $1"
			;;
		esac
		shift
	done
	[ -n "${HOME:-}" ] || die "HOME isn't set"
	if [ "$(id -u)" = 0 ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ]; then
		die "don't run this with sudo: it installs for your user. Run it again without sudo."
	fi

	setup_paths
	trap 'rm -f "$app_dir/rqbit.download" "$host.tmp"' EXIT
	trap 'exit 130' INT TERM HUP

	case $action in
	install) install ;;
	uninstall) uninstall ;;
	host)
		write_host
		register_host
		;;
	esac
}

main "$@"
