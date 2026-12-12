#!/bin/sh
# Looks at the upstream of everything in the bill of materials (bom.json, CycloneDX) that no
# package manager updates: every component with a package URL (GitHub or Hugging Face) at the
# commit, revision or release taken. A component that is made from another's work names what it
# was made from as an ancestor of its pedigree, and the package URL is the ancestor's. Where an
# upstream has moved past what the file has seen, the script writes what it saw into that
# component's properties and describes it in the report. A file left as it was means nothing
# has moved. A GitHub version that is a commit is compared with the newest commit; any other is
# a release's tag and is compared with the latest release. The properties:
#
#   computer-history:watch:path    a path of the upstream repository; only commits to these paths count
#   computer-history:watch:seen    the newest commit or revision seen
#   computer-history:watch:family  a search among the publisher's models on Hugging Face
#   computer-history:watch:known   a model that the search is known to find
#
# It also checks that Dependabot is asked to watch each component whose versions are fixed in
# a manifest (computer-history:dependabot:ecosystem and computer-history:dependabot:directory).
#
# It asks public interfaces only: GitHub's through `gh` (which takes the token of the
# environment, if any) and Hugging Face's.
#
# Usage: dependencies.sh <bom.json> <dependabot.yml> <report to write, in Markdown>
set -eu

bom=$1
dependabot=$2
report=$3
: > "$report"
tab=$(printf '\t')

fail() {
    echo "error: $*" >&2
    exit 1
}

functions='
def property($name): first(.properties[]? | select(.name == $name) | .value) // "";
def values($name): [.properties[]? | select(.name == $name) | .value];
def package: (.purl // "") | capture("^pkg:(?<type>[^/]+)/(?<repository>[^@?#]+)(@(?<version>[^?#]+))?$") // {};
'

# Reads from the component at a path: read_value <path> <jq filter>
read_value() {
    jq -r --argjson path "$1" "$functions getpath(\$path) | $2" "$bom"
}

# Writes the properties of the component at a path: the ones kept, the new ones, then the known models in order.
# write_properties <path> <jq filter over the properties, as $properties>
write_properties() {
    jq --indent 2 --argjson path "$1" "setpath(\$path + [\"properties\"]; (getpath(\$path).properties // []) as \$properties | ($2)
        | map(select(.name != \"computer-history:watch:known\")) + (map(select(.name == \"computer-history:watch:known\")) | sort_by(.value)))" "$bom" > "$bom.new"
    mv "$bom.new" "$bom"
}

# Dependabot reads only its own file; each manifest named here must be there.
jq -r "$functions"'.components[] | select(property("computer-history:dependabot:ecosystem") != "") | [property("computer-history:dependabot:ecosystem"), property("computer-history:dependabot:directory")] | @tsv' "$bom" > "$report.manifests"
while IFS="$tab" read -r ecosystem directory; do
    grep -A 1 "package-ecosystem: \"$ecosystem\"" "$dependabot" | grep -q "directory: \"$directory\"" ||
        fail "bom.json names $ecosystem in $directory, which .github/dependabot.yml does not watch."
done < "$report.manifests"

# The commits of a GitHub repository after one of them, newest first, as lines of commit, date
# and subject. With paths, only the commits to those paths: commits_after <repository> <commit> <paths>
# A commit counts when the one taken is among its ancestors, as GitHub's comparison says; the
# commit taken need not have changed a path itself (a release's commit often changes only the
# version). The newest 100 commits to a path are read, newest first, until one is not after it.
commits_after() {
    : > "$report.commits"
    for watched in ${3:-.}; do
        gh api "repos/$1/commits?per_page=100$([ "$watched" = . ] || echo "&path=$watched")" \
            --jq '.[] | [.sha, .commit.committer.date[0:10], (.commit.message | split("\n")[0])] | @tsv' > "$report.all"
        found=no
        while IFS="$tab" read -r sha date subject; do
            [ "$(gh api "repos/$1/compare/$2...$sha" --jq '.status')" = ahead ] || { found=yes; break; }
            printf '%s\t%s\t%s\n' "$sha" "$date" "$subject" >> "$report.commits"
        done < "$report.all"
        [ "$found" = yes ] ||
            fail "none of the last 100 commits of $1$([ "$watched" = . ] || echo " to $watched") is the commit taken or older. Bring what was taken up to date."
    done
    sort -u -t "$tab" -k 2,2r -k 1,1 -o "$report.commits" "$report.commits"
}

# Every component, and under it every ancestor at any depth, that has a package URL.
count=$(jq '.components | length' "$bom")
index=0
while [ "$index" -lt "$count" ]; do
    lines=""
    jq -c --argjson index "$index" '.components[$index] | path(.. | select(type == "object" and has("purl"))) | ["components", $index] + .' "$bom" > "$report.watched"
    while IFS= read -r path; do
        type=$(read_value "$path" 'package.type // ""')
        repository=$(read_value "$path" 'package.repository // ""')
        version=$(read_value "$path" 'package.version // ""')
        [ -n "$repository" ] || fail "$(jq -r ".components[$index].name" "$bom") has a package URL that this script cannot read."
        [ "$version" = "$(read_value "$path" '.version // ""')" ] ||
            fail "the version of $repository is not the one in its package URL."
        seen=$(read_value "$path" 'property("computer-history:watch:seen")')
        paths=$(read_value "$path" 'values("computer-history:watch:path") | join(" ")')
        family=$(read_value "$path" 'property("computer-history:watch:family")')

        # The newest commit or revision, where one was taken.
        if [ -n "$version" ]; then
            case "$type" in
                github)
                    if ! printf '%s' "$version" | grep -Eqx '[0-9a-f]{40}'; then
                        : > "$report.commits"
                        newest=$(gh api "repos/$repository/releases/latest" --jq '.tag_name')
                        [ -z "$newest" ] || [ "$newest" = "${seen:-$version}" ] ||
                            lines="$lines- \`$repository\` has the release \`$newest\`; the one in use is \`$version\`. https://github.com/$repository/releases
"
                        link=""
                    else
                    commits_after "$repository" "$version" "$paths"
                    newest=$(head -n 1 "$report.commits" | cut -f 1)
                    newest=${newest:-$version}
                    link="https://github.com/$repository/compare/$version...$newest"
                    fi
                    ;;
                huggingface)
                    : > "$report.commits"
                    newest=$(curl -fsS --max-time 60 "https://huggingface.co/api/models/$repository" | jq -r '.sha // ""')
                    link="https://huggingface.co/$repository/commits/main"
                    ;;
                *) fail "$repository has a package URL of the type $type, which this script does not know." ;;
            esac
            [ -n "$newest" ] || fail "no revision was found for $repository."
            if [ "$newest" != "${seen:-$version}" ]; then
                write_properties "$path" '$properties | map(select(.name != "computer-history:watch:seen")) + [{name: "computer-history:watch:seen", value: "'"$newest"'"}]'
                [ -z "$link" ] || lines="$lines- \`$repository\` is at \`$newest\`${paths:+ in \`$paths\`}; what is in use was made from \`$version\`. $link
"
                while IFS="$tab" read -r sha date subject; do
                    # The subject is another project's text: shown as code, so that it names nobody and links nothing.
                    lines="$lines  - $date https://github.com/$repository/commit/$sha \`$(printf '%s' "$subject" | tr -d '\`')\`
"
                done < "$report.commits"
            fi
        fi

        # The publisher's models of the same family that the file does not know.
        if [ -n "$family" ]; then
            [ "$type" = huggingface ] || fail "$repository names a family of models, which this script can search only on Hugging Face."
            author=${repository%%/*}
            curl -fsS --max-time 60 "https://huggingface.co/api/models?author=$author&search=$family&limit=1000" | jq '[.[].id]' > "$report.family"
            added=$(jq -c --argjson path "$path" --slurpfile now "$report.family" "$functions"'$now[0] - (getpath($path) | values("computer-history:watch:known")) | sort' "$bom")
            if [ "$added" != "[]" ]; then
                write_properties "$path" '$properties + ('"$added"' | map({name: "computer-history:watch:known", value: .}))'
                for id in $(printf '%s' "$added" | jq -r '.[]'); do
                    lines="$lines- $author has published \`$id\`. https://huggingface.co/$id
"
                done
            fi
        fi
    done < "$report.watched"
    if [ -n "$lines" ]; then
        {
            echo "### $(jq -r ".components[$index].name" "$bom")"
            echo
            printf '%s\n' "$lines"
        } >> "$report"
    fi
    index=$((index + 1))
done
rm -f "$report.manifests" "$report.watched" "$report.all" "$report.commits" "$report.family"
