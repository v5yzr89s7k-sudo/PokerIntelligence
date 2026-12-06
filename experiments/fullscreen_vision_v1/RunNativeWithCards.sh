#!/bin/bash
pi_run_native_with_cards() {
    local root="$HOME/Projects/PokerIntelligence"
    local recorder_source="$root/experiments/fullscreen_vision_v1/FullScreenVision.swift"
    local worker_source="$root/experiments/fullscreen_vision_v1/NativeCardScheduler.swift"
    local build="$root/runtime/build/pi_native_auto_cards_v1"
    local recorder="$build/NativeRecorder" worker="$build/NativeCardScheduler"
    local expected_recorder_sha="58bd08686b3cc3fdbdd2e2300645385037b3ccabe4c5ec521803b0ed1e1d2bba"
    local expected_worker_sha="e4e3eb9cd8141ce87f68b645daf2a377d32c75eb5f1b9e59b9fb6c3cbcda3077"
    local actual session host_pid card_pid logs_pid host_rc card_rc before after
    actual=$(/usr/bin/shasum -a 256 "$recorder_source") || return 3
    [ "${actual%% *}" = "$expected_recorder_sha" ] || { echo 'STOP: RECORDER_SOURCE_CHANGED; REVALIDATION_REQUIRED'; return 3; }
    actual=$(/usr/bin/shasum -a 256 "$worker_source") || return 3
    [ "${actual%% *}" = "$expected_worker_sha" ] || { echo 'STOP: CARD_WORKER_SOURCE_CHANGED; REVALIDATION_REQUIRED'; return 3; }
    /bin/mkdir -p "$build" || return 3
    if [ ! -x "$recorder" ] || [ ! -x "$worker" ] || \
        [ "$(/bin/cat "$build/recorder.sha256" 2>/dev/null)" != "$expected_recorder_sha" ] || \
        [ "$(/bin/cat "$build/worker.sha256" 2>/dev/null)" != "$expected_worker_sha" ]; then
        echo 'BUILDING_NATIVE_CARD_OBSERVER_FROM_PINNED_REPOSITORY_SOURCES'
        /usr/bin/xcrun swiftc -parse-as-library -O "$recorder_source" -o "$build/NativeRecorder.new" || return 3
        /usr/bin/xcrun swiftc -parse-as-library -O "$worker_source" -o "$build/NativeCardScheduler.new" || return 3
        /bin/mv -f "$build/NativeRecorder.new" "$recorder" || return 3
        /bin/mv -f "$build/NativeCardScheduler.new" "$worker" || return 3
        printf '%s\n' "$expected_recorder_sha" > "$build/recorder.sha256"
        printf '%s\n' "$expected_worker_sha" > "$build/worker.sha256"
    fi
    if [ "${1:-}" = '--check' ]; then
        echo 'NATIVE_CARD_LAUNCHER_CHECK_PASS'
        return 0
    fi
    if /usr/bin/pgrep -fl 'PokerIntelligenceEngine|PokerIntelligenceNativeHost|PokerIntelligenceLiveApp|NativeCandidate|NativeCardScheduler|FullScreenVision'; then
        echo 'STOP: ANOTHER_OBSERVER_RUNNING'; return 3
    fi
    /bin/mkdir -p "$root/runtime/live" || return 3
    [ ! -L "$root/runtime/live" ] && [ ! -L "$root/runtime/live/native_current_hand.txt" ] || {
        echo 'STOP: SHADOW_DESTINATION_IS_A_SYMLINK'; return 3;
    }
    local shadow_lock="$root/runtime/live/.pi_native_shadow_owner.lock"
    /bin/mkdir "$shadow_lock" 2>/dev/null || {
        echo 'STOP: ANOTHER_NATIVE_SHADOW_OWNER_OR_STALE_LOCK'; return 3;
    }
    trap "/bin/rmdir \"${shadow_lock}\" 2>/dev/null || true" EXIT
    echo 'ACR MUST BE OPEN WITH ONE VISIBLE NO-LIMIT HOLD-EM TABLE'
    echo 'ONE NATIVE RECORDER + ONE CARD-ONLY WORKER; PYTHON IS NOT USED'
    echo 'CAPTURE 180–360s; MAXIMUM 12 BILLABLE CARD API REQUESTS'
    session=$(/usr/bin/mktemp -d "$root/runtime/debug/pi_native_card_session_$(/bin/date +%Y%m%d_%H%M%S).XXXXXX") || return 3
    /bin/mkdir -p "$session/raw" || return 3
    printf '%s\n' '{"schema":"PI_EXISTING_CARD_API_TRANSPORT_V1","requests":[]}' > "$session/card_api_result_receipts.json"
    : > "$session/host.log"
    : > "$session/scheduler.log"
    echo "SESSION: $session"
    PI_NATIVE_CURRENT_HAND_SHADOW_PATH="$root/runtime/live/native_current_hand.txt" PI_CARD_API_RECEIPTS_DIRECTORY="$session" "$recorder" --local-hand-aware "$session" > "$session/host.log" 2>&1 &
    host_pid=$!
    "$worker" --live "$session" "$root" "$host_pid" > "$session/scheduler.log" 2>&1 &
    card_pid=$!
    echo "HOST_PID=$host_pid CARD_SCHEDULER_PID=$card_pid EMBEDDED_ENGINE_PID=none"
    /usr/bin/tail -n 0 -f "$session/host.log" "$session/scheduler.log" &
    logs_pid=$!
    trap 'kill -INT "$host_pid" 2>/dev/null || true; echo "CLEAN_STOP_REQUESTED"' INT
    trap 'kill -INT "$host_pid" 2>/dev/null || true; echo "CLEAN_STOP_REQUESTED"' TERM
    wait "$host_pid"
    host_rc=$?
    wait "$card_pid"
    card_rc=$?
    /bin/kill "$logs_pid" 2>/dev/null || true
    trap - INT TERM
    echo "HOST_EXIT_CODE=$host_rc CARD_WORKER_EXIT_CODE=$card_rc"
    if [ "$host_rc" -ne 0 ] || [ "$card_rc" -ne 0 ]; then
        echo 'STOP: LIVE_CAPTURE_OR_CARD_WORKER_FAILED; EVIDENCE_PRESERVED'
        /usr/bin/tail -n 30 "$session/host.log" "$session/scheduler.log"
        printf 'SESSION: %s\n' "$session"
        return 3
    fi
    before=$(/usr/bin/shasum -a 256 "$session/authoritative_checkpoint.json") || return 3
    PI_NATIVE_CURRENT_HAND_SHADOW_PATH="$root/runtime/live/native_current_hand.txt" PI_CARD_API_RECEIPTS_DIRECTORY="$session" "$recorder" --pi-card-republish "$session" > "$session/final_publication.log" 2>&1 || {
        /usr/bin/tail -n 30 "$session/final_publication.log"; return 3;
    }
    after=$(/usr/bin/shasum -a 256 "$session/authoritative_checkpoint.json") || return 3
    [ "${before%% *}" = "${after%% *}" ] || { echo 'STOP: CARD_IMPORT_CHANGED_ACTION_CHECKPOINT'; return 3; }
    echo '===== FINAL CARD AND ACTION HAND HISTORY ====='
    /usr/bin/grep -hE 'Hero Cards:|  FLOP:|  TURN:|  RIVER:|\[action/' "$session"/history/hand_*.txt | /usr/bin/tail -n 65 || true
    echo '===== CARD API RESULT SUMMARY ====='
    /usr/bin/grep -E '^CARD_API hand=|CARD_SCHEDULER_STOP' "$session/scheduler.log" || true
    echo 'NATIVE_LIVE_CARDS_AND_ACTIONS_COMPLETE; ACTION_CHECKPOINT_UNCHANGED'
    [ -f "$root/runtime/live/native_current_hand.txt" ] &&
    /usr/bin/cmp -s "$root/runtime/live/native_current_hand.txt" "$session/current_hand.txt" || {
        echo 'STOP: SHADOW_CURRENT_HAND_NOT_IDENTICAL_TO_RECORDER'; return 3;
    }
    echo 'NATIVE_SHADOW_LIVE_EQUALS_RECORDER: VERIFIED'
    echo 'LEGACY_RUNTIME_LIVE_CURRENT_HAND_UNTOUCHED'
    printf 'CAPTURE_CURRENT_HAND: %s\nFINAL_REPUBLISHED_HAND: %s\nHISTORY_DIR: %s\nSESSION_DIRECTORY: %s\n' \
        "$session/current_hand.txt" "$session/live_hand.txt" "$session/history" "$session"
}
pi_run_native_with_cards "$@"
pi_run_rc=$?
printf 'FINAL_EXIT_CODE=%s\nTERMINAL REMAINS OPEN\n' "$pi_run_rc"
[ "$pi_run_rc" -eq 0 ]
