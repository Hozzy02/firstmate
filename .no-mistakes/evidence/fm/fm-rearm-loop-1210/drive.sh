#!/bin/bash
# Usage: drive.sh <firstmate-tree> <repeat-iterations> <scenario...>
# Drives the real bin/fm-watch-arm.sh in disposable marked lab homes with default timings.
SRC=$1; N=$2; shift 2
unset NO_MISTAKES_GATE FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE FM_GATE_REFUSE_BYPASS FM_POLL FM_SIGNAL_GRACE
set -m
newlab() { LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-lab.XXXXXX"); LAB=$(cd "$LAB" && pwd -P); "$SRC/bin/fm-lab-home.sh" create "$LAB" >/dev/null; export FM_HOME=$LAB; ST=$LAB/state; n=0; }
droplab() { pkill -KILL -f "$LAB" 2>/dev/null; w=$(cat $ST/.watch.lock/pid 2>/dev/null); [ -z "$w" ] || kill -KILL $w 2>/dev/null; rm -rf "$LAB"; }
absorbs() { local c; c=$(grep -c 'absorbed rearm-resurface' $ST/.watch-triage.log 2>/dev/null); echo ${c:-0}; }
# arm and wait until the watcher is confirmed and has settled its recovery decision
arm() {
  n=$((n+1)); OUT=$LAB/arm$n.out; before=$(absorbs)
  "$SRC/bin/fm-watch-arm.sh" "$@" > $OUT 2>&1 & ARM=$!
  for i in $(seq 100); do grep -q '^watcher: started' $OUT && break; kill -0 $ARM 2>/dev/null || break; sleep 0.1; done
  WPID=$(sed -n 's/^watcher: started pid=\([0-9]*\).*/\1/p' $OUT)
}
verdict() { # what the arm just started did about recovery
  for i in $(seq 80); do
    grep -q 'check: rearm-resurface' $OUT && { RESULT=WOKE; return; }
    [ $(absorbs) -gt $before ] && { RESULT=absorbed; return; }
    kill -0 $ARM 2>/dev/null || break; sleep 0.1
  done
  grep -q 'check: rearm-resurface' $OUT && RESULT=WOKE || RESULT="other: $(tr '\n' ' ' < $OUT)"
}
ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time*1000'; }
gone() { for i in $(seq ${2:-100}); do kill -0 $1 2>/dev/null || return 0; sleep 0.1; done; return 1; }
lockstate() { local p; p=$(cat $ST/.watch.lock/pid 2>/dev/null); [ -z "$p" ] && echo released || echo "held-by-$p"; }
clean() { [ -s $ST/.watcher-clean-close ] && echo yes || echo no; }
idle() { for i in $(seq 100); do pgrep -P $WPID -fx 'sleep 15' >/dev/null && return; sleep 0.1; done; echo "  (watcher never reached its 15s poll sleep)"; }

repeated() { # end-of-turn stop repeated: process-group TERM, HUP, TERM at random spacing
  newlab; woke=0; held=0; other=0
  arm; verdict
  for k in $(seq $N); do
    sleep 0.$((RANDOM%9))
    kill -TERM -- -$ARM 2>/dev/null
    for s in HUP TERM TERM HUP TERM; do sleep 0.0$((RANDOM%9)); kill -$s -- -$ARM 2>/dev/null; kill -$s $WPID 2>/dev/null; done
    gone $WPID; gone $ARM
    [ "$(lockstate)" = released ] || held=$((held+1))
    arm; verdict
    case $RESULT in WOKE) woke=$((woke+1)); sed 's/^/    /' $OUT | head -4; "$SRC/bin/fm-wake-drain.sh" >/dev/null 2>&1; droplab; newlab; arm; verdict;; absorbed) ;; *) other=$((other+1)); echo "  iter $k $RESULT"; droplab; newlab; arm; verdict;; esac
  done
  echo "repeated-stop: iterations=$N empty-rearm-wakes=$woke lock-left-behind=$held other=$other"
  droplab
}
single() { # one TERM / HUP / INT while idling in the default 15s poll
  for sig in TERM HUP INT; do
    newlab; arm; verdict; idle; t=$(ms); kill -$sig $WPID; gone $WPID 250; d=$(( $(ms)-t ))
    gone $ARM; l=$(lockstate); c=$(clean); arm; verdict
    echo "single $sig mid-poll: exit_ms=$d lock=$l clean_close=$c next_arm=$RESULT"; droplab
  done
}
stopcmd() {
  newlab; arm; verdict; idle; t=$(ms); o=$("$SRC/bin/fm-watch-arm.sh" --stop 2>&1); rc=$?; d=$(( $(ms)-t ))
  gone $ARM 250; l=$(lockstate); arm; verdict
  echo "--stop: rc=$rc ms=$d output='$o' lock=$l next_arm=$RESULT"; droplab
  newlab; arm; verdict; idle; old=$WPID; oldarm=$ARM; t=$(ms); arm --restart; d=$(( $(ms)-t )); verdict
  echo "--restart: ms=$d old_watcher_alive=$(kill -0 $old 2>/dev/null && echo yes || echo no) new_pid=${WPID:-none} next_arm=$RESULT"; sed 's/^/    /' $OUT; droplab
}
grace() { # stop during the 30s signal-grace linger
  newlab; arm; verdict; echo 'working: implementing' > $ST/t.status
  for i in $(seq 250); do pgrep -P $WPID -fx 'sleep 30' >/dev/null && break; sleep 0.1; done
  pgrep -P $WPID -fx 'sleep 30' >/dev/null || echo "  (never reached grace sleep)"
  t=$(ms); kill -TERM $WPID; gone $WPID 400; d=$(( $(ms)-t )); gone $ARM
  echo "stop during signal grace: exit_ms=$d lock=$(lockstate) clean_close=$(clean) orphan_sleep=$(pgrep -fx 'sleep 30' >/dev/null && echo maybe || echo none)"; droplab
}
surface() { # real reasons to wake must still wake
  newlab; arm; verdict; idle; kill -TERM $WPID; gone $ARM
  echo 'needs-decision: which export format?' > $ST/demo.status; arm; verdict
  echo "open decision during downtime: next_arm=$RESULT"; sed 's/^/    /' $OUT; droplab
  newlab; arm; verdict; echo 'blocked: needs a hand' > $ST/q.status; gone $ARM 600; sed 's/^/    first: /' $OUT; arm; verdict
  echo "undrained queued wake: next_arm=$RESULT"; droplab
  newlab; arm; verdict; idle; kill -KILL $WPID; gone $ARM; arm; verdict
  echo "SIGKILLed watcher: next_arm=$RESULT"; droplab
}
echo "tree=$SRC $(git -C "$SRC" rev-parse --short HEAD 2>/dev/null)"
for s in "$@"; do $s; done
