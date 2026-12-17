# Development commands for NotchSub. Run `just` to list them.

app := "build/NotchSub.app"
binary := app / "Contents/MacOS/NotchSub"
installed := "/Applications/NotchSub.app"
# Scratch data folder for trying windows without touching your real meeting records (models are shared).
scratch_data := "/tmp/notchsub-data"

# List the recipes
default:
    @just --list --unsorted

# Build, sign and package build/NotchSub.app (also syncs and checks the translations)
build:
    ./scripts/build-app.sh

# Run the unit tests (extra arguments go to `swift test`, e.g. `just test --filter Echo`)
test *args:
    swift test {{ args }}

# Build and open the development build; arguments go to the app (e.g. `just run --settings`)
run *args: build quit
    open {{ app }} {{ if args == "" { "" } else { "--args " + args } }}

# Build and install into /Applications, replacing the installed copy, then open it
install: build quit
    rm -rf "{{ installed }}"
    ditto "{{ app }}" "{{ installed }}"
    @echo "✓ 已安装到 {{ installed }}"
    open "{{ installed }}"

# Quit NotchSub and move the installed app to the Trash (meeting records and models are kept)
uninstall: quit
    @if [ -d "{{ installed }}" ]; then trash "{{ installed }}" && echo "✓ 已把 {{ installed }} 移到废纸篓"; else echo "没有安装 {{ installed }}"; fi

# Quit every running NotchSub (installed or development build) and wait until it has exited
quit:
    #!/usr/bin/env bash
    set -euo pipefail
    pkill -x NotchSub || exit 0
    for _ in {1..50}; do pgrep -x NotchSub >/dev/null || exit 0; sleep 0.1; done
    echo "NotchSub 没有在 5 秒内退出" >&2
    exit 1

# Feed an audio file through the speech pipeline without the speakers (e.g. `just selftest /tmp/ns-long.m4a --engine speech --speed 3`)
selftest file *args:
    NOTCHSUB_DATA_DIR="$(mktemp -d)" {{ binary }} --selftest "{{ file }}" {{ args }}

# Open the development build on scratch data; window is history, llm, welcome, open (the notch), settings or settings-<tab> (general, subtitles, speech, translation, meetings, about)
try window="history": build quit
    open -n --env NOTCHSUB_DATA_DIR={{ scratch_data }} {{ app }} --args --{{ window }}

# Stream NotchSub's log messages
logs:
    log stream --level info --predicate 'subsystem == "com.notchsub.app"'

# Build the release DMG and zip in dist/ (add --publish to create a GitHub release)
release version *args:
    ./scripts/release.sh {{ version }} {{ args }}

# Remove build output (build/, dist/ and SwiftPM's build products)
clean:
    rm -rf build dist
    swift package clean
