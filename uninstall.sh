#!/bin/zsh
# Stops and removes the `kvm wake` LaunchAgent and the kvm binary. Logs are kept unless --logs.
set -uo pipefail
DOMAIN="gui/$UID"
for label in local.kvm local.kvm-wake; do
  launchctl bootout "$DOMAIN/$label" 2>/dev/null && print "stopped $label"
  rm -f "$HOME/Library/LaunchAgents/$label.plist"
done
rm -f "$HOME/.local/bin/kvm" "$HOME/.local/bin/kvm-wake"
print "removed kvm"
if [[ "${1:-}" == "--logs" ]]; then
  rm -rf "$HOME/Library/Logs/kvm" && print "removed ~/Library/Logs/kvm"
else
  print "logs kept in ~/Library/Logs/kvm (./uninstall.sh --logs removes them)"
fi
