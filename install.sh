#!/bin/zsh
# Builds kvm, installs it to ~/.local/bin/kvm, and (re)starts the `kvm wake` LaunchAgent.
# Safe to re-run: it replaces the binary and agent in place.
#   KVM_WAKE_IDS="2109:0822,..." ./install.sh   bakes a custom wake-device list into the agent
set -euo pipefail
cd "${0:A:h}"

BIN="$HOME/.local/bin/kvm"
LABEL="local.kvm"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
LOGDIR="$HOME/Library/Logs/kvm"
DOMAIN="gui/$UID"

./build.sh
mkdir -p "${BIN:h}" "${PLIST:h}" "$LOGDIR"
install -m 755 build/kvm "$BIN.new" && mv -f "$BIN.new" "$BIN"   # atomic swap under a running agent
print "installed $BIN"

# Older single-purpose version of this tool.
if launchctl print "$DOMAIN/local.kvm-wake" >/dev/null 2>&1; then
  launchctl bootout "$DOMAIN/local.kvm-wake" || true
  print "removed legacy agent local.kvm-wake"
fi
rm -f "$HOME/Library/LaunchAgents/local.kvm-wake.plist" "$HOME/.local/bin/kvm-wake"

env_xml=""
if [[ -n "${KVM_WAKE_IDS:-}" ]]; then
  [[ "$KVM_WAKE_IDS" =~ '^[0-9A-Fa-f]{1,4}:[0-9A-Fa-f]{1,4}(,[0-9A-Fa-f]{1,4}:[0-9A-Fa-f]{1,4})*$' ]] \
    || { print "KVM_WAKE_IDS must look like 2109:0822,2109:2822" >&2; exit 64; }
  env_xml="  <key>EnvironmentVariables</key><dict><key>KVM_WAKE_IDS</key><string>$KVM_WAKE_IDS</string></dict>"
fi
[[ "$HOME" != *[\<\>\&]* ]] || { print "HOME contains XML metacharacters; edit the plist by hand" >&2; exit 1; }
cat >| "$PLIST.new" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$BIN</string><string>wake</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$LOGDIR/wake.log</string>
  <key>StandardErrorPath</key><string>$LOGDIR/wake.log</string>
$env_xml
</dict></plist>
PL
plutil -lint -s "$PLIST.new" && mv -f "$PLIST.new" "$PLIST"

# Restart the agent so it runs the new binary. Only log lines written after this count.
LOG="$LOGDIR/wake.log"
before=$( [[ -f "$LOG" ]] && wc -l < "$LOG" || print 0 )
newlog() { local n=$(wc -l < "$LOG" 2>/dev/null || print 0); (( n < before )) && cat "$LOG" || tail -n +$((before + 1)) "$LOG"; }
ready() { local out; out=$(newlog); [[ "$out" == *"READY pm,usb"* ]]; }
if launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1; then
  launchctl bootout "$DOMAIN/$LABEL" || true
  for i in {1..50}; do launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1 || break; sleep 0.1; done
  launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1 && { print "old agent didn't stop; try again" >&2; exit 1; }
fi
launchctl bootstrap "$DOMAIN" "$PLIST"

for i in {1..30}; do ready && break; sleep 0.1; done
state=$(launchctl print "$DOMAIN/$LABEL" 2>/dev/null)
if [[ "$state" == *"state = running"* ]] && ready; then
  print "agent $LABEL running: $(newlog | grep READY)"
else
  print "agent $LABEL did not report READY; check $LOG and: launchctl print $DOMAIN/$LABEL" >&2
  exit 1
fi
