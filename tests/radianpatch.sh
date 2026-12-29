#!/bin/zsh
# Tests radianpatch on a stand-in for Radian: a small signed app with a Sparkle framework that
# does nothing. Never touches the real one. Each part has its own folder, so make check runs them
# at the same time.
#   tests/radianpatch.sh install|setup|releases|check-radian|update-radian
set -uo pipefail
cd "${0:A:h}/.."
work=$(mktemp -d); work=${work:A}
# macOS shows these paths with or without /private, so processes are matched by the folder's own name.
trap 'pkill -f "/${work:t}/"; kill $watchdog 2>/dev/null; defaults delete $RADIANPATCH_ANSWERS 2>/dev/null; rm -rf "$work" ~/Library/Preferences/$RADIANPATCH_ANSWERS.plist' EXIT
perl -e 'sleep 60; kill TERM => shift' $$ & watchdog=$!
trap 'echo "✗ stopped, or took longer than a minute"; exit 1' TERM INT
export RADIANPATCH_HOME="$work/home folder" RADIANPATCH_APP=$work/Radian.app RADIANPATCH_REQUIREMENT='identifier "studio.lustral.browser"'
export RADIANPATCH_RELEASES=file://$work/releases RADIANTWEAKS_DOMAIN=com.radiantweaks.test.$$ RADIANTWEAKS_LINK_DIR=$work/links RADIANPATCH_ANSWERS=com.radiantweaks.test.$$.answers LOADED=$work/loaded
patch=$PWD/build/radianpatch failed=0

ok() { if eval "$2"; then echo "✓ $1"; else echo "✗ $1"; failed=1; fi }
value() { $patch ${2:-status} | plutil -extract $1 raw -o - -; }

# make_app <folder> <version> <build>
make_app() {
  local app=$1 b=$1/Contents/Frameworks/Sparkle.framework/Versions/B
  mkdir -p $app/Contents/MacOS $b/Resources
  ln -s B ${b:h}/Current; ln -s Versions/Current/Sparkle ${b:h:h}/Sparkle; ln -s Versions/Current/Resources ${b:h:h}/Resources
  for plist in $app/Contents/Info.plist $b/Resources/Info.plist; do plutil -create xml1 $plist; done
  plutil -insert CFBundleIdentifier -string studio.lustral.browser $app/Contents/Info.plist
  plutil -insert CFBundleExecutable -string Radian $app/Contents/Info.plist
  plutil -insert CFBundleShortVersionString -string $2 $app/Contents/Info.plist
  plutil -insert CFBundleVersion -string $3 $app/Contents/Info.plist
  plutil -insert CFBundleIdentifier -string org.sparkle-project.Sparkle $b/Resources/Info.plist
  plutil -insert CFBundleExecutable -string Sparkle $b/Resources/Info.plist
  echo 'int sparkle(void) { return 0; }' | clang -arch arm64 -x c - -dynamiclib -Wl,-headerpad,0x100 -install_name @rpath/Sparkle.framework/Versions/B/Sparkle -o $b/Sparkle
  echo 'int sparkle(void); int pause(void); int main(void) { return sparkle() + pause(); }' | clang -arch arm64 -x c - -x none $b/Sparkle -Wl,-rpath,@executable_path/../Frameworks -o $app/Contents/MacOS/Radian
  codesign -fs - $b 2>/dev/null; codesign -fs - $app 2>/dev/null
}

# Stands in for the add-on, and says when it's loaded.
addon() {
  echo "#include <stdio.h>
#include <stdlib.h>
__attribute__((constructor)) static void load(void) { FILE *f = fopen(getenv(\"LOADED\"), \"w\"); fputs(\"$1\", f); fclose(f); }" | clang -arch arm64 -x c - -dynamiclib -o $2
}
# Opens it, and prints what the add-on said. The stand-in runs until it's killed, so if nothing was said in 2 seconds, nothing loaded.
opened() {
  rm -f $LOADED; $RADIANPATCH_APP/Contents/MacOS/Radian & local pid=$!
  for _ in {1..20}; do [[ -s $LOADED ]] && break; sleep 0.1; done
  kill $pid; wait $pid 2>/dev/null; cat $LOADED 2>/dev/null
}

release() {
  local new=$work/new; rm -rf $new; mkdir -p $new $work/releases/download/$1 $work/releases/latest/download
  addon $1 $new/RadianTweaks.dylib; echo '{"patches":[]}' >$new/patches.json; cp $patch $new/radianpatch; for tool in radiantweaks safari-passkey apple-passwords radian radian-libc.so; do cp /usr/bin/true $new/$tool; done
  ditto -c -k $new $work/releases/download/$1/RadianTweaks.zip
  echo "{\"tag\":\"$1\",\"digest\":\"$(shasum -a 256 $work/releases/download/$1/RadianTweaks.zip | cut -d' ' -f1)\",\"radian\":\"1.0\"}" >$work/releases/latest/download/release.json
}

make_app $RADIANPATCH_APP 1.0 10
mkdir -p $RADIANPATCH_HOME/bin $RADIANTWEAKS_LINK_DIR; addon one $RADIANPATCH_HOME/RadianTweaks.dylib

# What Radian saves when its developer answers: whether there's an update.
asked() { ((++asks)); defaults write $RADIANPATCH_ANSWERS updates.lastAttempt -date "$(date -u -v+${asks}M '+%F %T +0000')"; }
answer() {
  asked; local now=$(( $(date +%s) + asks )); local payload=$(printf '{"issuedAt":%s,"expiresAt":%s,"update":%s}' $now $((now + ${2:-172800})) "$1" | base64 | tr '+/' '-_' | tr -d '=')
  defaults write $RADIANPATCH_ANSWERS updates.decision -data $(printf '{"payload":"%s"}' $payload | xxd -p | tr -d '\n')
}
close() { pkill -f "/${work:t}/Radian.app/"; }
begin() { rm -f $LOADED; $patch update-radian --relaunch >$work/update.txt & update=$!; sleep 1.5; }
back='[[ $(value patched) == true && $(value open) == true && $(cat $LOADED) == one ]]'
asks=0; answer null

case ${1:-} in
install)
  before=$(cd $RADIANPATCH_APP && find . -type f -exec shasum {} + | sort)

  ok "a new copy is official" '[[ $(value patched) == false ]]'
  ok "install" '$patch install >/dev/null && [[ $(value patched) == true ]]'
  ok "the add-on loads" '[[ $(opened) == one ]]'
  ok "Radian's own executable is unchanged" '[[ $(cd $RADIANPATCH_APP && shasum ./Contents/MacOS/Radian) == $(grep MacOS/Radian <<<$before) ]]'
  ok "installing twice changes nothing" '$patch install >/dev/null && [[ $(opened) == one ]]'
  ok "uninstall restores every file" '$patch uninstall >/dev/null && [[ $(cd $RADIANPATCH_APP && find . -type f -exec shasum {} + | sort) == $before && ! -L $RADIANPATCH_APP/Contents/Frameworks/RadianTweaks.dylib ]]'
  ok "nothing loads afterwards" '[[ -z $(opened) ]]'

  mkdir $RADIANPATCH_HOME/cli
  for tool in radiantweaks radian; do touch $RADIANPATCH_HOME/bin/$tool; ln -s $RADIANPATCH_HOME/bin/$tool $RADIANTWEAKS_LINK_DIR/$tool; done
  ok "purge deletes everything" '$patch uninstall --purge >/dev/null && [[ ! -e $RADIANPATCH_HOME && -z $(ls $RADIANTWEAKS_LINK_DIR) && $(value patched) == false ]]'
  mkdir -p $RADIANPATCH_HOME; addon one $RADIANPATCH_HOME/RadianTweaks.dylib

  xattr -w com.apple.quarantine '0081;00000000;Test;' $RADIANPATCH_APP
  ok "refuses a Radian that was never opened" '! $patch install 2>/dev/null && [[ $(value patched) == false ]]'
  xattr -d com.apple.quarantine $RADIANPATCH_APP
  echo x >>$RADIANPATCH_APP/Contents/Frameworks/Sparkle.framework/Versions/B/Resources/Info.plist
  ok "refuses a Radian someone else changed" '! $patch install 2>/dev/null && [[ $(value patched) == false ]]'
  ;;
setup)
  close; rm -rf $RADIANPATCH_HOME; release v1
  get() { sh get.sh </dev/null >$work/get.txt 2>&1; }
  xattr -w com.apple.quarantine '0081;00000000;Test;' $RADIANPATCH_APP
  (sleep 2; xattr -d com.apple.quarantine $RADIANPATCH_APP) &
  ok "one line installs it, after opening a new Radian" 'get && [[ $(value installed) == v1 && $(value patched) == true && $(value open) == true ]] && grep -q "first time" $work/get.txt'
  sleep 0.5
  ok "Radian opens with it, and shows the Tweaks page" '[[ $(cat $LOADED) == v1 && $(defaults read $RADIANTWEAKS_DOMAIN showTweaks) == 1 ]]'
  ok "the commands are linked" '[[ $(readlink $RADIANTWEAKS_LINK_DIR/radian) == $RADIANPATCH_HOME/bin/radian ]]'

  $patch uninstall --purge >/dev/null
  chflags uchg $RADIANPATCH_APP/Contents/Frameworks  # refuses changes with the same error as macOS
  get & sleep 3
  ok "it waits while macOS doesn't allow it" 'kill -0 $! && grep -q "App Management" $work/get.txt && [[ $(value patched) == false ]]'
  chflags nouchg $RADIANPATCH_APP/Contents/Frameworks; wait $!
  ok "and goes on by itself" '[[ $(value patched) == true ]]'

  release v2
  ok "doing it again updates it" 'get && [[ $(value installed) == v2 && $(value patched) == true ]]'
  echo x >>$work/releases/download/v2/RadianTweaks.zip
  ok "a damaged download changes nothing" '! get && grep -q damaged $work/get.txt && [[ $(value installed) == v2 && $(value open) == true ]]'
  ;;
releases)
  $patch install >/dev/null; release v2
  ok "a source build isn't offered releases" '[[ $(value available check) == false ]] && $patch self-update >/dev/null && [[ ! -e $RADIANPATCH_HOME/staged/RadianTweaks ]]'
  plutil -create xml1 $RADIANPATCH_HOME/release.plist; plutil -insert tag -string v1 $RADIANPATCH_HOME/release.plist; plutil -insert digest -string old $RADIANPATCH_HOME/release.plist
  ok "a release is offered the next one" '[[ $(value available check) == true && $(value latest check) == v2 ]]'
  ok "self-update downloads it" '$patch self-update >/dev/null && [[ $(value staged) == v2 && $(opened) == one ]]'
  ok "apply installs it" '$patch apply >/dev/null && [[ $(value installed) == v2 && $(value available check) == false && $(opened) == v2 ]]'
  release v3; echo x >>$work/releases/download/v3/RadianTweaks.zip
  ok "a damaged download is refused" '! $patch self-update 2>/dev/null && [[ $(value installed) == v2 && ! -e $RADIANPATCH_HOME/staged/RadianTweaks ]]'
  ;;
check-radian)
  $patch install >/dev/null
  ok "Radian's last answer is enough to know it's the newest" '[[ $(value radianChecked) == <-> ]] && ! value radianUpdate >/dev/null 2>&1'
  answer '{"version":"1.0","build":11}'
  ok "an update with the same version counts" '[[ $(value radianUpdate) == 1.0 ]]'
  answer '{"version":"1.0","build":10}'
  ok "but not the one Radian already has" '! value radianUpdate >/dev/null 2>&1'
  answer null -1000
  ok "an old answer doesn't count" '! value radianChecked >/dev/null 2>&1'

  $RADIANPATCH_APP/Contents/MacOS/Radian & disown; sleep 0.5

  begin
  ok "the original opens to check" '[[ $(value patched) == false && $(value open) == true ]]'
  answer null; wait $update; sleep 0.5
  ok "with no update, the tweaks come straight back" "$back && grep -q newest $work/update.txt"

  begin; asked; wait $update; sleep 0.5
  ok "and when Radian can't check" "$back && grep -q \"couldn't check\" $work/update.txt"

  begin; close; wait $update
  ok "and when Radian is closed early" '[[ $(value patched) == true ]]'

  ;;
update-radian)
  $patch install >/dev/null; $RADIANPATCH_APP/Contents/MacOS/Radian & disown; begin
  answer '{"version":"2.0"}'; sleep 1.5
  ok "with an update, the original stays open" '[[ $(value patched) == false && $(value open) == true ]] && grep -q "2.0 is out" $work/update.txt'
  close; kill $update; wait $update
  ok "a force quit in the Dock doesn't lose the tweaks" '[[ $(value patched) == true ]]'

  $RADIANPATCH_APP/Contents/MacOS/Radian & disown; begin; answer '{"version":"2.0"}'; sleep 1
  # Radian closes while its installer works, for longer than radianpatch waits for a plain quit.
  make_app $work/Radian-2.app 2.0 20
  mkdir -p $work/studio.lustral.browser; cp /bin/sleep $work/studio.lustral.browser/Autoupdate; codesign -fs - $work/studio.lustral.browser/Autoupdate 2>/dev/null
  $work/studio.lustral.browser/Autoupdate 5 & installer=$!
  close; wait $installer
  ok "waits while Radian installs an update" '[[ $(value patched) == false ]]'
  mv $RADIANPATCH_APP $work/old.app; mv $work/Radian-2.app $RADIANPATCH_APP
  rm -f $LOADED; $RADIANPATCH_APP/Contents/MacOS/Radian & disown
  wait $update; sleep 0.5
  ok "tweaks come back in the new Radian" "$back && [[ \$(value radian) == '2.0 (20)' ]]"
  ;;
*) echo "usage: tests/radianpatch.sh install|setup|releases|check-radian|update-radian" >&2; exit 2 ;;
esac
exit $failed
