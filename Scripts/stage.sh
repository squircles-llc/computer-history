#!/bin/zsh
# Shows the Debug build on the stage and saves pictures of it.
#
#   Scripts/stage.sh <scenes file> <pictures folder> [library folder]
#
# Builds the Debug configuration, launches it with `-stage` on a copy of the library (an
# empty library when none is given), and reads the scenes file line by
# line. A line is a command of the stage (`help` lists them), or one of:
#
#   shot <name>             save <pictures folder>/<name>.png, a picture of the stage's display
#   film <name> <seconds>   save <name>.mov, a movie of it; the lines after it run meanwhile
#
# The app takes the pictures itself, so the shell needs no Screen Recording permission.
#   wait <seconds>
#   # a comment
#
# STAGE_APPEARANCE=Dark shows the app in the dark appearance. STAGE_ARGUMENTS adds launch
# arguments, such as another language and its region (`-AppleLanguages "(de)" -AppleLocale
# de_DE`), words twice as long (`-NSDoubleLocalizedStrings YES`), the layout of a language
# written from right to left (`-AppleTextDirection YES -NSForceRightToLeftWritingDirection YES`, as
# Xcode's right-to-left pseudolanguage sets them) or `-AppleAccentColor 4` for a Mac whose accent
# colour is blue in place of Multicolor, or `-stagePermissions "screen=refused"` to read permissions in
# states from launch on. The app quits at the end.
#
# The stage never records anything real: the app's recorders on the stage have no screen,
# sound or activity to read, the switches are launched off and STAGE_ARGUMENTS may not set
# them, and the run fails if the copy of the library gained a frame, a sound or an event.
# A scene shows the states of recording with the stage's own `recording` and `capture`.
set -eu
[[ $# -ge 2 ]] || { sed -n '2,15p' "$0"; exit 64 }
# One stage at a time on the Mac, whoever starts it: with others alongside, most runs lost
# the overlay or the keyboard part way through. A run waits for the one before to end.
# The lock is the script's own (its process is the stage's owner) and goes with it.
zmodload zsh/system
: >> /tmp/stage.lock
zsystem flock /tmp/stage.lock
scenes=$1 pictures=$2 library=${3:-}
repository=${0:A:h:h}
mkdir -p "$pictures"
# While the Mac is locked, AppKit's animations of windows do not advance: the overlay stays
# transparent and the search panel stays where its morph began.
if ioreg -n Root -d1 | grep -q '"IOConsoleLocked" = Yes'; then
    print -u2 "The Mac is locked: the stage's windows would not animate. Run it while the Mac is unlocked."
    exit 1
fi

# Ends a stage app by its socket: asks it to quit, then ends it. Its display goes with it.
endStage() {
    local socket=$1 pid
    pid=$(pgrep -f -- "-stage $socket( |$)") || return 0
    [[ -S $socket ]] && print -r -- quit | nc -U -w 2 "$socket" >/dev/null 2>&1
    # It quits once its movies are written.
    for attempt in {1..100}; do kill -0 $pid 2>/dev/null || return 0; sleep 0.1; done
    kill $pid 2>/dev/null
    for attempt in {1..20}; do kill -0 $pid 2>/dev/null || return 0; sleep 0.1; done
    kill -9 $pid 2>/dev/null
}
# What an earlier run was made to leave: a stage whose script is gone, with its folder. Each
# folder names the script that made it, so another agent's live stage is never touched.
for folder in /tmp/stage.*(N/); do
    [[ -f $folder/owner ]] || continue
    kill -0 $(<$folder/owner) 2>/dev/null && continue
    endStage "$folder/socket"
    rm -rf "$folder"
done

xcodebuild build -project "$repository/App.xcodeproj" -scheme App -configuration Debug -derivedDataPath "$repository/build" -quiet
app=("$repository"/build/Build/Products/Debug/*.app(N))
[[ ${#app} -ge 1 ]] || { print -u2 "No Debug app was built."; exit 1 }
app=$app[1]

# A socket's path is short, so the folder is too.
work=$(mktemp -d /tmp/stage.XXXXXX)
socket=$work/socket
print $$ > "$work/owner"
# The app, its display and the folder never outlive the script, however it ends; the app
# also ends by itself when the script's process does (`-stageOwner`).
finish() {
    trap - EXIT INT TERM
    endStage "$socket"
    rm -rf "$work"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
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

recordingKeys=(isRecordingEnabled audioRecording recordsTypedText recordsClipboard allowsAgents)
arguments=(-stage "$socket" -stageOwner $$)
[[ -n ${STAGE_APPEARANCE:-} ]] && arguments+=(-stageAppearance "$STAGE_APPEARANCE")
if [[ -n ${STAGE_ARGUMENTS:-} ]]; then
    for word in ${(Q)${(z)STAGE_ARGUMENTS}}; do
        (( ${recordingKeys[(Ie)${word#-}]} )) && { print -u2 "STAGE_ARGUMENTS may not set $word: the stage never records. A scene turns the switch with \`recording on\`."; exit 64 }
    done
    arguments+=(${(Q)${(z)STAGE_ARGUMENTS}})
fi
arguments+=(-isRecordingEnabled NO -audioRecording off -recordsTypedText NO -recordsClipboard NO -allowsAgents NO)
# What the copy holds before the app opens it: a run that adds to it recorded something.
recorded() {
    local database=$work/Library/Library.sqlite table count files
    files=$(find "$work/Library/Chunks" "$work/Library/Sounds" -type f 2>/dev/null | sort | shasum)
    print -n "$files"
    for table in frame sound event; do
        # Read only while the app is not running; a library not yet made is left unmade.
        count=0
        [[ -f $database ]] && { count=$(sqlite3 "$database" "SELECT coalesce(max(rowid), 0) FROM $table" 2>/dev/null) || count=0 }
        print -n " $table:${count:-0}"
    done
}
before=$(recorded)
# Metal adds a record of Core Image's shader archives to a database of the Debug build's that
# nothing empties while it is in use; the stage is not a use of the app, so it adds none
# (`Documentation/Lessons.md`, "Metal's record of shader archives").
open -n -g -a "$app" --env LIBRARY_DIRECTORY="$work/Library" --env MTL_DISABLE_UPGRADER_DAEMON=1 --args $arguments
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

endStage "$socket"
after=$(recorded)
if [[ $after != $before ]]; then
    print -u2 "The stage recorded something real: the copy of the library changed from \"$before\" to \"$after\"."
    exit 1
fi
