#!/bin/zsh
# Real-hardware test of the installed `kvm wake` agent. Run it on a lid-closed Mac that is the
# KVM's active input. Each trial switches away with `kvm switch toggle`; you switch back with the
# KVM's remote or button (the keyboard follows the KVM) and don't touch anything.
# A passive `kvm record` runs alongside for diagnostics. Results: ~/Library/Logs/kvm/wake-test-<time>/
#
#   scripts/wake-test.sh            two trials: a quick switch-back (~15 s) and a long one (3+ min)
set -u
export PATH="$HOME/.local/bin:$PATH"
LOGS="$HOME/Library/Logs/kvm"
DIR="$LOGS/wake-test-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$DIR"
NOTES="$DIR/notes.txt"
REC_PID=""

note() { print "$(date '+%Y-%m-%dT%H:%M:%S%z') $*" >> "$NOTES"; }
ask()  { local a; read "a?$1 "; note "Q: $1 A: $a"; REPLY="$a"; }
cleanup() { [[ -n "$REC_PID" ]] && kill -INT "$REC_PID" 2>/dev/null && wait "$REC_PID" 2>/dev/null; REC_PID=""; }
trap 'cleanup; print "\nInterrupted. Partial results in $DIR"; exit 130' INT TERM

command -v kvm >/dev/null || { print "kvm not installed: run ./install.sh"; exit 1; }
launchctl print "gui/$UID/local.kvm" 2>/dev/null | grep -q 'state = running' \
  || { print "agent local.kvm isn't running: run ./install.sh"; exit 1; }
kvm status | tee -a "$NOTES"; (( pipestatus[1] == 0 )) || { print "This Mac isn't the KVM's active input."; exit 1; }

wake_before=$(wc -l < "$LOGS/wake.log")
pm_before=$(pmset -g log | wc -l)
kvm record > "$DIR/record.stdout" 2>&1 &
REC_PID=$!
for i in {1..20}; do grep -q READY "$DIR/record.stdout" && break; sleep 0.5; done
grep -m1 'READY pm,.*usb' "$DIR/record.stdout" || { print "recorder didn't start:"; cat "$DIR/record.stdout"; cleanup; exit 1; }

trial() {  # $1 name, $2 instruction for the away period
  print "\n== Trial: $1"
  read "?Press Enter to switch away (kvm switch toggle). "
  note "trial $1: switching away"
  kvm switch toggle 2>&1 | tee -a "$NOTES"; note "switch exit=$pipestatus[1]"
  print "$2 Then switch back with the REMOTE and don't touch anything for 30 s."
  ask "Back here: did the screen come on by itself? (y/n, about how many seconds)"
}
trial quick "Wait about 15 s (before the Mac fully sleeps)."
trial long  "Wait at least 3 minutes (phone timer), so the Mac really sleeps."

cleanup
cp "$(ls -t "$LOGS"/record-*.log | head -1)" "$DIR/record.log" 2>/dev/null
tail -n +$((wake_before + 1)) "$LOGS/wake.log" > "$DIR/wake.log"
pmset -g log | tail -n +$((pm_before + 1)) > "$DIR/pmset-log.txt"
print "\nAgent actions during the test:"; grep ACT "$DIR/wake.log" || print "  (none)"
print "\nDone. Results in $DIR"
