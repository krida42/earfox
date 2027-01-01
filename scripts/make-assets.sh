#!/bin/zsh
# Generates Earfox/Resources/Assets.xcassets from Design/ (run from the root of the repository).
#   1. swift scripts/make-icon.swift   → Design/mascot.png, Design/AppIcon-1024.png
#   2. zsh scripts/make-assets.sh      → asset catalog
set -euo pipefail

ASSETS="Earfox/Resources/Assets.xcassets"
mkdir -p "$ASSETS"

cat > "$ASSETS/Contents.json" <<'EOF'
{
  "info" : { "author" : "xcode", "version" : 1 }
}
EOF

# --- App icon (macOS: 16, 32, 128, 256, 512 at @1x and @2x) ---
ICON="$ASSETS/AppIcon.appiconset"
rm -rf "$ICON" && mkdir -p "$ICON"
images=""
for size in 16 32 128 256 512; do
  for scale in 1 2; do
    px=$((size * scale))
    name="icon_${size}x${size}@${scale}x.png"
    sips -z $px $px Design/AppIcon-1024.png --out "$ICON/$name" >/dev/null
    images+="    { \"filename\" : \"$name\", \"idiom\" : \"mac\", \"scale\" : \"${scale}x\", \"size\" : \"${size}x${size}\" },\n"
  done
done
printf '{\n  "images" : [\n%b  ],\n  "info" : { "author" : "xcode", "version" : 1 }\n}\n' "${images%,\\n}\n" > "$ICON/Contents.json"

# --- Mascot (transparent background, a single scale: display it with .resizable()) ---
MASCOT="$ASSETS/Mascot.imageset"
rm -rf "$MASCOT" && mkdir -p "$MASCOT"
cp Design/mascot.png "$MASCOT/mascot.png"
cat > "$MASCOT/Contents.json" <<'EOF'
{
  "images" : [ { "filename" : "mascot.png", "idiom" : "universal" } ],
  "info" : { "author" : "xcode", "version" : 1 },
  "properties" : { "preserves-vector-representation" : false }
}
EOF

# --- Colors (light / dark) ---
# color <name> <light hex> <dark hex>
color() {
  local dir="$ASSETS/$1.colorset" light=$2 dark=$3
  rm -rf "$dir" && mkdir -p "$dir"
  cat > "$dir/Contents.json" <<EOF
{
  "colors" : [
    {
      "color" : { "color-space" : "srgb", "components" : { "alpha" : "1.000", "red" : "0x${light:0:2}", "green" : "0x${light:2:2}", "blue" : "0x${light:4:2}" } },
      "idiom" : "universal"
    },
    {
      "appearances" : [ { "appearance" : "luminosity", "value" : "dark" } ],
      "color" : { "color-space" : "srgb", "components" : { "alpha" : "1.000", "red" : "0x${dark:0:2}", "green" : "0x${dark:2:2}", "blue" : "0x${dark:4:2}" } },
      "idiom" : "universal"
    }
  ],
  "info" : { "author" : "xcode", "version" : 1 }
}
EOF
}

# Apricot/coral taken from the logo. Light: contrast ≈ 3.3:1 with white text (buttons).
color AccentColor E36A4C EF7A5C
# Very soft backgrounds, warm in dark mode too.
color Cream FFF8F1 2A2320
color Peach FDE7D8 3A2B25
color Blush FCE1E2 3B272A

echo "Assets generated in $ASSETS"
