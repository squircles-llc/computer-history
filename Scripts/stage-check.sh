#!/bin/zsh
# Checks that the stage leaves nothing behind: a run ended by TERM, a run ended by TERM while
# an alert is open, and a run whose script is killed outright each leave no stage app, no
# display and no folder.
#
#   Scripts/stage-check.sh
#
# A stage's display belongs to its app's process, so no process means no display.
set -u
repository=${0:A:h:h}
scenes=$(mktemp /tmp/stage-check.XXXXXX)
pictures=$(mktemp -d /tmp/stage-check-pictures.XXXXXX)
trap 'rm -rf "$scenes" "$pictures"' EXIT
failures=0

# The folders and apps of stages made since `$1`, a file made before the run.
made_after() { find /tmp -maxdepth 1 -name 'stage.*' -type d -newer "$1" }
check() {
    local name=$1 mark=$2 left=()
    for attempt in {1..50}; do
        left=($(made_after "$mark"))
        for folder in $left; do pgrep -f -- "-stage $folder/socket" >/dev/null && left+=("app of $folder"); done
        (( ${#left} == 0 )) && break
        sleep 0.2
    done
    if (( ${#left} )); then print "FAIL $name: left $left"; failures=$((failures + 1)); else print "ok   $name"; fi
}
# Runs the stage on `$1` lines until a stage app is up and `$2` seconds have passed, then
# sends signal `$3` to the script.
run() {
    print -l -- ${(s:;:)1} > "$scenes"
    "$repository/Scripts/stage.sh" "$scenes" "$pictures" >/dev/null 2>&1 &
    local script=$!
    for attempt in {1..600}; do pgrep -f -- "-launchOwner $script " >/dev/null && break; sleep 0.5; done
    sleep $2
    kill -$3 $script
    wait $script 2>/dev/null
}

for case in "TERM;wait 60;TERM" "TERM during an alert;alert pause;wait 60;TERM" "KILL during an alert;alert pause;wait 60;KILL"; do
    parts=(${(s:;:)case})
    name=$parts[1] signal=$parts[-1] lines=${(j:;:)parts[2,-2]}
    mark=$(mktemp /tmp/stage-check-mark.XXXXXX)
    run "$lines" 3 $signal
    # A script killed outright runs no trap: its app ends with it, and the next run removes the folder.
    if [[ $signal == KILL ]]; then
        sleep 2
        print -l "quit" > "$scenes"
        "$repository/Scripts/stage.sh" "$scenes" "$pictures" >/dev/null 2>&1
    fi
    check "$name" "$mark"
    rm -f "$mark"
done
exit $failures
