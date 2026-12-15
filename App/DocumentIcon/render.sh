#!/bin/zsh -f
# Render the icon of plugin files (App/Resources/PluginDocument.icns) from PluginDocument.svg: a page with the flower of the
# app icon in outline and one petal of it filled in, the plugin being the piece that is added. The petal is petal-1 of
# App/AppIcon.icon. Needs rsvg-convert (Homebrew librsvg) and iconutil.
set -euo pipefail
cd "${0:A:h}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
set=$work/PluginDocument.iconset
mkdir "$set"
for size in 16 32 128 256 512; do
    rsvg-convert -w $size PluginDocument.svg -o "$set/icon_${size}x${size}.png"
    rsvg-convert -w $((size * 2)) PluginDocument.svg -o "$set/icon_${size}x${size}@2x.png"
done
iconutil -c icns "$set" -o ../Resources/PluginDocument.icns
