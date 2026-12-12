#!/bin/zsh
# Writes the strings of the sources into the string catalogs, as Xcode does when it builds.
#
#   Scripts/strings.sh
#
# Builds the Debug configuration, then merges the strings the compiler extracted (the
# `.stringsdata` files beside the object files) into `Resources/Localizable.xcstrings`: a new
# string is added, a string no longer used is removed or marked stale, and every comment is
# the one in the source. A string with a count needs its plural forms written into the
# catalog once; `LocalizationTests` says which.
set -eu
repository=${0:A:h:h}
xcodebuild build -project "$repository/App.xcodeproj" -scheme App -destination "platform=macOS" -configuration Debug -derivedDataPath "$repository/build" -quiet
objects=("$repository"/build/Build/Intermediates.noindex/App.build/Debug/App.build/Objects-normal/*/)
[[ ${#objects} -ge 1 ]] || { print -u2 "No object files were built."; exit 1 }
data=("${objects[1]}"*.stringsdata(N))
[[ ${#data} -ge 1 ]] || { print -u2 "The build extracted no strings: is SWIFT_EMIT_LOC_STRINGS on?"; exit 1 }
xcrun xcstringstool sync "$repository/Resources/Localizable.xcstrings" --stringsdata $data
