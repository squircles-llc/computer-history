#!/bin/zsh
# Shows the Debug build on the stage and saves pictures of it.
#
#   Scripts/stage.sh <scenes file> <pictures folder> [library folder]
#
# Builds the Debug configuration, launches it with `-stage` on a copy of the library (an
# empty library when none is given), with recording off, and reads the scenes file line by
# line. A line is a command of the stage (`help` lists them), or one of:
#
#   shot <name>             save <pictures folder>/<name>.png, a picture of the stage's display
#   film <name> <seconds>   save <name>.mov, a movie of it; the lines after it run meanwhile
#
# The app takes the pictures itself, so the shell needs no Screen Recording permission.
#   wait <seconds>
#   # a comment
#
# STAGE_APPEARANCE=Dark shows the app in the dark appearance. The app quits at the end.
set -eu
[[ $# -ge 2 ]] || { sed -n '2,15p' "$0"; exit 64 }
scenes=$1 pictures=$2 library=${3:-}
repository=${0:A:h:h}
mkdir -p "$pictures"
# While the Mac is locked, AppKit's animations of windows do not advance: the overlay stays
# transparent and the search panel stays where its morph began.
if ioreg -n Root -d1 | grep -q '"IOConsoleLocked" = Yes'; then
    print -u2 "The Mac is locked: the stage's windows would not animate. Run it while the Mac is unlocked."
    exit 1
fi

xcodebuild build -project "$repository/App.xcodeproj" -scheme App -configuration Debug -derivedDataPath "$repository/build" -quiet
app=("$repository"/build/Build/Products/Debug/*.app(N))
[[ ${#app} -ge 1 ]] || { print -u2 "No Debug app was built."; exit 1 }
app=$app[1]

# A socket's path is short, so the folder is too.
work=$(mktemp -d /tmp/stage.XXXXXX)
socket=$work/socket
mkdir "$work/Library"
if [[ -n $library ]]; then
    # The copy is the stage's own: the app may change its schema.
    sqlite3 "file:$library/Library.sqlite?mode=ro" ".backup '$work/Library/Library.sqlite'"
    # The recordings are cloned: on one APFS volume a clone takes no time and no space.
    for folder in Chunks Sounds; do
        [[ -d $library/$folder ]] && cp -cR "$library/$folder" "$work/Library/"
    done
fi

send() { print -r -- "$*" | nc -U "$socket" }
finish() {
    # The app quits once its movies are written; its library is removed after.
    if [[ -S $socket ]]; then
        send quit >/dev/null 2>&1 || true
        while pgrep -f -- "-stage $socket" >/dev/null; do sleep 0.2; done
    fi
    rm -r "$work"
}
trap finish EXIT

arguments=(-stage "$socket" -isRecordingEnabled NO -isAudioRecordingEnabled NO -recordsTypedText NO -recordsClipboard NO -allowsAgents NO)
[[ -n ${STAGE_APPEARANCE:-} ]] && arguments+=(-AppleInterfaceStyle "$STAGE_APPEARANCE")
open -n -g -a "$app" --env LIBRARY_DIRECTORY="$work/Library" --args $arguments
for attempt in {1..100}; do [[ -S $socket ]] && break; sleep 0.1; done
[[ -S $socket ]] || { print -u2 "The app did not open the stage's socket."; exit 1 }
# AppKit hears of the new display a moment after it is made.
sleep 1

while IFS= read -r line || [[ -n $line ]]; do
    words=(${=line})
    answer=ok
    case ${words[1]:-} in
    ''|'#'*) ;;
    wait) sleep $words[2] ;;
    shot) answer=$(send "shot ${pictures:A}/$words[2].png") ;;
    film) answer=$(send "film $words[3] ${pictures:A}/$words[2].mov") ;;
    *) answer=$(send "$line") ;;
    esac
    [[ $answer == ok || $answer == pressed ]] || print -r -- "$line: $answer"
done < "$scenes"
