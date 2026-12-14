#!/bin/bash
# Keeps /Applications/Airtime.app up to date with origin/main.
# Usage: macos/scripts/autobuild.sh install | uninstall
#
# `install` copies this script to ~/.local/share/airtime-autobuild and has launchd
# run it every 5 minutes. Run `install` again after changing it.
set -euo pipefail

label=app.airtime.autobuild
state="$HOME/.local/share/airtime-autobuild"
repo="$state/repo"
plist="$HOME/Library/LaunchAgents/$label.plist"
app=/Applications/Airtime.app
log="$state/autobuild.log"

say() { echo "$(date '+%F %T') $*"; }
notify() { osascript -e "display notification \"$2\" with title \"$1\"" >/dev/null 2>&1 || true; }

install_agent() {
	mkdir -p "$state" "$(dirname "$plist")"
	if [[ ! -d "$repo" ]]; then
		git clone -q "$(git -C "$(dirname "$0")" remote get-url origin)" "$repo"
	fi
	cp "$0" "$state/autobuild.sh"
	cat >"$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
	<key>Label</key><string>$label</string>
	<key>ProgramArguments</key><array><string>/bin/bash</string><string>$state/autobuild.sh</string></array>
	<key>StartInterval</key><integer>300</integer>
	<key>RunAtLoad</key><true/>
	<key>ProcessType</key><string>Background</string>
	<key>StandardOutPath</key><string>$log</string>
	<key>StandardErrorPath</key><string>$log</string>
</dict></plist>
PLIST
	launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
	launchctl bootstrap "gui/$(id -u)" "$plist"
	echo "Installed $label. Log: $log"
}

uninstall_agent() {
	launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
	rm -f "$plist"
	rm -rf "$state"
	echo "Removed $label. $app is still installed."
}

update() {
	# One run at a time; shlock ignores a lock left by a process that has died.
	shlock -f "$state/lock" -p $$ || return 0
	trap 'rm -f "$state/lock"' EXIT
	cd "$repo"
	git fetch -q origin main || return 0 # offline: try again next time

	# Only macos/ goes into the app, so other merges don't need a build.
	local tree commit subject identity
	tree=$(git rev-parse origin/main:macos)
	[[ -d "$app" && "$tree" == "$(cat "$state/built" 2>/dev/null)" ]] && return 0
	[[ "$tree" == "$(cat "$state/failed" 2>/dev/null)" ]] && return 0 # already reported
	commit=$(git rev-parse --short origin/main)
	subject=$(git log -1 --format=%s origin/main)
	say "building $commit $subject"

	# A stable signing identity keeps macOS folder permissions across rebuilds.
	identity=$(security find-identity -v -p codesigning | awk '/Apple Development/ { print $2; exit }')
	if ! { git checkout -q --detach origin/main && CODESIGN_IDENTITY="${identity:--}" macos/scripts/bundle.sh; }; then
		echo "$tree" >"$state/failed"
		say "FAILED $commit"
		notify "Airtime build failed" "$commit: see $log"
		return 1
	fi

	# Don't replace the app while it's open; a later run installs it.
	if pgrep -f "^$app/Contents/MacOS/Airtime" >/dev/null; then
		say "$commit waiting: Airtime is open"
		return 0
	fi
	rm -rf "$app.new"
	cp -R macos/build/Airtime.app "$app.new"
	rm -rf "$app"
	mv "$app.new" "$app"
	echo "$tree" >"$state/built"
	rm -f "$state/failed"
	say "installed $commit"
	notify "Airtime updated" "$subject"
}

case "${1:-}" in
install) install_agent ;;
uninstall) uninstall_agent ;;
"") update ;;
*)
	echo "Usage: $0 install | uninstall" >&2
	exit 2
	;;
esac
