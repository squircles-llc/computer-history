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
#   wait <seconds>
#   # a comment
#
# Each movie needs its own name. A rejected command or a missing capture fails the run.
# The script finishes the other scenes and checks what the app recorded before reporting failure.
#
# The script takes the pictures and movies with `screencapture` of the stage's display
# (a picture of a display keeps the glass; one of a window does not), so the program that
# runs it needs the Screen Recording permission. The app never takes an image of a screen
# or a sound of the Mac: a new build would have to be allowed again each time. The run
# fails if the app's log shows that it asked for an image of a screen.
#
# STAGE_APPEARANCE=Dark shows the app in the dark appearance. STAGE_ARGUMENTS adds launch
# arguments, such as another language and its region (`-AppleLanguages "(de)" -AppleLocale
# de_DE`), words twice as long (`-NSDoubleLocalizedStrings YES`), the layout of a language
# written from right to left (`-AppleTextDirection YES -NSForceRightToLeftWritingDirection YES`, as
# Xcode's right-to-left pseudolanguage sets them) or `-AppleAccentColor 4` for a Mac whose accent
# colour is blue in place of Multicolor, or `-stagePermissions "screen=refused"` to read permissions in
# states from launch on. `-stageReduceMotion YES` shows the still form of demonstrations
# without changing the Mac's accessibility settings. The app quits at the end.
#
# STAGE_VISIBLE_TO_TOOLS=1 builds the app without `LSUIElement` (VISIBLE_TO_TOOLS = YES, read by
# the Debug configuration only), so that tools that leave out apps with the key list the app and
# can drive it. It runs as a regular app with a Dock icon from launch to quit, because the stage
# sets no activation policy. The next run without it builds the app with the key again.
#
# The stage never records anything real either: the app's recorders on the stage have no screen,
# sound or activity to read, the app starts its own store of settings with the switches off
# and STAGE_ARGUMENTS may not set them, and the run fails if the copy of the library gained a frame, a sound or an event.
# A scene shows the states of recording with the stage's own `recording`, `source` and `capture`.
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

case ${STAGE_VISIBLE_TO_TOOLS:-0} in
0) visibleToTools=NO ;;
1) visibleToTools=YES ;;
*) print -u2 "STAGE_VISIBLE_TO_TOOLS is 1 or 0."; exit 64 ;;
esac
xcodebuild build -project "$repository/App.xcodeproj" -scheme App -destination "platform=macOS" -configuration Debug -derivedDataPath "$repository/build" -quiet VISIBLE_TO_TOOLS=$visibleToTools
app=("$repository"/build/Build/Products/Debug/*.app(N))
[[ ${#app} -ge 1 ]] || { print -u2 "No Debug app was built."; exit 1 }
app=$app[1]
plutil -lint -s "$app/Contents/Info.plist" || { print -u2 "The app's Info.plist cannot be read."; exit 1 }
uiElement=$(plutil -extract LSUIElement raw "$app/Contents/Info.plist" 2>/dev/null || print missing)
[[ $uiElement == $([[ $visibleToTools == YES ]] && print false || print true) ]] || { print -u2 "The app was built with LSUIElement $uiElement, not as STAGE_VISIBLE_TO_TOOLS asks."; exit 1 }

# A socket's path is short, so the folder is too.
work=$(mktemp -d /tmp/stage.XXXXXX)
socket=$work/socket
print $$ > "$work/owner"
# The app, its display and the folder never outlive the script, however it ends; the app
# also ends by itself when the script's process does (`-launchOwner`).
finish() {
    trap - EXIT INT TERM
    for film in ${films:-}; do kill ${film%%:*} 2>/dev/null; done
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
arguments=(-stage "$socket" -launchOwner $$)
[[ -n ${STAGE_APPEARANCE:-} ]] && arguments+=(-stageAppearance "$STAGE_APPEARANCE")
if [[ -n ${STAGE_ARGUMENTS:-} ]]; then
    for word in ${(Q)${(z)STAGE_ARGUMENTS}}; do
        (( ${recordingKeys[(Ie)${word#-}]} )) && { print -u2 "STAGE_ARGUMENTS may not set $word: the stage starts with recording off, and a launch argument would hold a switch against the scenes. A scene turns it with \`recording on\` or \`source\`."; exit 64 }
        [[ $word == (-stage|-launchOwner|-stageAppearance) ]] && { print -u2 "STAGE_ARGUMENTS may not set $word: the script sets the stage's own arguments."; exit 64 }
    done
    arguments+=(${(Q)${(z)STAGE_ARGUMENTS}})
fi
# The app starts the stage with recording off in a store of the stage's own (`Preferences.prepareForStage`).
# What the copy holds, one line for each recording file and each frame, sound and event, by
# identity and date: a line after the run that was not there before is something the app
# recorded. Lines can go: a copy of a library in use holds the chunks the recorder had open,
# and the app finishes them at launch, keeping only the frames that reached the file.
recorded() {
    local database=$work/Library/Library.sqlite
    {
        find "$work/Library/Chunks" "$work/Library/Sounds" -type f 2>/dev/null | sed "s|^$work/Library/|file |"
        # Read only while the app is not running; a library not yet made is left unmade.
        if [[ -f $database ]] && [[ -n $(sqlite3 "$database" "SELECT 1 FROM sqlite_master WHERE name = 'frame'") ]]; then
            sqlite3 "$database" "SELECT 'frame ' || id || ' ' || date FROM frame; SELECT 'sound ' || id || ' ' || startDate FROM sound; SELECT 'event ' || id || ' ' || date FROM event" \
                || { print -u2 "The copy of the library could not be read."; exit 1 }
        fi
    } > "$1.lines"
    LC_ALL=C sort "$1.lines" > "$1"
}
recorded "$work/before"
started=$(date "+%Y-%m-%d %H:%M:%S")
# Metal adds a record of Core Image's shader archives to a database of the Debug build's that
# nothing empties while it is in use; the stage is not a use of the app, so it adds none
# (`Documentation/Lessons.md`, "Metal's record of shader archives").
open -n -g -a "$app" --env LIBRARY_DIRECTORY="$work/Library" --env MTL_DISABLE_UPGRADER_DAEMON=1 --args $arguments
for attempt in {1..100}; do [[ -S $socket ]] && break; sleep 0.1; done
[[ -S $socket ]] || { print -u2 "The app did not open the stage's socket."; exit 1 }
process=$(pgrep -f -- "-stage $socket( |$)")
# The app takes the scenes' commands once it has launched.
for attempt in {1..300}; do [[ $(send ready) == ok ]] && break; sleep 0.1; done
[[ $(send ready) == ok ]] || { print -u2 "The app did not launch on the stage."; exit 1 }
region=$(send display)
# A display left of or below the main one has a negative origin.
[[ $region == (-|)<->,(-|)<->,<->,<-> ]] || { print -u2 "The stage did not say where its display is: $region"; exit 1 }
films=() failed=0
movieInUse() {
    local job previous
    for job in $films; do
        previous=${job#*:}
        # Compare the directories even before the writer creates the movie.
        [[ ${1:t} == "${previous:t}" && ${1:h} -ef ${previous:h} ]] && return 0
        [[ $1 -ef $previous ]] && return 0
    done
    return 1
}

# AppKit hears of the new display a moment after it is made.
sleep 1

while IFS= read -r line || [[ -n $line ]]; do
    words=(${=line})
    answer=ok
    case ${words[1]:-} in
    ''|'#'*) ;;
    wait) (( ${#words} == 2 )) && sleep "$words[2]" || answer="wait <seconds>" ;;
    shot)
        if (( ${#words} != 2 )); then
            answer="shot <name>"
        else
            picture="${pictures:A}/$words[2].png"
            rm -f "$picture" && screencapture -x -R "$region" "$picture" && [[ -s $picture ]] || answer="no picture"
        fi ;;
    film)
        movie="${pictures:A}/${words[2]:-}.mov"
        if (( ${#words} != 3 )) || [[ $words[3] != (<->|<->.<->|.<->) || $words[3] -le 0 ]]; then
            answer="film <name> <seconds>"
        elif movieInUse "$movie"; then
            answer="duplicate movie $movie"
        elif rm -f "$movie"; then
            screencapture -x -v -V "$words[3]" -R "$region" "$movie" </dev/null >/dev/null 2>&1 &
            films+=("$!:$movie")
        else
            answer="could not replace movie"
        fi ;;
    *)
        # The stage ends every reply with a newline. Keep it through command substitution
        # to distinguish an empty list from a socket that closed without a reply.
        if answer=$(send "$line" && print -n .) && [[ $answer == *$'\n.' ]]; then
            answer=${answer%$'\n.'}
            # The display may have another size now; the pictures follow it.
            [[ $words[1] == display && $answer == (-|)<->,(-|)<->,<->,<-> ]] && region=$answer
        else
            print -u2 -r -- "$line: no complete reply from the stage"
            failed=1
            continue
        fi ;;
    esac
    [[ $answer == ok || $answer == pressed ]] && continue
    print -r -- "$line: $answer"
    # The stage splits at spaces. A tab can make what looks like a list command
    # here an unknown command there. Only a complete reply can be a dispatch error.
    if [[ $answer == "not ready" || $answer == "unknown command; try help" ]]; then
        failed=1
        continue
    fi
    # The other commands return a diagnostic. These commands have replies of their own,
    # including an empty list when the app has no windows.
    case $words[1] in
    tree|windows) continue ;;
    help) [[ -n $answer ]] && continue ;;
    display) [[ $answer == (-|)<->,(-|)<->,<->,<-> ]] && continue ;;
    hover) [[ $answer == "over "<->" tracking areas" ]] && continue ;;
    esac
    failed=1
done < "$scenes"

# The movies end at their own time; the stage stays until they have.
while (( $#films )); do
    film=$films[1]
    movie=${film#*:}
    wait ${film%%:*} && [[ -s $movie ]] || { print -u2 "The movie $movie could not be made."; failed=1 }
    films[1]=()
    # Distinct spellings can name the same file. Neither file need exist at launch.
    if movieInUse "$movie"; then
        print -u2 "duplicate movie $movie"
        failed=1
    fi
done
endStage "$socket"
# Whether the app asked the system for an image of a screen: the window server's images and
# ScreenCaptureKit's streams go through ScreenCaptureKit, which logs each request in the app's
# own process.
asked=$(/usr/bin/log show --info --debug --style compact --start "$started" --predicate "processID == $process AND (senderImagePath CONTAINS[c] 'ScreenCaptureKit' OR eventMessage CONTAINS 'WindowListCreateImage')") || { print -u2 "The system's log could not be read to check what the stage's app asked for."; exit 1 }
asked=$(print -r -- "$asked" | grep -v '^Timestamp' || true)
if [[ -n $asked ]]; then
    print -u2 "The stage's app asked for an image of a screen:"
    print -u2 -r -- "$asked"
    exit 1
fi
recorded "$work/after"
added=$(LC_ALL=C comm -13 "$work/before" "$work/after")
if [[ -n $added ]]; then
    print -u2 "The stage recorded something real: the copy of the library gained $(print -r -- "$added" | wc -l | tr -d ' ') lines, among them:"
    print -u2 -r -- "${(F)${(@f)added}[1,10]}"
    exit 1
fi
removed=$(LC_ALL=C comm -23 "$work/before" "$work/after" | cut -d' ' -f1 | sort | uniq -c | awk '{printf "%s%s %s", (NR > 1 ? ", " : ""), $1, $2}')
[[ -z $removed ]] || print "The app finished the recordings the copied library had left open, and kept only what reached their files (removed: $removed)."
(( failed == 0 )) || exit 1
