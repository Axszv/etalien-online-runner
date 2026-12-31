#!/usr/bin/env bash
# ETAlien rewarded-ad runner: watches the mobile reward ladder and the
# My Games PC acceleration ladder inside Redroid, verifying every reward
# through the server protocol instead of trusting UI text. A single run is
# expected to finish every unclaimed reward of the day: failures cool down
# and retry, and the PC ladder is followed across its staged unlock chain.
#
# Env:
#   ETALIEN_MOBILE_ADS  max mobile ads to watch (0 = skip mobile)
#   ETALIEN_PC_ADS      max PC ads to watch (0 = navigate and report only)
#   ETALIEN_TOTAL_BUDGET  soft wall-clock budget in seconds (default 4500)
# Exit codes:
#   0 all planned rewards verified; 1 rounds exhausted with rewards left;
#   2 ADB preflight failed; 3 PC reward page unreachable; 6 protocol/token error
set -euo pipefail
set -euo pipefail

apk="${1:?APK path is required}"
out="${2:-diagnostics}"
package_name="com.etalien.booster"
splash_activity="$package_name/com.etalien.booster.ui.SplashActivity"
mobile_activity="$package_name/com.etalien.booster.ui.MobleADTaskListAndProductActivity"
container="redroid"
mobile_ads="${ETALIEN_MOBILE_ADS:-0}"
pc_ads="${ETALIEN_PC_ADS:-0}"
total_budget="${ETALIEN_TOTAL_BUDGET:-4500}"
# How long a rewarded ad is left playing before the close attempt. The
# default 75s covers the longer 3.20.12 ads; the early-close experiment
# overrides it to test whether a partial view still earns the reward.
ad_wait="${ETALIEN_AD_WAIT:-75}"
deadline=$((SECONDS + total_budget))
# The mobile ladder and the PC ladder share one wall-clock budget. A bad ad
# day can make the mobile phase burn most of it (run 34813029551: 2h13m for
# 7 mobile ads, then 0 minutes left for PC), starving the PC ladder entirely.
# Cap the mobile phase so the PC ladder always gets a floor; when mobile
# finishes early the PC phase still inherits every remaining second.
mobile_budget="${ETALIEN_MOBILE_BUDGET:-$(( total_budget * 45 / 100 ))}"
mobile_deadline=$(( SECONDS + mobile_budget ))
(( mobile_deadline < deadline )) || mobile_deadline=$deadline
mkdir -p "$out"
: > "$out/probe-status.txt"

adb_run() {
  timeout --foreground --kill-after=10s 90s adb "$@"
}

adb_quick() {
  timeout --foreground --kill-after=2s 5s adb "$@"
}

# Every diagnostic channel may carry the session token or device id; run all
# captured output through this before it lands in public artifacts or logs.
redact_stream() {
  node -e '
    let data = "";
    process.stdin.on("data", (chunk) => { data += chunk; });
    process.stdin.on("end", () => {
      for (const secret of [process.env.ETALIEN_TOKEN, process.env.ETALIEN_DVC]) {
        if (secret) data = data.split(secret).join("[REDACTED]");
      }
      process.stdout.write(data);
    });
  '
}

collect_diagnostics() {
  local tag="${1:-final}"
  adb_quick shell dumpsys activity activities 2>/dev/null \
    | redact_stream > "$out/activities-$tag.txt" || true
  adb_quick logcat -d -v threadtime -t 5000 2>/dev/null \
    | redact_stream > "$out/logcat-$tag.txt" || true
  # The app's own file logger (ETLogUtil) records the reward callback verdict
  # (onRewardArrived isRewardValid/transId, backup result) that never reaches
  # logcat. Opt-in because it can be large.
  if [[ "${ETALIEN_COLLECT_APP_LOGS:-0}" == "1" ]]; then
    docker exec "$container" sh -c 'for f in /data/user/0/com.etalien.booster/files/logs/*; do echo "== $f"; cat "$f"; done' 2>/dev/null \
      | redact_stream > "$out/app-logs-$tag.txt" || true
  fi
  # Ad-SDK verdict lines go to stdout as well so failure causes survive
  # artifact expiry and stay visible in the run log itself.
  grep -aiE '80100|102006|no.?bid|no_?fill|RewardVideo|KsReward|onAdError|onRewardVerify|reward.*fail' \
    "$out/logcat-$tag.txt" 2>/dev/null \
    | tail -n 60 | tee "$out/ad-sdk-signatures-$tag.txt" || true
  prune_diagnostics
}

# A 5-hour run can fail 30+ rounds; each set is ~1MB of logcat. Keep only the
# most recent sets so the account's 0.5GB Actions storage quota survives the
# month, while the newest failures stay forensically intact.
prune_diagnostics() {
  local keep=5
  local -a tags=()
  mapfile -t tags < <(ls -1t "$out"/logcat-*.txt 2>/dev/null \
    | sed -E 's#.*/logcat-(.+)\.txt#\1#' | tail -n +$((keep + 1)))
  local t
  for t in "${tags[@]}"; do
    rm -f "$out/logcat-$t.txt" "$out/activities-$t.txt" \
          "$out/ad-sdk-signatures-$t.txt"
    # Screenshots are named by round number; drop the ones from a pruned set.
    if [[ "$t" == *-*-* ]]; then
      rm -f "$out"/screen-*-"${t##*-}".png 2>/dev/null || true
    fi
  done
}

on_exit() {
  collect_diagnostics "exit$?" || true
}
trap on_exit EXIT

time_left() {
  (( SECONDS < deadline ))
}

mobile_time_left() {
  (( SECONDS < mobile_deadline ))
}

pc_time_left() {
  (( SECONDS < pc_deadline ))
}

protocol_snapshot() {
  node src/cli.mjs inspect > "$1" 2> "$out/inspect-error.txt"
}

protocol_value() {
  node -e 'const d=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const v=d[process.argv[2]]; console.log(v===undefined?"":v);' "$1" "$2"
}

# Protocol-side PC ladder progress: faster and more reliable than parsing
# uiautomator dumps for the per-stage x/9 counters.
pc_watch_snapshot() {
  node scripts/pc-watch.mjs > "$1" 2> "$out/pc-watch-error.txt"
}

pc_watch_value() {
  node -e 'const d=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")); const v=d[process.argv[2]]; console.log(v===undefined?"":v);' "$1" "$2"
}

ad_is_open() {
  local dump
  dump="$(adb_quick shell dumpsys activity activities 2>/dev/null || true)"
  local resumed
  resumed="$(grep -E 'topResumedActivity=|mResumedActivity:|ResumedActivity:' <<<"$dump" | tail -n 1)"
  if [[ -z "$resumed" ]]; then
    return 1
  fi
  # Treat any resumed activity outside the app's own known pages as a
  # rewarded-ad overlay. Enumerating SDK class names (KsReward...,
  # com.qq.e.ads.PortraitADActivity, pangle's TTRewardVideoActivity) cannot
  # stay exhaustive and missed GDT, which left the end card on screen for
  # every later round.
  if grep -Eqi 'SplashActivity|MainActivity|MobleADTaskListAndProductActivity|launcher3| ResolverActivity' <<<"$resumed"; then
    return 1
  fi
  return 0
}

# A rewarded request that comes back empty logs onRewardVideoAdFailedToLoad:80100
# within ~12s. The SDK has already answered at that point, so sitting out the
# rest of the 180s window cannot change the outcome - it only costs ~3 minutes
# per attempt, which is what turned a 10%-fill day into 60 rounds in 5.5 hours
# (12-03, 12-04) and left the 18-ad chain stranded at 1/9. The next round is a
# faster and equally valid retry, so report the miss and let the caller move on.
#
# Counting rather than clearing the buffer: `logcat -c` silently fails on some
# builds, and a stale line would then mark every round as empty. Comparing the
# count before and after the tap only needs the tail of the buffer to work.
# Filter by tag instead of `-t 200`: the app's ad SDKs log hundreds of lines
# per request, so the 80100 line was often pushed out of the 200-line tail
# before the 2s poll saw it. That turned empty bids into "rewarded ad did not
# open" rounds that sat out the full 180s window (26 of them in one 12-29 run,
# ~78 minutes wasted). Return the newest matching line instead of a count so
# the check still works after the ring buffer starts evicting old lines:
# any new empty bid changes the tail line, and no new bid leaves it alone.
ad_no_fill_last() {
  adb_quick logcat -d -v threadtime -s OctopusRewardLoader:V 2>/dev/null \
    | grep -E 'onRewardVideoAdFailedToLoad:(80100|80003)' | tail -n 1 || true
}

capture_ui() {
  local name="$1"
  local with_png="${2:-}"
  local attempt
  rm -f "$out/$name.xml"
  for attempt in 1 2 3; do
    adb_run shell rm -f "/sdcard/$name.xml" >/dev/null 2>&1 || true
    adb_run shell uiautomator dump "/sdcard/$name.xml" \
        >> "$out/uiautomator-$name.txt" 2>&1 || true
    adb_run pull "/sdcard/$name.xml" "$out/$name.xml" >/dev/null 2>&1 || true
    [[ -s "$out/$name.xml" ]] && break
    sleep 2
  done
  # PNGs are for human eyes only and 1MB each; account Actions storage is a
  # hard 0.5GB/month quota, so only the few key screens opt in.
  if [[ -n "$with_png" ]]; then
    adb_run exec-out screencap -p > "$out/$name.png" || true
  fi
}

capture_screen() {
  adb_run exec-out screencap -p > "$out/$1.png" || true
}

# Close a rewarded-ad overlay and confirm it is actually gone. Blind taps have
# hit the end-card landing link instead of the close control, so prefer
# KEYCODE_BACK (Kuaishou's end card consumes it) and only tap the top-right
# close corner when the overlay is still up afterward.
dismiss_reward_ad() {
  local attempt
  for attempt in 1 2 3; do
    adb_run shell input keyevent 4 || true
    sleep 4
    ad_is_open || return 0
    adb_run shell input tap 985 88 || true
    sleep 4
    ad_is_open || return 0
  done
  return 1
}

close_reward_ad() {
  local mode="$1"
  if dismiss_reward_ad; then
    return 0
  fi
  hard_close_ad "$mode"
}

# Last-resort recovery when BACK/close taps cannot dismiss the overlay. An ad
# page left resumed blocks every later round's taps (they land inside the ad)
# and wedges screencap/uiautomator for minutes, so force-stop and re-enter
# the page instead of treating a stuck ad as irrecoverable.
hard_close_ad() {
  local mode="$1"
  echo "hard_close_ad invoked ($mode)" | tee -a "$out/probe-status.txt"
  adb_run shell am force-stop "$package_name" || true
  sleep 5
  if [[ "$mode" == "mobile" ]]; then
    enter_mobile_page "hard-close-mobile.txt"
    sleep 20
  else
    return_to_pc_page
  fi
  ad_is_open || return 0
  echo "hard_close_ad failed to clear the overlay" | tee -a "$out/probe-status.txt"
  return 1
}

resource_center() {
  local xml="$1"
  local id="$2"
  node - "$xml" "$package_name:id/$id" <<'NODE'
const fs = require("fs");
const [file, id] = process.argv.slice(2);
const source = fs.readFileSync(file, "utf8");
const tag = source.match(/<node\b[^>]*>/g)?.find((item) =>
  item.includes(`resource-id="${id}"`));
const bounds = tag?.match(/bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"/);
if (!bounds) process.exit(1);
console.log(`${Math.floor((+bounds[1] + +bounds[3]) / 2)} ${Math.floor((+bounds[2] + +bounds[4]) / 2)}`);
NODE
}

tap_resource() {
  local id="$1"
  local name="find-$id"
  local coordinates
  capture_ui "$name"
  coordinates="$(resource_center "$out/$name.xml" "$id")" || return 1
  adb_run shell input tap $coordinates
}

# The mobile reward page runs looping animations, so uiautomator dump often
# fails there with "could not get idle state" once the page has warmed up
# (12-31: the first dump worked, every dump after the first ad failed). A tap
# must therefore not depend on a fresh dump every round: resolve the button
# once, cache its centre in mobile_button_coords, and reuse it across rounds
# and passes. Refresh it whenever a dump does succeed.
mobile_button_coords=""
refresh_mobile_button_coords() {
  local xml="$1"
  local coords
  [[ -s "$xml" ]] || return 1
  if coords="$(resource_center "$xml" UIADSubmit 2>/dev/null)" \
      || coords="$(resource_center "$xml" UIADSubmitText 2>/dev/null)"; then
    mobile_button_coords="$coords"
    return 0
  fi
  return 1
}

# Tap a node by its visible label. System dialogs use android:id/button1 and
# android:id/button2, whose positive/negative roles are not stable across
# Android builds, so match the text instead of the id.
tap_text() {
  local xml="$1"
  local label="$2"
  local coordinates
  coordinates="$(node - "$xml" "$label" <<'NODE'
const fs = require("fs");
const [file, label] = process.argv.slice(2);
const source = fs.readFileSync(file, "utf8");
const tag = (source.match(/<node\b[^>]*>/g) || [])
  .find((item) => item.includes(`text="${label}"`));
const bounds = tag?.match(/bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"/);
if (!bounds) process.exit(1);
console.log(`${Math.floor((+bounds[1] + +bounds[3]) / 2)} ${Math.floor((+bounds[2] + +bounds[4]) / 2)}`);
NODE
)" || return 1
  adb_run shell input tap $coordinates
}

pc_progress() {
  local xml="$1"
  node - "$xml" "$package_name:id/UIStateTitle" <<'NODE'
const fs = require("fs");
const [file, id] = process.argv.slice(2);
const source = fs.readFileSync(file, "utf8");
// The PC ladder is a chain of stages on one page. Each stage shows a
// UIStateTitle: "已完成" (done), "N / M" (active), "待解锁" (locked). Report
// the active stage, or when everything is done report the last stage as
// completed so the caller can distinguish finished from unstarted.
const texts = (source.match(/<node\b[^>]*>/g) || [])
  .filter((item) => item.includes(`resource-id="${id}"`))
  .map((item) => item.match(/text="([^"]*)"/)?.[1] || "");
const active = texts
  .map((text) => text.match(/(\d+)\s*\/\s*(\d+)/))
  .find(Boolean);
if (active) {
  console.log(`${active[1]} ${active[2]}`);
  process.exit(0);
}
if (texts.includes("已完成")) {
  console.log("done done");
  process.exit(0);
}
process.exit(1);
NODE
}

pc_ad_ready() {
  local xml="$1"
  node - "$xml" "$package_name:id/UIADSubmitText" <<'NODE'
const fs = require("fs");
const [file, id] = process.argv.slice(2);
const source = fs.readFileSync(file, "utf8");
const tag = source.match(/<node\b[^>]*>/g)?.find((item) =>
  item.includes(`resource-id="${id}"`));
const text = tag?.match(/text="([^"]*)"/)?.[1] || "";
const ready = text.includes("看广告")
  && !text.includes("加载")
  && !text.includes("稍等");
if (!ready) process.exit(1);
console.log(text);
NODE
}

# Cooldown between attempts after a failure: the ad SDK's fill is time-based
# (an immediate re-tap usually gets the same no-fill), while waiting a few
# minutes has repeatedly recovered on the next try.
fail_cooldown() {
  local seconds="$1"
  echo "cooling down ${seconds}s before retry" | tee -a "$out/probe-status.txt"
  sleep "$seconds"
}

enter_mobile_page() {
  local logname="$1"
  if ! docker exec "$container" /system/bin/am start -W -n "$mobile_activity" \
      > "$out/$logname" 2>&1; then
    adb_run shell monkey -p "$package_name" -c android.intent.category.LAUNCHER 1 \
      >> "$out/$logname" 2>&1 || true
    sleep 15
    adb_run shell input tap 900 2150 || true
    sleep 5
    adb_run shell input tap 330 430 || true
  fi
}

# Startup dialogs share resource ids with real page controls, so each is
# identified by its neighbors before tapping: a forced-update dialog pairs
# UISubmit=立即更新 with UIVersion; a bare UISubmit (我知道了) is a notice
# whose only safe action is itself; the installer security dialog is
# identified by its package and cancelled; UIConfirm is the privacy prompt.
#
# v3.17.10 dropped UIClose from the update dialog, leaving 立即更新 as the
# only clickable node. Tapping it opened PackageInstaller, whose "unknown
# sources" prompt then covered the PC card for the whole run — that is what
# killed runs 40068184262 and 40168145061. Never tap UISubmit while
# UIVersion is on screen.
dismiss_startup_dialogs() {
  for attempt in 1 2 3 4; do
    capture_ui screen-pc-entry
    if grep -q 'id/UIVersion' "$out/screen-pc-entry.xml" 2>/dev/null; then
      if grep -q 'id/UIClose' "$out/screen-pc-entry.xml" 2>/dev/null; then
        tap_resource UIClose || true
        sleep 3
        continue
      fi
      echo "forced update dialog has no close button; backing out" \
        | tee -a "$out/probe-status.txt"
      adb_run shell input keyevent 4 || true
      sleep 2
      continue
    fi
    if grep -q 'package="com.android.packageinstaller"' \
        "$out/screen-pc-entry.xml" 2>/dev/null; then
      # Cancel the "isn't allowed to install unknown apps" prompt: its
      # positive button opens Settings and strands the run there.
      tap_text "$out/screen-pc-entry.xml" CANCEL \
        || adb_run shell input tap 235 1460 || true
      sleep 3
      continue
    fi
    if grep -q 'id/UIClose' "$out/screen-pc-entry.xml" 2>/dev/null; then
      tap_resource UIClose || true
      sleep 3
      continue
    fi
    if grep -q 'id/UIConfirm' "$out/screen-pc-entry.xml" 2>/dev/null; then
      tap_resource UIConfirm || true
      sleep 5
      continue
    fi
    if grep -q 'id/UISubmit' "$out/screen-pc-entry.xml" 2>/dev/null; then
      tap_resource UISubmit || true
      sleep 3
      continue
    fi
    break
  done
}

# Bring the app back to the main page and switch to the PC acceleration card.
# The tab tap can be swallowed while the game list is still loading (run
# 34678547786 stuck 24 polls on the mobile skeleton), so verify the duration
# card actually appears and retry the switch until it does.
return_to_pc_page() {
  adb_run shell am force-stop "$package_name" || true
  adb_run shell am start -W -n "$splash_activity" > "$out/pc-launch.txt" 2>&1 || true
  sleep 20
  capture_ui screen-pc-entry
  dismiss_startup_dialogs
  local attempt
  for attempt in 1 2 3 4 5 6; do
    if grep -q 'id/UIPCDurationCard' "$out/screen-pc-entry.xml" 2>/dev/null; then
      return 0
    fi
    if ! tap_resource UISwitch; then
      adb_run shell input tap 540 2070 || true
      sleep 5
      tap_resource UISwitch || true
    fi
    sleep 10
    capture_ui screen-pc-entry
  done
  return 0
}

# --- ADB preflight with retry: a freshly booted container may not expose the
# --- ADB transport immediately.
adb_run connect 127.0.0.1:5555 | tee "$out/adb-connect.txt"
preflight_ok="false"
for attempt in $(seq 1 12); do
  if adb_quick -s 127.0.0.1:5555 shell getprop sys.boot_completed 2>/dev/null \
      | tr -d '\r' | grep -q '^1$'; then
    preflight_ok="true"
    break
  fi
  sleep 5
  adb_run connect 127.0.0.1:5555 >> "$out/adb-connect.txt" 2>&1 || true
done
if [[ "$preflight_ok" != "true" ]]; then
  echo "Redroid preflight passed, but Android is unavailable over ADB" >&2
  exit 2
fi

export ANDROID_SERIAL=127.0.0.1:5555
adb_run shell getprop > "$out/getprop.txt"
{
  echo "host_arch=$(uname -m)"
  echo "device_abi=$(adb_run shell getprop ro.product.cpu.abi | tr -d '\r')"
  echo "device_abilist=$(adb_run shell getprop ro.product.cpu.abilist | tr -d '\r')"
  echo "hardware=$(adb_run shell getprop ro.hardware | tr -d '\r')"
  echo "model=$(adb_run shell getprop ro.product.model | tr -d '\r')"
  echo "native_bridge=$(adb_run shell getprop ro.dalvik.vm.native.bridge | tr -d '\r')"
} | tee "$out/environment.txt"

adb_run install -r "$apk" | tee "$out/install.txt"
# Kill system animations: uiautomator dump refuses to return while a view is
# animating ("ERROR: could not get idle state"), and the reward pages run
# looping button/progress animations. With these at 0 the dumps stay reliable.
adb_run shell settings put global window_animation_scale 0 || true
adb_run shell settings put global transition_animation_scale 0 || true
adb_run shell settings put global animator_duration_scale 0 || true
adb_run logcat -c

capture_ui screen-initial
if grep -q 'id/UIClose' "$out/screen-initial.xml" 2>/dev/null; then
  tap_resource UIClose || true
  sleep 5
  capture_ui screen-initial
fi
if grep -q 'id/UIConfirm' "$out/screen-initial.xml" 2>/dev/null; then
  adb_run shell input tap 717 1484
  sleep 15
fi

node scripts/create-android-session-prefs.mjs /tmp/spUtils.xml
app_data="/data/user/0/$package_name"
uid="$(docker exec "$container" stat -c '%u' "$app_data" | tr -d '\r')"
adb_run shell am force-stop "$package_name"
adb_run push /tmp/spUtils.xml /data/local/tmp/spUtils.xml >/dev/null
docker exec "$container" mkdir -p "$app_data/shared_prefs"
# A root-owned shared_prefs directory leaves the app unable to create any pref
# file: ad SDKs (pangle logged ~1900 "Couldn't create directory" errors) lose
# their frequency and config persistence and the ad pipeline degrades.
docker exec "$container" chown "$uid:$uid" "$app_data/shared_prefs"
docker exec "$container" chmod 770 "$app_data/shared_prefs"
docker exec "$container" cp /data/local/tmp/spUtils.xml \
  "$app_data/shared_prefs/spUtils.xml"
docker exec "$container" chown "$uid:$uid" \
  "$app_data/shared_prefs/spUtils.xml"
docker exec "$container" chmod 660 "$app_data/shared_prefs/spUtils.xml"
docker exec "$container" /system/bin/restorecon -R \
  "$app_data/shared_prefs" >/dev/null 2>&1 || true

# --- Protocol phase 0: fail fast on an expired token before spending time
# --- on any UI work.
if ! protocol_snapshot "$out/activity-start.json"; then
  {
    echo "protocol_error=true"
    echo "hint=ETALIEN_TOKEN may be expired; re-login required (src/cli.mjs login-password)"
    cat "$out/inspect-error.txt" 2>/dev/null || true
  } | tee -a "$out/probe-status.txt"
  exit 6
fi
watch0="$(protocol_value "$out/activity-start.json" userWatchCnt)"; watch0="${watch0:-0}"
next0="$(protocol_value "$out/activity-start.json" nextVideoCnt)"; next0="${next0:-0}"
video0="$(protocol_value "$out/activity-start.json" videoCnt)"; video0="${video0:-0}"
echo "protocol_start watch=$watch0 next=$next0 video=$video0" | tee -a "$out/probe-status.txt"

# --- Phase 1: mobile reward ladder.
mobile_ok=0
mobile_planned=0
if (( mobile_ads > 0 )) && [[ "$next0" != "0" ]]; then
  remaining=$((video0 - watch0))
  if (( remaining < 0 )); then remaining=0; fi
  mobile_planned=$remaining
  if (( mobile_planned > mobile_ads )); then mobile_planned=$mobile_ads; fi
  echo "mobile_planned=$mobile_planned" | tee -a "$out/probe-status.txt"
fi

mobile_done="false"
# One run must claim everything, so there is no give-up threshold here:
# failed rounds cool down and retry until the ladder is done or the time
# budget runs out. Failures are usually the SDK's no-fill, which is
# time-based — an immediate re-tap repeats it, waiting does not.
#
# Callable twice: the first pass is capped at mobile_budget (45% of the run)
# so the PC ladder always gets a floor; when a bad ad day exhausts that slice
# with the ladder still open, the PC phase gives the leftover wall-clock back
# and a second pass resumes from the verified count. (12-21 catch-up: mobile
# stopped at 2/4 when its 63m slice ended, PC finished 9/9 in 62m, and the
# remaining 17m were thrown away because the phase never ran again.)
run_mobile_phase() {
  local suffix="${1:-}"
  local consecutive_fail=0 cooldown_stage=0 round=0 tag before next_now misses_before verified after poll
  local ad_opened no_fill attempt version wait_seconds misses_now
  adb_run shell svc power stayon true >/dev/null 2>&1 || true
  enter_mobile_page "start-mobile-activity${suffix}.txt"
  sleep 90
  capture_ui "screen-mobile-reward${suffix}"
  # Resolve the reward button once and cache it: the mobile page runs looping
  # animations, so later uiautomator dumps often fail with "could not get idle
  # state" (12-31: the first dump worked, every dump after the first ad failed,
  # and the legacy 540,746 fallback missed the 3.20.12 button at 540,809 for
  # 50 rounds). 3.20.10 moved UIADSubmit from y=688..804 to y=751..867.
  if refresh_mobile_button_coords "$out/screen-mobile-reward${suffix}.xml"; then
    echo "mobile_ad_button=$mobile_button_coords" | tee -a "$out/probe-status.txt"
  elif [[ -n "$mobile_button_coords" ]]; then
    echo "mobile_ad_button=$mobile_button_coords (cached)" | tee -a "$out/probe-status.txt"
  else
    for attempt in 1 2 3; do
      sleep 15
      capture_ui "screen-mobile-reward${suffix}-retry$attempt"
      if refresh_mobile_button_coords "$out/screen-mobile-reward${suffix}-retry$attempt.xml"; then
        echo "mobile_ad_button=$mobile_button_coords (retry $attempt)" | tee -a "$out/probe-status.txt"
        break
      fi
    done
  fi
  if [[ -z "$mobile_button_coords" ]]; then
    version="$(adb_run shell dumpsys package "$package_name" 2>/dev/null \
      | grep -m1 versionName | cut -d= -f2 | tr -d '\r')"
    case "$version" in
      3.20.*) mobile_button_coords="540 809" ;;
      *) mobile_button_coords="540 746" ;;
    esac
    echo "::warning::no UI dump for the mobile reward button; using $version layout fallback ($mobile_button_coords)" | tee -a "$out/probe-status.txt"
  fi

  while (( mobile_ok < mobile_planned )); do
    round=$((round + 1))
    tag="${round}${suffix}"
    if ! mobile_time_left; then
      echo "mobile budget exhausted before mobile round $round (claimed $mobile_ok/$mobile_planned)" | tee -a "$out/probe-status.txt"
      break
    fi
    if (( consecutive_fail >= 3 )); then
      # Same graduated backoff as the PC loop. A flat 300s pause after every
      # three empty bids turned a 25-round mobile phase into 2.5 hours.
      cooldown_stage=$((cooldown_stage + 1))
      wait_seconds=$(( 30 + cooldown_stage * 30 ))
      if (( wait_seconds > 120 )); then wait_seconds=120; fi
      fail_cooldown "$wait_seconds"
      consecutive_fail=1
      if ! mobile_time_left; then break; fi
    fi
    if ! protocol_snapshot "$out/activity-before-$tag.json"; then
      echo "mobile_round=$round protocol poll failed" | tee -a "$out/probe-status.txt"
      sleep 10
      continue
    fi
    before="$(protocol_value "$out/activity-before-$tag.json" userWatchCnt)"; before="${before:-$watch0}"
    next_now="$(protocol_value "$out/activity-before-$tag.json" nextVideoCnt)"; next_now="${next_now:-1}"
    if [[ "$next_now" == "0" ]]; then
      mobile_done="true"
      echo "mobile ladder complete at round $round" | tee -a "$out/probe-status.txt"
      break
    fi

    misses_before="$(ad_no_fill_last)"
    # Tap the cached button centre. Only fall back to a live dump when no
    # coordinate is known yet; the dump is unreliable on this page.
    if [[ -n "$mobile_button_coords" ]]; then
      adb_run shell input tap $mobile_button_coords || true
    elif ! tap_resource UIADSubmit; then
      if ! tap_resource UIADSubmitText; then
        echo "mobile_round=$round reward button not found; using legacy 540 746" | tee -a "$out/probe-status.txt"
        adb_run shell input tap 540 746 || true
      fi
    fi
    # Wait for the ad activity (or an 80100 answer) instead of sleeping blind:
    # a tap that opened nothing must fail in under a minute, not burn the 60s
    # watch window plus the 90s poll for an ad that never started.
    ad_opened="false"
    no_fill="false"
    for attempt in $(seq 1 30); do
      if ad_is_open; then
        ad_opened="true"
        break
      fi
      misses_now="$(ad_no_fill_last)"
      if [[ -n "$misses_now" && "$misses_now" != "$misses_before" ]]; then
        sleep 4
        if ad_is_open; then
          ad_opened="true"
          break
        fi
        no_fill="true"
        break
      fi
      sleep 2
    done
    if [[ "$ad_opened" == "true" ]]; then
      capture_screen "screen-mobile-ad-started-$tag"
      # Match the PC watch window (75s): 3.20.12 serves longer rewarded ads
      # (Sigmob / Kuaishou), and closing at 60s killed the app before the
      # reward callback fired (12-31 round 1 ended in hard_close_ad, 0/7).
      # ETALIEN_AD_WAIT shortens the window for the early-close experiment.
      if [[ "${ETALIEN_AD_TIMING:-0}" == "1" ]]; then
        # Reward-timing mode: poll the protocol while the ad is still on
        # screen. Once the watch counter moves the reward is already
        # credited, so the app can be stopped immediately instead of waiting
        # out the full 75s window. 60s is well past the observed ~16s
        # credit time; an ad that has not credited by then is retried.
        timing_start=$SECONDS
        timing_arrived="false"
        while (( SECONDS - timing_start < 60 )); do
          sleep 3
          if protocol_snapshot "$out/activity-timing-$tag.json" 2>/dev/null; then
            timing_watch="$(protocol_value "$out/activity-timing-$tag.json" userWatchCnt)"
            timing_watch="${timing_watch:-$before}"
            if (( timing_watch > before )); then
              timing_arrived="true"
              echo "reward-arrived after $((SECONDS - timing_start))s (watch $before->$timing_watch)" | tee -a "$out/probe-status.txt"
              break
            fi
          fi
        done
        if [[ "$timing_arrived" != "true" ]]; then
          echo "reward-timing: not credited within 60s" | tee -a "$out/probe-status.txt"
        fi
        # The reward is already credited (or the window expired): stop the
        # app at once and reopen the reward page for the next round.
        adb_run shell am force-stop "$package_name" || true
        sleep 3
        enter_mobile_page "timing-reenter-$tag.txt"
        sleep 10
      else
      sleep "$ad_wait"
      if [[ "${ETALIEN_AD_KILL:-0}" == "1" ]]; then
        # Early-kill experiment: stop the app right after the short wait
        # instead of waiting for the ad's own close button. A reward that
        # still lands means the completion report happened before the video
        # finished; no reward means the ad must run to completion.
        echo "early-kill: force-stopping after ${ad_wait}s (mobile round $round)" | tee -a "$out/probe-status.txt"
        adb_run shell am force-stop "$package_name" || true
        sleep 5
      else
        capture_screen "screen-mobile-ad-finished-$tag"
        # Give the ad several graceful close chances before force-stopping the
        # app: an early kill can drop a reward that was about to be granted.
        if ! dismiss_reward_ad; then
          for attempt in 1 2; do
            sleep 10
            if dismiss_reward_ad; then break; fi
          done
        fi
        if ad_is_open; then
          hard_close_ad mobile || true
        fi
      fi
      fi
    else
      consecutive_fail=$((consecutive_fail + 1))
      if [[ "$no_fill" == "true" ]]; then
        echo "mobile_round=$round no fill (80100) (consecutive_fail=$consecutive_fail)" | tee -a "$out/probe-status.txt"
      else
        echo "mobile_round=$round tap did not open an ad (consecutive_fail=$consecutive_fail)" | tee -a "$out/probe-status.txt"
        # Maybe the button moved in a new build: refresh the cached position
        # if a dump happens to succeed, otherwise keep the last known one.
        capture_ui "refresh-mobile-$tag"
        if refresh_mobile_button_coords "$out/refresh-mobile-$tag.xml"; then
          echo "mobile_ad_button=$mobile_button_coords (refreshed)" | tee -a "$out/probe-status.txt"
        fi
      fi
      collect_diagnostics "mobile-fail-$tag"
      adb_run shell am force-stop "$package_name" || true
      enter_mobile_page "restart-mobile-$tag.txt"
      sleep 30
      continue
    fi

    verified="false"
    for poll in $(seq 1 9); do
      sleep 10
      if ! protocol_snapshot "$out/activity-poll-$tag-$poll.json"; then
        continue
      fi
      after="$(protocol_value "$out/activity-poll-$tag-$poll.json" userWatchCnt)"
      after="${after:-$before}"
      if (( after > before )); then
        verified="true"
        break
      fi
    done
    if [[ "$verified" == "true" ]]; then
      mobile_ok=$((mobile_ok + 1))
      consecutive_fail=0
      cooldown_stage=0
      echo "mobile_round=$round verified watch=$after" | tee -a "$out/probe-status.txt"
      # A verified round needs no forensic screenshots; keep only the XML
      # trail so a 5-hour run does not eat the account's 0.5GB storage quota.
      rm -f "$out/screen-mobile-ad-started-$tag.png" \
            "$out/screen-mobile-ad-finished-$tag.png"
    else
      consecutive_fail=$((consecutive_fail + 1))
      echo "mobile_round=$round NOT verified (consecutive_fail=$consecutive_fail)" | tee -a "$out/probe-status.txt"
      collect_diagnostics "mobile-fail-$tag"
      adb_run shell am force-stop "$package_name" || true
      enter_mobile_page "restart-mobile-$tag.txt"
      sleep 30
    fi
  done
  if ! protocol_snapshot "$out/activity-mobile-final.json"; then
    cp "$out/activity-start.json" "$out/activity-mobile-final.json" 2>/dev/null || true
  fi
}

if (( mobile_planned > 0 )); then
  run_mobile_phase ""
else
  cp "$out/activity-start.json" "$out/activity-mobile-final.json" 2>/dev/null || true
  if (( mobile_ads > 0 )); then
    echo "mobile ladder already complete" | tee -a "$out/probe-status.txt"
  fi
fi

# --- Phase 2: My Games PC acceleration ladder. Navigation also happens when
# --- pc_ads=0 so the probe workflow keeps its dry-run reporting.
# When mobile is still short, hold back a slice of the budget for the second
# mobile pass instead of letting the PC loop eat the deadline: on 12-25 the
# main run had mobile at 6/7 and only finished it in pass 2 after the PC phase
# gave up. Without a reserve, a stall-free PC loop would have starved it.
pc_deadline=$deadline
if (( mobile_planned > 0 )) && (( mobile_ok < mobile_planned )) \
    && [[ "$mobile_done" != "true" ]]; then
  pc_deadline=$(( deadline - 2400 ))
fi
pc_ok=0
pc_planned=0
pc_before=0
pc_total=0
pc_page_reached="false"
pc_watch_enabled="false"
if (( pc_ads > 0 )); then
  pc_watch_enabled="true"
fi

return_to_pc_page
button_text=""
for attempt in $(seq 1 24); do
  sleep 5
  capture_ui screen-pc-reward
  if button_text="$(pc_ad_ready "$out/screen-pc-reward.xml")"; then
    break
  fi
  # The update dialog is shown with a delay after launch — late enough that
  # return_to_pc_page's dismissal pass missed it (run 34676548726 stalled
  # exactly here). Dismiss in place and re-switch if it covered the card.
  if grep -qE 'id/UIClose|id/UISubmit|id/UIVersion|packageinstaller' \
      "$out/screen-pc-reward.xml" 2>/dev/null; then
    dismiss_startup_dialogs
    capture_ui screen-pc-reward
    if ! grep -q 'id/UIPCDurationCard' "$out/screen-pc-reward.xml" 2>/dev/null \
        && grep -q 'id/UISwitch' "$out/screen-pc-reward.xml" 2>/dev/null; then
      tap_resource UISwitch || true
    fi
  fi
done

if [[ -z "$button_text" ]] \
    || ! grep -q 'id/UIPCDurationCard' "$out/screen-pc-reward.xml" 2>/dev/null; then
  # A fully-claimed ladder hides the ad button (the card shows 今日广告已看完);
  # that is success, not an unreachable page. Only a missing duration card
  # means the page itself never loaded.
  if grep -q 'id/UIPCDurationCard' "$out/screen-pc-reward.xml" 2>/dev/null; then
    echo "pc_reward_page=true (no ad button; ladder likely complete)" | tee -a "$out/probe-status.txt"
  else
    echo "pc_reward_page=false" | tee -a "$out/probe-status.txt"
    if grep -q 'id/UIVersion' "$out/screen-pc-reward.xml" 2>/dev/null; then
      echo "blocked by the forced app update dialog: the fixture APK is too old" \
        | tee -a "$out/probe-status.txt"
    fi
    exit 3
  fi
fi
pc_page_reached="true"
pc_chain_complete="false"
pc_progress_start="?"
progress_raw="$(pc_progress "$out/screen-pc-reward.xml" || echo "")"
if [[ -n "$progress_raw" ]]; then pc_progress_start="$progress_raw"; fi
if [[ "$progress_raw" == "done done" ]]; then
  pc_chain_complete="true"
  echo "pc_start chain already complete" | tee -a "$out/probe-status.txt"
else
  read -r pc_before pc_total <<< "$progress_raw"
  pc_before="${pc_before:-0}"
  pc_total="${pc_total:-0}"
fi

if [[ "$pc_watch_enabled" == "true" && "$pc_chain_complete" != "true" ]]; then
  remaining_pc=$((pc_total - pc_before))
  if (( remaining_pc < 0 )); then remaining_pc=0; fi
  pc_planned=$remaining_pc
  if (( pc_planned > pc_ads )); then pc_planned=$pc_ads; fi
  # A missed UIStateTitle parse must not silently skip the whole PC ladder.
  if (( pc_planned == 0 )); then pc_planned=$pc_ads; fi
  echo "pc_start before=$pc_before total=$pc_total planned=$pc_planned" | tee -a "$out/probe-status.txt"
fi

if [[ "$pc_watch_enabled" == "true" ]] && (( pc_planned > 0 )); then
  adb_run shell svc power stayon true >/dev/null 2>&1 || true
  # A single run claims the whole staged chain: watch the active stage until
  # it completes, wait out the next stage's unlock, and keep going. Failures
  # cool down instead of aborting — SDK no-fill is time-based, so retries
  # after a pause repeatedly succeed where an immediate re-tap repeats it.
  consecutive_fail=0
  rounds_used=0
  cooldown_stage=0
  # No stall limit: a dry spell is not a dead source, and stopping early
  # throws away wall-clock budget that cannot be recovered. On 12-24 the PC
  # phase quit after 30 empty rounds (51m) with 0/9 and 2h07m of budget left;
  # on 12-25 and 12-26 the catch-ups quit at 04:52 and 05:49 with 2h29m and
  # 2h31m left, each time after a long 80100 streak that had already started
  # to break. The only thing that ends the PC ladder is running out of
  # wall-clock budget (or finishing it). round tracks progress for logging.
  # A fixed pc_ads+20 cap from the 8100s-budget era also cut runs off with
  # time left on the board (run 37898864948 stranded stage 3 at 5/9 on round
  # 35 with time_left=yes), so keep the cap far above what the budget allows.
  max_rounds=$((pc_ads + 500))
  while (( pc_planned > 0 )); do
    rounds_used=$((rounds_used + 1))
    if (( rounds_used > max_rounds )) || ! pc_time_left; then
      echo "PC phase stopping (rounds=$rounds_used, time_left=$(pc_time_left && echo yes || echo no))" | tee -a "$out/probe-status.txt"
      break
    fi
    if (( consecutive_fail >= 3 )); then
      # Back off gradually instead of a flat 300s. Now that an empty response
      # ends its round in ~30s instead of ~195s, a 300s pause is worth ten
      # rounds of retries - far more than the SDK needs to recover from an
      # empty bid. 60/90/120s keeps attempts dense while still spacing out a
      # source that has been dry for a while.
      cooldown_stage=$((cooldown_stage + 1))
      wait_seconds=$(( 30 + cooldown_stage * 30 ))
      if (( wait_seconds > 120 )); then wait_seconds=120; fi
      fail_cooldown "$wait_seconds"
      consecutive_fail=1
      if ! pc_time_left; then
        echo "PC phase stopping (wall-clock budget exhausted)" | tee -a "$out/probe-status.txt"
        break
      fi
    fi
    round=$rounds_used
    capture_ui "screen-pc-round-$round"
    fresh="$(pc_progress "$out/screen-pc-round-$round.xml" || echo "")"
    if [[ "$fresh" == "done done" ]]; then
      echo "PC chain complete at round $round" | tee -a "$out/probe-status.txt"
      pc_chain_complete="true"
      break
    fi
    if [[ -n "$fresh" ]]; then
      read -r pc_before pc_total <<< "$fresh"
      pc_before="${pc_before:-0}"
      pc_total="${pc_total:-0}"
    fi
    if (( pc_total > 0 )) && (( pc_before >= pc_total )); then
      # This stage is done. The next one may need a server round-trip (or an
      # app restart) to unlock; poll before spending an ad on a stale page.
      echo "PC stage complete at $pc_before/$pc_total; waiting for next stage" | tee -a "$out/probe-status.txt"
      pc_planned=$((pc_planned - 1))
      unlocked="false"
      for wait in $(seq 1 30); do
        if ! pc_time_left; then break; fi
        sleep 20
        capture_ui "screen-pc-unlock-$round-$wait"
        fresh="$(pc_progress "$out/screen-pc-unlock-$round-$wait.xml" || echo "")"
        if [[ "$fresh" == "done done" ]]; then
          pc_chain_complete="true"
          unlocked="true"
          echo "PC chain complete after stage $pc_total" | tee -a "$out/probe-status.txt"
          break
        fi
        if [[ -z "$fresh" ]]; then continue; fi
        read -r next_before next_total <<< "$fresh"
        if (( next_before == 0 )) && (( next_total > 0 )); then
          unlocked="true"
          pc_before=0
          pc_total=$next_total
          echo "next stage unlocked: $next_before/$next_total" | tee -a "$out/probe-status.txt"
          break
        fi
        # uiautomator sometimes keeps serving a stale dump after the page
        # has actually changed; force a fresh app restart every 5 polls.
        if (( wait % 5 == 0 )); then
          return_to_pc_page
        fi
      done
      if [[ "$unlocked" != "true" ]]; then
        echo "next stage never unlocked" | tee -a "$out/probe-status.txt"
        break
      fi
      # Clearing a stage is real progress.
      cooldown_stage=0
      consecutive_fail=0
      continue
    fi

    button_text=""
    for attempt in $(seq 1 24); do
      sleep 5
      capture_ui "screen-pc-ready-$round"
      if button_text="$(pc_ad_ready "$out/screen-pc-ready-$round.xml")"; then
        break
      fi
      # Not even on the PC card page (stuck tab, dialog, crash): waiting the
      # full 24 polls is pointless — restart periodically until we land back
      # on the card. Every-poll restarts would only re-trigger the slow
      # skeleton, so restart every 4th off-page poll.
      if ! grep -q 'id/UIPCDurationCard' "$out/screen-pc-ready-$round.xml" 2>/dev/null; then
        echo "pc_round=$round not on PC card page (attempt=$attempt), restarting" | tee -a "$out/probe-status.txt"
        if (( attempt % 4 == 0 )); then
          return_to_pc_page
        else
          sleep 15
        fi
        continue
      fi
      if grep -qE 'id/UIClose|id/UISubmit|id/UIVersion|packageinstaller' \
          "$out/screen-pc-ready-$round.xml" 2>/dev/null; then
        dismiss_startup_dialogs
        capture_ui "screen-pc-ready-$round"
        if ! grep -q 'id/UIPCDurationCard' "$out/screen-pc-ready-$round.xml" 2>/dev/null \
            && grep -q 'id/UISwitch' "$out/screen-pc-ready-$round.xml" 2>/dev/null; then
          tap_resource UISwitch || true
        fi
      fi
    done
    if [[ -z "$button_text" ]]; then
      consecutive_fail=$((consecutive_fail + 1))
      echo "pc_round=$round button never became ready (consecutive_fail=$consecutive_fail)" | tee -a "$out/probe-status.txt"
      collect_diagnostics "pc-notready-$round"
      return_to_pc_page
      continue
    fi

    # Record the newest empty-bid line before the tap; any new 80100 answer
    # changes it (no need to clear the buffer).
    misses_before="$(ad_no_fill_last)"
    pc_watched_before="0"
    if pc_watch_snapshot "$out/pc-watch-before-$round.json"; then
      pc_watched_before="$(pc_watch_value "$out/pc-watch-before-$round.json" watched)"
    fi
    pc_watched_before="${pc_watched_before:-0}"
    tap_resource UIADSubmit || true
    ad_opened="false"
    no_fill="false"
    for attempt in $(seq 1 90); do
      if ad_is_open; then
        ad_opened="true"
        break
      fi
      misses_now="$(ad_no_fill_last)"
      if [[ -n "$misses_now" && "$misses_now" != "$misses_before" ]]; then
        # One last look before giving up: the SDK occasionally retries on its
        # own and opens a second request a few seconds later.
        sleep 4
        if ad_is_open; then
          ad_opened="true"
          break
        fi
        no_fill="true"
        break
      fi
      sleep 2
      # The SDK sometimes swallows the first tap (no load request in the
      # logcat after it); re-tap the still-visible button before giving up.
      if (( attempt == 45 )); then
        tap_resource UIADSubmit || true
      fi
    done
    if [[ "$ad_opened" != "true" ]]; then
      consecutive_fail=$((consecutive_fail + 1))
      if [[ "$no_fill" == "true" ]]; then
        echo "pc_round=$round no fill (80100) (consecutive_fail=$consecutive_fail)" | tee -a "$out/probe-status.txt"
      else
        echo "pc_round=$round rewarded ad did not open (consecutive_fail=$consecutive_fail)" | tee -a "$out/probe-status.txt"
      fi
      collect_diagnostics "pc-noopen-$round"
      return_to_pc_page
      continue
    fi

    capture_screen "screen-pc-ad-started-$round"
    if [[ "${ETALIEN_AD_TIMING:-0}" == "1" ]]; then
      # Reward-timing mode: poll the PC config until the watched count moves,
      # then stop the app at once. The old fixed 75s wait plus UI polling was
      # the slowest part of the PC ladder.
      timing_start=$SECONDS
      timing_arrived="false"
      while (( SECONDS - timing_start < 60 )); do
        sleep 3
        if pc_watch_snapshot "$out/pc-watch-timing-$round.json"; then
          timing_watched="$(pc_watch_value "$out/pc-watch-timing-$round.json" watched)"
          timing_watched="${timing_watched:-$pc_watched_before}"
          if (( timing_watched > pc_watched_before )); then
            timing_arrived="true"
            echo "pc-reward-arrived after $((SECONDS - timing_start))s (watched $pc_watched_before->$timing_watched)" | tee -a "$out/probe-status.txt"
            break
          fi
        fi
      done
      if [[ "$timing_arrived" != "true" ]]; then
        echo "pc-reward-timing: not credited within 60s" | tee -a "$out/probe-status.txt"
      fi
      adb_run shell am force-stop "$package_name" || true
      sleep 3
      return_to_pc_page
    else
      sleep "$ad_wait"
      capture_screen "screen-pc-ad-finished-$round"

      close_reward_ad pc || true
    fi

    verified="false"
    for poll in $(seq 1 6); do
      sleep 10
      capture_ui "screen-pc-after-$round-$poll"
      fresh="$(pc_progress "$out/screen-pc-after-$round-$poll.xml" || echo "")"
      if [[ -z "$fresh" ]]; then
        continue
      fi
      if [[ "$fresh" == "done done" ]]; then
        verified="true"
        pc_before="$pc_total"
        break
      fi
      read -r after_count after_total <<< "$fresh"
      if (( after_count > pc_before )); then
        verified="true"
        pc_before="$after_count"
        pc_total="${after_total:-$pc_total}"
        break
      fi
    done
    if [[ "$verified" == "true" ]]; then
      pc_ok=$((pc_ok + 1))
      consecutive_fail=0
      cooldown_stage=0
      echo "pc_round=$round verified progress=$pc_before/$pc_total" | tee -a "$out/probe-status.txt"
      rm -f "$out/screen-pc-ad-started-$round.png" "$out/screen-pc-ad-15s-$round.png" \
            "$out/screen-pc-ad-45s-$round.png" "$out/screen-pc-ad-finished-$round.png"
    else
      consecutive_fail=$((consecutive_fail + 1))
      echo "pc_round=$round NOT verified (consecutive_fail=$consecutive_fail)" | tee -a "$out/probe-status.txt"
      collect_diagnostics "pc-noverify-$round"
    fi
  done
fi

# --- Phase 3: second mobile pass on the time the PC ladder left behind.
# The PC ladder is finished or out of time at this point, so the mobile cap
# no longer needs to protect anything: hand the remaining wall-clock to it.
if (( mobile_planned > 0 )) && (( mobile_ok < mobile_planned )) \
    && [[ "$mobile_done" != "true" ]] && time_left; then
  echo "mobile pass 2: $(( mobile_planned - mobile_ok )) left, time_left=yes" | tee -a "$out/probe-status.txt"
  mobile_deadline=$deadline
  run_mobile_phase "-pass2"
fi

# --- Summary.
final_file="$out/activity-start.json"
if [[ -f "$out/activity-mobile-final.json" ]]; then
  final_file="$out/activity-mobile-final.json"
fi
watch_final="$(protocol_value "$final_file" userWatchCnt 2>/dev/null || true)"; watch_final="${watch_final:-$watch0}"
next_final="$(protocol_value "$final_file" nextVideoCnt 2>/dev/null || true)"; next_final="${next_final:-$next0}"

mobile_success="true"
if (( mobile_ads > 0 )); then
  if [[ "$next_final" != "0" ]] && (( mobile_ok < mobile_planned )); then
    mobile_success="false"
  fi
fi
pc_success="true"
if [[ "$pc_watch_enabled" == "true" ]]; then
  # Success is the UI ladder being finished, not a count of ads played.
  # Counting verified ads let partial runs (5/9, 8/9) report success for
  # days while the ladder was still unfinished.
  if [[ "$pc_chain_complete" == "true" ]]; then
    :
  elif (( pc_total > 0 )) && (( pc_before >= pc_total )); then
    :
  else
    pc_success="false"
  fi
fi

{
  echo "pc_reward_page=$pc_page_reached"
  echo "button_text=$button_text"
  echo "mobile_watch_before=$watch0"
  echo "mobile_watch_after=$watch_final"
  echo "mobile_next_after=$next_final"
  echo "mobile_verified=$mobile_ok/$mobile_planned"
  echo "pc_progress_before=$pc_progress_start"
  echo "pc_progress_after=$pc_before/$pc_total"
  echo "pc_progress_total=$pc_total"
  echo "pc_chain_complete=$pc_chain_complete"
  echo "pc_verified=$pc_ok/$pc_planned"
  echo "mobile_success=$mobile_success"
  echo "pc_success=$pc_success"
} | tee -a "$out/probe-status.txt"

if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "## ETAlien reward run"
    echo ""
    echo "| Ladder | Result |"
    echo "| --- | --- |"
    echo "| Mobile (protocol) | $watch0 -> $watch_final, next=$next_final, verified $mobile_ok/$mobile_planned |"
    echo "| PC (UI x/9) | $pc_before/$pc_total, verified $pc_ok/$pc_planned |"
    echo ""
    echo '```'
    cat "$out/probe-status.txt"
    echo '```'
  } >> "$GITHUB_STEP_SUMMARY"
fi

if [[ "$pc_success" != "true" ]]; then
  echo "::error::PC ladder unfinished at $pc_before/$pc_total (verified $pc_ok/$pc_planned). The workflow schedules one fresh-container catch-up before the daily reset; to retry manually: gh workflow run etalien-daily-rewards --repo Axszv/etalien-online-runner --ref main -f total_budget=18600"
fi
if [[ "$mobile_success" != "true" ]]; then
  echo "::error::Mobile ladder unfinished: verified $mobile_ok/$mobile_planned, next=$next_final"
fi

if [[ "$mobile_success" != "true" || "$pc_success" != "true" ]]; then
  exit 1
fi
exit 0
