# shellcheck shell=bash disable=SC2016,SC2034  # the checks are bash -c scripts, expanded when they run; iso_env sets vm-browser.sh's variables
# --isolate: the options, the VM definition, and the table the helper on the desktop loads
# (built by the helper that write_isolation generates, run here with its "rules" command).
# Uses before() from test_netguard.sh.

# iso_env: a VM folder with an isolated VM's files, for a check that has sourced vm-browser.sh.
iso_env() {
  NAME=iso-test DIR=$T/iso; rm -rf "$DIR"; mkdir -p "$DIR"; echo 2231 > "$DIR/port"; PORT=2231
  export XDG_RUNTIME_DIR=$T/iso-run; mkdir -p "$XDG_RUNTIME_DIR"
  ALLOW_TCP=${1:-} ALLOW_UDP=${2:-}; write_isolation 52:54:00:12:34:56
}
export -f iso_env
# iso_rules TCP UDP: the table for a desktop with the resolver 192.168.1.1 and the addresses
# 192.168.1.50 and 192.168.122.1.
iso_rules() { source ./vm-browser.sh; iso_env "$@" && "$DIR/isolate-net" rules "192.168.1.1" "192.168.1.50 192.168.122.1"; }
export -f iso_rules

check "--isolate, --no-isolate and --allow-port are parsed" \
  bash -c 'source ./vm-browser.sh; parse_args --isolate --allow-port 22 --allow-port 8443/tcp,5353/udp firefox; [ "$ISOLATE" = 1 ] && [ "$ALLOW_TCP" = 22,8443 ] && [ "$ALLOW_UDP" = 5353 ]'
check "--no-isolate is parsed" bash -c 'source ./vm-browser.sh; parse_args --no-isolate; [ "$ISOLATE" = 0 ]'
check "--isolate alone is enough for an existing VM" bash -c 'source ./vm-browser.sh; parse_args --isolate'
for bad in 0 65536 22/sctp '22,' ',22' '22,,23' "22 23" abc '22;id' '$(id)' ''; do
  fails "--allow-port refuses $(printf '%q' "$bad")" bash -c 'source ./vm-browser.sh; parse_args --isolate --allow-port "$1" firefox' _ "$bad"
done
fails "--allow-port without a value is refused" bash -c 'source ./vm-browser.sh; parse_args firefox --isolate --allow-port'
fails "--allow-port with --no-isolate is refused" bash -c 'source ./vm-browser.sh; parse_args --no-isolate --allow-port 22 firefox'
fails "--isolate with --lan is refused" bash -c 'source ./vm-browser.sh; parse_args --isolate --lan firefox'
check "an isolated VM has no libvirt network card: qemu connects to the helper's socket" \
  bash -c 'source ./vm-browser.sh; iso_env; MEM=4 CPUS=2 OS=fedora VER=44; x=$(domain_xml "" ""); ! grep -q "<interface" <<< "$x" && grep -q "xmlns:qemu=" <<< "$x" && grep -q "addr.path=$XDG_RUNTIME_DIR/vm-browser-iso-test/net.sock" <<< "$x" && grep -q "mac=52:54:00:12:34:56,bus=pcie.0" <<< "$x"'
check "a VM that is not isolated keeps the passt card and has no qemu arguments" \
  bash -c 'source ./vm-browser.sh; NAME=n DIR=$T/none PORT=2231 MEM=4 CPUS=2 OS=fedora VER=44; x=$(domain_xml "" ""); grep -q "<backend type=.passt./>" <<< "$x" && grep -q "start=.2231. to=.22." <<< "$x" && ! grep -q qemu: <<< "$x"'
if command -v xmllint >/dev/null; then
  check "both definitions are well-formed XML" \
    bash -c 'source ./vm-browser.sh; NAME=n DIR=$T/none PORT=2231 MEM=4 CPUS=2 OS=fedora VER=44; domain_xml "" "" | xmllint --noout - && iso_env && domain_xml "" "" | xmllint --noout -'
fi
fails "a runtime folder that would break the qemu option is refused" \
  bash -c 'source ./vm-browser.sh; iso_env; XDG_RUNTIME_DIR="$T/a,b"; net_socket'
check "the table rejects IPv6, the desktop's addresses and every private, shared and link-local range" \
  bash -c 'r=$(iso_rules) && grep -q "meta nfproto ipv6 counter reject" <<< "$r" && grep -q "ip daddr 192.168.1.50 counter reject" <<< "$r" && grep -q "ip daddr 192.168.122.1 counter reject" <<< "$r" && for n in 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16; do grep -q "ip daddr {.*$n.*} counter reject" <<< "$r" || exit 1; done'
check "DNS passes only to the desktop's resolvers; multicast and broadcast are dropped" \
  bash -c 'r=$(iso_rules) && grep -q "ip daddr 192.168.1.1 meta l4proto { tcp, udp } th dport 53 accept" <<< "$r" && [ "$(grep -c "dport 53" <<< "$r")" = 1 ] && grep -q "ip daddr { 224.0.0.0/4, 255.255.255.255 } counter drop" <<< "$r"'
check "with no --allow-port nothing but DNS and replies is accepted by a rule" \
  bash -c 'r=$(iso_rules) && [ "$(grep -c " accept\$" <<< "$r")" = 3 ]'
check "--allow-port ports are accepted after the desktop's addresses are rejected, before the private ranges" \
  bash -c 'r=$(iso_rules 22,8443 5353) && before "$r" "ip daddr 192.168.122.1 counter reject" "tcp dport { 22,8443 } accept" && before "$r" "tcp dport { 22,8443 } accept" "192.168.0.0/16" && before "$r" "udp dport { 5353 } accept" "192.168.0.0/16" && before "$r" "nfproto ipv6 counter reject" "tcp dport"'
fails "a port list changed by hand into something else is refused" \
  bash -c 'source ./vm-browser.sh; iso_env 22; sed -i "s/^ALLOW_TCP=.*/ALLOW_TCP=22 } accept; drop {/" "$DIR/isolate.conf"; "$DIR/isolate-net" rules 192.168.1.1 ""'
check "addresses that are not plain IPv4 never reach the table" \
  bash -c 'source ./vm-browser.sh; iso_env; r=$("$DIR/isolate-net" rules "192.168.1.1 fe80::1 x;y" "10.0.0.5 } drop") && ! grep -qE "fe80|x;y|\} drop" <<< "$r" && grep -q "ip daddr 10.0.0.5 counter reject" <<< "$r"'
check "the helper starts passt only after the table is loaded and checked" \
  bash -c 'source ./vm-browser.sh; iso_env; h=$(cat "$DIR/isolate-net"); before "$h" "nft -f" "exec \"\${in[@]}\" passt" && before "$h" "nft list table inet vm_browser_isolate" "exec \"\${in[@]}\" passt"'
check "the helper keeps the desktop's loopback out: no gateway mapping, no loopback forwards, SSH on 127.0.0.1 only" \
  bash -c 'source ./vm-browser.sh; iso_env; grep -q -- "pasta -4 --config-net --no-map-gw -t \"127.0.0.1/\$port\" -u none -T none -U none" "$DIR/isolate-net"'
check "a desktop with only a loopback resolver: DNS, and nothing else, is forwarded from a link-local address" \
  bash -c 'source ./vm-browser.sh; iso_env; grep -q "fwd=169.254.1.1; dns=\$fwd" "$DIR/isolate-net" && grep -q -- "fargs=(--dns-forward \"\$3\")" "$DIR/isolate-net" && r=$("$DIR/isolate-net" rules 169.254.1.1 "") && before "$r" "ip daddr 169.254.1.1 meta l4proto { tcp, udp } th dport 53 accept" "169.254.0.0/16" && [ "$(grep -c 169.254.1.1 <<< "$r")" = 1 ]'
check "the helper refuses a port file that is not a port" \
  bash -c 'source ./vm-browser.sh; iso_env; echo "22 -t 80" > "$DIR/port"; ! "$DIR/isolate-net" inside 192.168.1.1 2>/dev/null'
check "the allowed ports reach the guard inside the VM too" \
  bash -c 'source ./vm-browser.sh; iso_env 22 5353; LAN=0; out=$(vmsh() { printf "ARGS %s|%s|%s\n" "$1" "$3" "$4"; cat; }; setup_netguard 2>/dev/null); grep -qx "ARGS 0|22|5353" <<< "$out" && grep -q "tcp dport { \$ALLOW_TCP } accept" <<< "$out"'
check "the launcher starts the helper before the VM and stops it after" \
  bash -c 'l=$(sed -n "/^LAUNCHER\$/q; /<<.LAUNCHER.\$/,\$p" vm-browser.sh); before "$l" "|| net_up" "virsh start" && grep -q "net_down; fresh" <<< "$l"'
check "every start of the VM by the script brings the helper up first" \
  bash -c 'n=$(grep -c "virsh \(start\|create\) \"\$NAME\"\|virsh create \"\$DIR" vm-browser.sh); u=$(grep -B1 "virsh \(start\|create\) \"\$NAME\"\|virsh create \"\$DIR" vm-browser.sh | grep -c net_up); [ "$n" -ge 5 ] && [ "$n" = "$u" ]'
check "a VM that is not isolated has no settings to read, and that is not an error" \
  bash -c 'source ./vm-browser.sh; DIR=$T/none; m=$(conf_get MAC); [ -z "$m" ]'
