#!/usr/bin/env bash
# Export BetterTouchTool presets (including general settings) into this directory.
# Usage: ./export.sh [PresetName ...]
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

BTTCLI="${BTTCLI:-/Applications/BetterTouchTool.app/Contents/SharedSupport/bin/bttcli}"
SOCKET="${BTT_SOCKET:-/tmp/com.hegenberg.BetterTouchTool.sock}"

if [[ ! -x "$BTTCLI" ]]; then
	echo "bttcli not found: $BTTCLI" >&2
	exit 1
fi
if [[ ! -S "$SOCKET" ]]; then
	echo "BTT CLI socket not available: $SOCKET" >&2
	echo "Enable Settings > Scripting BTT > Command Line and keep BetterTouchTool running." >&2
	exit 1
fi
if ! command -v jq >/dev/null 2>&1; then
	echo "jq is required." >&2
	exit 1
fi

presets=("$@")
if [[ ${#presets[@]} -eq 0 ]]; then
	while IFS= read -r preset; do
		[[ -n "$preset" ]] && presets+=("$preset")
	done < <("$BTTCLI" get_triggers | jq -r '.[].BTTTriggerBelongsToPreset // empty' | LC_ALL=C sort -u)
fi
if [[ ${#presets[@]} -eq 0 ]]; then
	echo "No presets found." >&2
	exit 1
fi

tmp_dir="$(mktemp -d)"
trap 'rm -rf "$tmp_dir"' EXIT

for preset in "${presets[@]}"; do
	filename="$(printf '%s' "$preset" | tr '/' '_').bttpreset"
	tmp_file="$tmp_dir/$filename"
	output="$SCRIPT_DIR/$filename"

	"$BTTCLI" export_preset "name=$preset" "outputPath=$tmp_file" includeSettings=true >/dev/null

	# BTT writes the export asynchronously after acknowledging the command.
	ready=0
	for _ in {1..100}; do
		if [[ -s "$tmp_file" ]] && jq -e . "$tmp_file" >/dev/null 2>&1; then
			ready=1
			break
		fi
		sleep 0.1
	done
	if [[ "$ready" -ne 1 ]]; then
		echo "Failed to export preset: $preset" >&2
		exit 1
	fi

	mv "$tmp_file" "$output"
	printf 'Exported %s -> %s\n' "$preset" "$output"
done
