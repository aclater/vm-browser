# shellcheck shell=bash disable=SC2016  # the checks are bash -c scripts, expanded when they run
# Launchers for one site (--site, #31): names and URLs are checked before they go anywhere.

for u in https://chat.example.com https://chat.example.com/ http://localhost:8000/a/b.html?x=1 'https://x.org/#/in%20box?a=b&c=(1)'; do
  check "--site accepts $u" bash -c 'source ./vm-browser.sh; parse_args --site "Chat=$1"' _ "$u"
done
for u in '' chat.example.com ftp://x.org/ file:///etc/passwd 'javascript:alert(1)' 'https://u:p@x.org/' 'https://x.org/a b' 'https://x.org/$(id)' 'https://x.org/`id`' "https://x.org/'" 'https://x.org/"' 'https://-x.org/' 'https://X.org/' $'https://x.org/\n--no-sandbox' "https://x.org/$(printf 'a%.0s' $(seq 600))"; do
  fails "--site refuses the address $(printf '%q' "${u:0:40}")" bash -c 'source ./vm-browser.sh; parse_args --site "Chat=$1"' _ "$u"
done
for n in '' -x ../x 'a/b' $'a\tb' $'a\nExec=x' 'a;b' "$(printf 'n%.0s' $(seq 41))"; do
  fails "--site refuses the name $(printf '%q' "${n:0:20}")" bash -c 'source ./vm-browser.sh; parse_args --site "$1=https://x.org/"' _ "$n"
done
fails "--site without a name is refused" bash -c 'source ./vm-browser.sh; parse_args --site https://x.org/'

# site_env ARGS...: parses ARGS and writes the sites' launchers with a VM that names chromium.
site_env() {
  HOME=$T/sh bash -c 'source ./vm-browser.sh; parse_args --name s --notify text "$@"; DIR=$HOME/d KEYF=k BKEYF=b KH=h PORT=2299; mkdir -p "$DIR"
    vmsh() { cat >/dev/null; printf "Chromium\n/usr/bin/chromium-browser\n\nchromium-browser\n"; }; vm() { return 1; }
    save_sites && while IFS=$(printf "\t") read -r -u 7 a b c; do make_site "$a" "$b" "$c"; done 7< "$DIR/sites"' _ "$@"
}
export -f site_env
D="\$T/sh/.local/share/applications" B="\$T/sh/.local/bin"
check "a site gets a launcher that opens it in an app window, and a menu entry with its name and window class" \
  bash -c "rm -rf \$T/sh; mkdir -p \$T/sh; site_env chromium --site 'My Chat=https://chat.example.com/a/b?x=1&y=2' && bash -n $B/vmb-s-site-my-chat && grep -qxF 'ARGS=(--app=https://chat.example.com/a/b\?x=1\&y=2)' $B/vmb-s-site-my-chat && grep -qx 'Name=My Chat (s)' $D/vmb-s-site-my-chat.desktop && grep -qx 'StartupWMClass=chrome-chat.example.com__a_b-Default' $D/vmb-s-site-my-chat.desktop"
check "a later run keeps the site, and --site with the same name replaces it" \
  bash -c "site_env chromium --site 'my chat=https://other.example.com/' && [ \"\$(wc -l < \$T/sh/d/sites)\" = 1 ] && grep -q other.example.com $B/vmb-s-site-my-chat"
check "the site's notifications go to its launcher, others to the browser's" \
  bash -c 'source ./vm-browser.sh; DIR=$T/sh/d; notify_map vmb-s-chromium "Chromium (s)" chromium-browser; b64() { printf "%s" "$1" | base64 -w0; }
    app= did=; notify_target "$(b64 chromium-browser)" "$(b64 "other.example.com

hi")"; [ "$did" = vmb-s-site-my-chat ] || exit 1
    notify_target "$(b64 chromium-browser)" "$(b64 "third.example.com

hi")"; [ "$did" = vmb-s-chromium ] || exit 1
    did=none; notify_target - "$(b64 "site:.*")"; [ "$did" = none ]'
check "--remove-site removes the launcher, the menu entry and the notification line" \
  bash -c "site_env --remove-site 'My Chat' && [ ! -e $B/vmb-s-site-my-chat ] && [ ! -e $D/vmb-s-site-my-chat.desktop ] && [ ! -s \$T/sh/d/sites ] && ! grep -q site: \$T/sh/d/notify.map"
fails "--site with only Firefox in the VM is refused" \
  bash -c "echo firefox > \$T/sh/d/browsers; site_env firefox --site 'X=https://x.org/'"
check "the browser named in the run opens the site, otherwise the first installed one" \
  bash -c 'source ./vm-browser.sh; DIR=$T/sc; mkdir -p $DIR; printf "firefox\nchromium\n" > $DIR/browsers; BROWSERS=(); [ "$(chromium_based)" = chromium ] && BROWSERS=(firefox brave) && [ "$(chromium_based)" = brave-browser ]'
check "a browser's own launcher opens no site" \
  bash -c 'launcher_for /usr/bin/firefox && grep -qx "ARGS=()" $T/home/.local/bin/vmb-testvm-testpkg'
