#!/bin/zsh
# Builds showcase and makes it available: the `showcase` command and the Claude Code skill, both linked to this folder.
# Run it again after pulling changes or moving the folder.
set -e
here=${0:a:h}
bin=${SHOWCASE_BIN:-$HOME/.local/bin}
skills=${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills

missing=()
[[ $(sw_vers -productVersion) == <26->.* ]] || missing+=("macOS 26 or later")
[[ $(uname -m) == arm64 ]] || missing+=("a Mac with Apple silicon")
xcrun --find mcpbridge &>/dev/null || missing+=("Xcode with its MCP bridge, selected: sudo xcode-select -s /Applications/Xcode.app")
ffmpeg=
for f in /opt/homebrew/bin/ffmpeg /usr/local/bin/ffmpeg; do [[ -z $ffmpeg && -x $f ]] && ffmpeg=$f; done
if [[ -z $ffmpeg ]] || ! $ffmpeg -hide_banner -encoders 2>/dev/null | grep libx264 >/dev/null; then missing+=("ffmpeg with x264: brew install ffmpeg"); fi
if (( $#missing )); then
    print -u2 "showcase needs:"; print -u2 -l -- "  - "$^missing
    exit 1
fi

# Only links are replaced, never someone's own file or folder.
for place in $bin/showcase $skills/showcase; do
    if [[ -e $place && ! -L $place ]]; then print -u2 "$place exists and isn't a link; move it away and run this again"; exit 1; fi
done

swift build -c release --package-path $here
mkdir -p $bin $skills
ln -sfn $here/.build/release/showcase $bin/showcase
ln -sfn $here/skill $skills/showcase

print "\nInstalled: $bin/showcase and the /showcase skill in $skills"
(( $path[(Ie)$bin] )) || print "Add the command to your PATH: echo 'export PATH=\"$bin:\$PATH\"' >> ~/.zshrc"
print "Once, with Xcode open: showcase approve <any .xcodeproj>, then allow it in Xcode"
