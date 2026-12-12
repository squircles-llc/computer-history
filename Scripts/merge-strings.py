#!/usr/bin/env python3
# Merges two versions of a string catalog (`.xcstrings`) string by string: git's merge driver
# for the catalogs, which `.gitattributes` names and a clone sets up once:
#
#   git config merge.xcstrings.driver "Scripts/merge-strings.py %O %A %B"
#
# Git gives it the common ancestor, this side and the other side, and takes the result from the
# second file. A catalog is one JSON object whose strings are kept in order, so two branches
# that add or change different strings change neighbouring lines, which a merge of lines takes
# for a conflict. Here every object is merged by its keys, at every depth: a value changed on
# one side only is taken from that side, and a value changed on both sides to the same value is
# taken once. A translation's text and its state (whether a person reviewed it) are one value. The keys keep the order of the side that reordered them, if one did, and a key
# only one side has comes after the key it follows on that side. Only a value changed on both
# sides to different values is a conflict: then the files are merged by lines, as git would,
# with conflict markers, and the driver says it failed and which value both sides changed.
#
# The result is written as Xcode writes a catalog: two spaces of indentation, " : " between a
# key and its value, characters outside ASCII as they are, and a newline at the end.
import json
import subprocess
import sys


class Conflict(Exception):
    pass


MISSING = object()


# The objects whose values make one statement together, merged as one value: a translation's
# text and whether a person has reviewed it.
WHOLE = {"stringUnit"}


def same(a, b):
    """Whether two values are equal, the order of their keys included."""
    if isinstance(a, dict) and isinstance(b, dict):
        return list(a) == list(b) and all(same(a[key], b[key]) for key in a)
    return a == b


def merge(base, ours, theirs, path=()):
    if same(ours, theirs):
        return ours
    if same(base, ours):
        return theirs
    if same(base, theirs):
        return ours
    divisible = not path or path[-1] not in WHOLE
    if divisible and isinstance(ours, dict) and isinstance(theirs, dict) and (base is MISSING or isinstance(base, dict)):
        return merge_objects({} if base is MISSING else base, ours, theirs, path)
    raise Conflict(" > ".join(path))


def merge_objects(base, ours, theirs, path):
    merged = {}
    for key in ordered_keys(base, ours, theirs):
        value = merge(base.get(key, MISSING), ours.get(key, MISSING), theirs.get(key, MISSING), path + (key,))
        if value is not MISSING:
            merged[key] = value
    return merged


def ordered_keys(base, ours, theirs):
    """The keys in the order of the side that reordered them, if one did, else in this side's; each key only the other side has is placed after the key it follows there."""
    if not reordered(ours, base) and reordered(theirs, base):
        ours, theirs = theirs, ours
    keys = list(ours)
    position = {each: index for index, each in enumerate(keys)}
    previous = None
    for key in theirs:
        if key not in position:
            index = position[previous] + 1 if previous is not None else 0
            keys.insert(index, key)
            position = {each: index for index, each in enumerate(keys)}
        previous = key
    return keys


def reordered(side, base):
    """Whether `side` holds the keys it kept of `base` in another order."""
    return [key for key in side if key in base] != [key for key in base if key in side]


def read(path):
    with open(path, encoding="utf-8") as file:
        return json.load(file, object_pairs_hook=unique_keys)


def unique_keys(pairs):
    """An object of the file, which may not name a key twice: a reader would keep one value."""
    keys = [key for key, _ in pairs]
    if len(set(keys)) != len(keys):
        raise ValueError("a key is named twice")
    return dict(pairs)


def main(base_path, ours_path, theirs_path):
    try:
        merged = merge(read(base_path), read(ours_path), read(theirs_path))
    except (Conflict, ValueError) as error:
        reason = f"both sides changed {error}" if isinstance(error, Conflict) else f"a side is not a catalog: {error}"
        # A value both sides changed, or a side that is not JSON: merged by lines, with markers
        # where the lines conflict, and a conflict whatever the lines do. A merge of lines can
        # succeed where the values conflict, as when both sides add one string at different
        # places, and leave a key twice.
        print(f"merge-strings: {reason}", file=sys.stderr)
        subprocess.run(["git", "merge-file", "-L", "ours", "-L", "base", "-L", "theirs", ours_path, base_path, theirs_path])
        return 1
    with open(ours_path, "w", encoding="utf-8") as file:
        file.write(json.dumps(merged, indent=2, separators=(",", " : "), ensure_ascii=False) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(*sys.argv[1:4]))
