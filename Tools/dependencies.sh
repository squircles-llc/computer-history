#!/bin/sh
# Looks at the upstream of everything in Dependencies.json that no package manager updates:
# the source files copied from other projects and the models the app runs. Where an upstream
# has moved past what the inventory has seen, it writes what it saw into the inventory (the
# newest commit or revision as "seen", a new member of a model's family among "known") and
# describes it in the report. An inventory left as it was means nothing has moved. It also
# checks that Dependabot is asked to watch each entry of "packages".
#
# It asks public interfaces only: GitHub's through `gh` (which takes the token of the
# environment, if any) and Hugging Face's.
#
# Usage: dependencies.sh <Dependencies.json> <dependabot.yml> <report to write, in Markdown>
set -eu

inventory=$1
dependabot=$2
report=$3
: > "$report"

fail() {
    echo "error: $*" >&2
    exit 1
}

# Sets a value in the inventory: set_value <jq path> <jq value>
set_value() {
    jq --indent 2 "$1 = $2" "$inventory" > "$inventory.new"
    mv "$inventory.new" "$inventory"
}

# Dependabot reads only its own file; each package entry must be there.
count=$(jq '.packages | length' "$inventory")
index=0
while [ "$index" -lt "$count" ]; do
    ecosystem=$(jq -r ".packages[$index].ecosystem" "$inventory")
    directory=$(jq -r ".packages[$index].directory" "$inventory")
    grep -A 1 "package-ecosystem: \"$ecosystem\"" "$dependabot" | grep -q "directory: \"$directory\"" ||
        fail "Dependencies.json lists $ecosystem in $directory, which .github/dependabot.yml does not watch."
    index=$((index + 1))
done

# Copied sources: the commits to the copied paths after the newest one seen.
count=$(jq '.copied | length' "$inventory")
index=0
while [ "$index" -lt "$count" ]; do
    name=$(jq -r ".copied[$index].name" "$inventory")
    repository=$(jq -r ".copied[$index].repository" "$inventory")
    copied=$(jq -r ".copied[$index].commit" "$inventory")
    seen=$(jq -r ".copied[$index] | .seen // .commit" "$inventory")
    : > "$report.commits"
    for path in $(jq -r ".copied[$index].paths[]" "$inventory"); do
        # Newest first. The commit copied must be among them: it changed the path or was read there.
        gh api "repos/$repository/commits?path=$path&per_page=100" \
            --jq '.[] | [.sha, .commit.committer.date[0:10], (.commit.message | split("\n")[0])] | @tsv' > "$report.all"
        grep -q "^$copied" "$report.all" ||
            fail "$copied is not among the last 100 commits of $repository to $path. Bring the copy up to date, or name a commit that changed that path."
        sed "/^$copied/,\$d" "$report.all" >> "$report.commits"
    done
    newest=$(sort -t "$(printf '\t')" -k 2,2r "$report.commits" | head -n 1 | cut -f 1)
    if [ -n "$newest" ] && [ "$newest" != "$seen" ]; then
        set_value ".copied[$index].seen" "\"$newest\""
        {
            echo "### $name, copied into \`$(jq -r ".copied[$index].folder" "$inventory")\`"
            echo
            echo "Copied at \`$copied\`. All changes since: https://github.com/$repository/compare/$copied...$newest"
            echo
            while IFS="$(printf '\t')" read -r sha date subject; do
                # The subject is another project's text: shown as code, so that it names nobody and links nothing.
                echo "- $date https://github.com/$repository/commit/$sha \`$(printf '%s' "$subject" | tr -d '\`')\`"
            done < "$report.commits"
            echo
        } >> "$report"
    fi
    index=$((index + 1))
done

# Models: the newest revision of the files the installed conversion was made from, and the
# publisher's models of the same family that the inventory does not know.
count=$(jq '.models | length' "$inventory")
index=0
while [ "$index" -lt "$count" ]; do
    name=$(jq -r ".models[$index].name" "$inventory")
    host=$(jq -r ".models[$index].host" "$inventory")
    repository=$(jq -r ".models[$index].repository" "$inventory")
    revision=$(jq -r ".models[$index].revision" "$inventory")
    seen=$(jq -r ".models[$index] | .seen // .revision" "$inventory")
    case "$host" in
        huggingface)
            newest=$(curl -fsS --max-time 60 "https://huggingface.co/api/models/$repository" | jq -r '.sha')
            link="https://huggingface.co/$repository/commits/main"
            ;;
        github)
            newest=$(gh api "repos/$repository/commits?per_page=1" --jq '.[0].sha')
            link="https://github.com/$repository/compare/$revision...$newest"
            ;;
        *) fail "Dependencies.json names the host $host for $name, which this script does not know." ;;
    esac
    [ -n "$newest" ] && [ "$newest" != null ] || fail "no revision was found for $repository."
    lines=""
    if [ "$newest" != "$seen" ]; then
        set_value ".models[$index].seen" "\"$newest\""
        lines="- \`$repository\` is at \`$newest\`; the installed files were made from \`$revision\`. $link"
    fi
    if jq -e ".models[$index].family" "$inventory" >/dev/null; then
        author=$(jq -r ".models[$index].family.author" "$inventory")
        search=$(jq -r ".models[$index].family.search" "$inventory")
        curl -fsS --max-time 60 "https://huggingface.co/api/models?author=$author&search=$search&limit=1000" | jq '[.[].id] | sort' > "$report.family"
        added=$(jq -r --slurpfile now "$report.family" ".models[$index].family.known as \$known | \$now[0] - \$known | .[]" "$inventory")
        if [ -n "$added" ]; then
            set_value ".models[$index].family.known" "(.models[$index].family.known + $(jq -c --slurpfile now "$report.family" ".models[$index].family.known as \$known | \$now[0] - \$known" "$inventory") | sort)"
            for id in $added; do
                lines="$lines${lines:+
}- $author has published \`$id\`. https://huggingface.co/$id"
            done
        fi
    fi
    if [ -n "$lines" ]; then
        {
            echo "### $name"
            echo
            echo "$lines"
            echo
        } >> "$report"
    fi
    index=$((index + 1))
done
rm -f "$report.all" "$report.commits" "$report.family"
