# shellcheck shell=bash disable=SC2016  # the checks are bash -c scripts, expanded when they run
# Argument parsing (parse_args): no VM, no host tools needed.

check "--help exits 0" ./vm-browser.sh --help
fails "an unknown argument is refused" ./vm-browser.sh --bogus
fails "no browser and no --rpm is refused" ./vm-browser.sh --os fedora
fails "an unknown --os is refused" ./vm-browser.sh --os debian firefox
check "sourcing the script runs nothing" bash -c 'out=$(source ./vm-browser.sh 2>&1) && [ -z "$out" ]'
check "Fedora defaults: version 45, name fedora45-browsers" \
  bash -c 'source ./vm-browser.sh; parse_args firefox; [ "$VER" = 45 ] && [ "$NAME" = fedora45-browsers ]'
check "Fedora 44 still works with --version 44" \
  bash -c 'source ./vm-browser.sh; parse_args --version 44 firefox; [ "$VER" = 44 ] && [ "$NAME" = fedora44-browsers ]'
check "both Fedora releases have a pinned signing key" \
  bash -c 'source ./vm-browser.sh; [ -n "${FEDORA_KEYS[44]}" ] && [ -n "${FEDORA_KEYS[45]}" ]'
check "RHEL defaults: version 10, name rhel10-browsers" \
  bash -c 'source ./vm-browser.sh; parse_args --os rhel firefox; [ "$VER" = 10 ] && [ "$NAME" = rhel10-browsers ]'
check "browsers are collected in order" \
  bash -c 'source ./vm-browser.sh; parse_args firefox chrome; [ "${BROWSERS[*]}" = "firefox chrome" ]'

# Option values go into paths, the domain XML, cloud-init and kickstart files (#7).
for bad in "--name ../x" "--name a/b" "--name a.b" "--name -x" "--name x'y" "--name x;y" \
           "--port 80" "--port 99999" "--port 22a" "--memory 0" "--memory 4G" "--cpus x" \
           "--disk 12G;rm" "--disk 0" "--version 44/../x" "--version 4.4"; do
  # shellcheck disable=SC2086  # split into option and value on purpose
  fails "refused: $bad" bash -c 'source ./vm-browser.sh; parse_args "$@" firefox' _ $bad
done
check "accepted: --name work-1 --port 2240 --memory 8 --cpus 2 --disk 20G --version 43" \
  bash -c 'source ./vm-browser.sh; parse_args --name work-1 --port 2240 --memory 8 --cpus 2 --disk 20G --version 43 firefox'

# One VM per trust level (#4): a warning when Prisma and other browsers share a VM.
mix() { bash -c 'source ./vm-browser.sh; DIR=$T/mix; mkdir -p "$DIR"; rm -f "$DIR/browsers"; [ -z "$1" ] || printf "%s\n" $1 > "$DIR/browsers"; shift; parse_args "$@"; warn_mixing 2>&1' _ "$@"; }
export -f mix
check "warns when Prisma joins a VM with Firefox" bash -c 'mix firefox prisma | grep -q WARNING'
check "warns when Firefox joins a VM with Prisma" bash -c 'mix prisma-access-browser-stable firefox | grep -q WARNING'
check "warns when both are asked for at once" bash -c 'mix "" prisma chrome | grep -q WARNING'
check "no warning for Prisma alone" bash -c '[ -z "$(mix "" prisma)" ]'
check "no warning for personal browsers together" bash -c '[ -z "$(mix firefox chrome brave)" ]'

# One network option and on|off for --disposable; the older spellings still work.
check "--network guarded" bash -c 'source ./vm-browser.sh; parse_args --network guarded; [ "$ISOLATE" = 0 ] && [ "$LAN" = 0 ] && [ "$LAN_SET" = 1 ]'
check "--network lan" bash -c 'source ./vm-browser.sh; parse_args --network lan; [ "$ISOLATE" = 0 ] && [ "$LAN" = 1 ]'
check "--network isolated" bash -c 'source ./vm-browser.sh; parse_args --network isolated --allow-port 22; [ "$ISOLATE" = 1 ] && [ "$LAN" = 0 ] && [ "$ALLOW_TCP" = 22 ]'
for bad in "" open LAN "lan;x" "--name"; do
  fails "--network refuses '$bad'" bash -c 'source ./vm-browser.sh; parse_args firefox --network "$1"' _ "$bad"
done
fails "--network isolated with --lan is refused" bash -c 'source ./vm-browser.sh; parse_args --network isolated --lan'
fails "--allow-port with --network lan is refused" bash -c 'source ./vm-browser.sh; parse_args --network lan --allow-port 22'
check "--disposable on / off" bash -c 'source ./vm-browser.sh; parse_args --disposable on; [ "$DISPOSABLE" = 1 ] && parse_args --disposable off && [ "$DISPOSABLE" = 0 ]'
check "bare --disposable before a browser still means on" bash -c 'source ./vm-browser.sh; parse_args --disposable firefox; [ "$DISPOSABLE" = 1 ] && [ "${BROWSERS[*]}" = firefox ]'
check "--persistent still means --disposable off" bash -c 'source ./vm-browser.sh; parse_args --persistent; [ "$DISPOSABLE" = 0 ]'
check "--help is short: under 40 lines" bash -c '[ "$(./vm-browser.sh --help | wc -l)" -lt 40 ]'
check "--help names no older spelling" bash -c '! ./vm-browser.sh --help | grep -qE -- "--(lan|isolate|no-isolate|persistent)\b"'
lan() { bash -c 'source ./vm-browser.sh; DIR=$T/lan; mkdir -p "$DIR"; printf "%s\n" "$1" > "$DIR/lan"; shift; parse_args "$@"; load_lan; echo "$LAN"' _ "$@"; }
export -f lan
check "a run without --network keeps lan" bash -c '[ "$(lan 1 firefox)" = 1 ]'
check "--network guarded overrides a kept lan" bash -c '[ "$(lan 1 --network guarded)" = 0 ]'
check "an isolated run never keeps lan" bash -c '[ "$(lan 1 --isolate)" = 0 ]'
check "a bad value in the lan file means blocked" bash -c '[ "$(lan "1; rm -rf /" firefox)" = 0 ]'
