# Turns cargo-about's listing of licences, and the packages' NOTICE files ($notices: package
# name and version to the file's text), into the page that the About panel shows.

def packages: [.used_by[].crate | "\(.name) \(.version)"] | join(", ");

"<!DOCTYPE html>
<html>
<head>
<meta charset=\"utf-8\">
<style>
body { font-family: -apple-system; font-size: 11px; }
h2 { font-size: 11px; font-weight: 600; margin: 16px 0 2px; }
p { margin: 0 0 6px; }
pre { font-family: -apple-system; font-size: 11px; white-space: pre-wrap; margin: 0; }
</style>
</head>
<body>
<p>Portions of this software may utilize the following copyrighted material, the use of which is hereby acknowledged.</p>",
(.licenses[] | "<h2>\(.name | @html)</h2>\n<p>\(packages | @html)</p>\n<pre>\(.text | @html)</pre>"),
(if $notices == {} then empty else "<h2>Notices</h2>" end),
($notices | to_entries[] | "<p>\(.key | @html)</p>\n<pre>\(.value | @html)</pre>"),
"</body>
</html>"
