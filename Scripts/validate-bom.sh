#!/bin/sh
# Validates a CycloneDX bill of materials against the JSON schema of its specification version,
# with cyclonedx-cli, the CycloneDX project's own tool, which carries the schemas. The tool is
# not kept in the repository: the release named here is downloaded into the folder given and
# used only when its checksum is the one named here.
#
# Usage: validate-bom.sh <bom.json> <folder to keep the tool in>
set -eu

bom=$1
folder=$2
release=v0.33.1

case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) asset=cyclonedx-linux-x64 checksum=bfc8b2538da86fe239bc53658bbb63c1c8c510a293c1e6891aa5bea5d3c58746 ;;
    Darwin-arm64) asset=cyclonedx-osx-arm64 checksum=750c148780154833f6401f9067d08c5a4c31567b6ee3c26c062c3a95c62d741c ;;
    *) echo "error: no checksum of cyclonedx-cli $release is named here for $(uname -s) on $(uname -m)." >&2; exit 1 ;;
esac

sha256() {
    if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d ' ' -f 1
}

tool="$folder/$asset-$release"
if [ ! -f "$tool" ] || [ "$(sha256 "$tool")" != "$checksum" ]; then
    mkdir -p "$folder"
    curl -fsSL --max-time 300 -o "$tool" "https://github.com/CycloneDX/cyclonedx-cli/releases/download/$release/$asset"
    if [ "$(sha256 "$tool")" != "$checksum" ]; then
        rm -f "$tool"
        echo "error: the download of cyclonedx-cli $release does not have the checksum named in this script." >&2
        exit 1
    fi
    chmod +x "$tool"
fi

# The specification version is the file's own, so that the file is never checked against another.
version=$(jq -r '.specVersion' "$bom")
"$tool" validate --input-file "$bom" --input-format json --input-version "v$(printf '%s' "$version" | tr . _)" --fail-on-errors
