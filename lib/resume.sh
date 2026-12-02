#!/usr/bin/env bash

# resume.sh - Resume an existing Claude session
# Usage: cage resume <session> [options]

_cage_resume_help() {
    cat <<'EOF'
cage resume - Resume an existing Claude session

Usage: cage resume [session] [options]

Arguments:
  session    Session reference: s0-3, cage-2026-01-05-1, a UUID, or a
             /rename'd display name (quote names containing spaces).
             With no argument, opens an interactive picker of every
             resumable session; it first follows sessions Claude Code
             moved to a new session id (a background hand-off), restores
             the transcripts of pinned sessions that Claude Code's
             retention deleted, and prunes rows that can never be resumed
             (today's, RUNNING and background log/result rows are kept).
             A session moved that way always resumes in its new id, and
             one a claude outside cage holds open is refused.

When an interactive resume ends, the close menu offers Keep, Keep long
(pin), Name and keep / Name and keep long, or Delete, as after cage new.
Your shell then ends in the session's working directory (via the cage()
shell wrapper; deliberately not standard Unix child-process behavior —
'command cage' bypasses it).

Options:
  -p, --prompt TEXT    Background job on the SAME conversation (requires an
                       explicit session): no new session row; the log appends
                       and result.json is overwritten by the next job
  -f, --fork           Branch into a NEW session row instead (new
                       conversation with its own handle and UUID; requires -p)
  -m, --md             Markdown output (default: JSON)
  -t, --tail           Tail log after starting (non-interactive only)
  -h, --help           Show this help

A RUNNING session refuses to resume (interactive or -p) — one claude per
conversation at a time.

Examples:
  cage resume                              # Pick from resumable sessions
  cage resume s0-3                         # Interactive
  cage resume cage-2026-01-05-1            # Absolute handle (works any day)
  cage resume "my-renamed-session"         # /rename'd display name
  cage resume s0-3 -p "add tests"          # Non-interactive
  cage resume s0-3 -p "task" --fork        # Fork session
  cage resume s0-3 -p "task" -mt           # Markdown + tail
EOF
}

# Displayed (and cached) width of the first-prompt snippet
_CAGE_PICKER_SNIPPET_LEN=50
# Width of the picker's NAME column (longer /rename titles are cut with "...")
_CAGE_PICKER_NAME_LEN=26

# Normalize a value before it is cached and displayed: one line, no field
# separator, no tabs (they break column alignment), optionally cut to a
# width.
# Usage: _cage_picker_field out_var value [max_len]
_cage_picker_field() {
    local -n _cpf_out="$1"
    _cpf_out="${2//[$'\t\n'$_CAGE_ROW_SEP]/ }"
    [ -n "$3" ] && _cpf_out="${_cpf_out:0:$3}"
    return 0
}

# Picker cache path. One row per transcript: uuid, transcript mtime, current
# display name, first-prompt snippet. A row is reused only while its
# transcript's mtime is unchanged, so a /rename or a new turn anywhere shows
# on the next open. The file name carries a checksum of the code and values
# that shape a cached value: _CAGE_PROMPT_JQ, _CAGE_GREP_H_SPLIT_JQ,
# _CAGE_PICKER_SNIPPET_LEN, _cage_picker_entries and the functions it calls;
# editing any of them starts a fresh cache by itself, while display-only
# edits to the picker keep it.
_cage_picker_cache_path() {
    local key
    key=$({ printf '%s\n%s\n%s\n' "$_CAGE_PROMPT_JQ" "$_CAGE_GREP_H_SPLIT_JQ" "$_CAGE_PICKER_SNIPPET_LEN"; declare -f cage_titles_of cage_first_prompts_of cage_prompt_summary_of_file _cage_jq_records _cage_grep_jq _cage_picker_field _cage_picker_entries; } | cksum)
    echo "${CAGE_STORAGE}/picker-cache.${key%% *}.dat"
}

# Cache-miss computation for the picker rows the cache cannot serve: each
# transcript's current display name and first-prompt snippet, normalized for
# the cache, in one batch (cage_titles_of, cage_first_prompts_of); only a
# transcript with no prompt in its first lines gets the exact per-file scan
# (cage_prompt_summary_of_file). Fills the three named maps, keyed by
# transcript path. A transcript whose scan failed (error printed) goes into
# the failed map: it is shown without its snippet (and also without its name
# when it was unreadable or the whole batch failed) and is not cached, so
# the next open scans it again.
# Usage: _cage_picker_entries dn_map ctx_map failed_map transcript...
_cage_picker_entries() {
    local -n _cpe_dn="$1" _cpe_ctx="$2" _cpe_failed="$3"
    shift 3
    local titles prompts f v norm
    # An unreadable transcript fails on its own: in the batch, its grep
    # error would fail every other row too
    local -a readable=()
    for f; do
        if [ -r "$f" ]; then
            readable+=("$f")
        else
            echo -e "${RED}Error:${NC} cannot read $f" >&2
            _cpe_failed["$f"]=1
        fi
    done
    set -- "${readable[@]}"
    [ $# -gt 0 ] || return 0
    if ! titles=$(cage_titles_of "$@") || ! prompts=$(cage_first_prompts_of "$@"); then
        for f; do _cpe_failed["$f"]=1; done
        return 0
    fi
    for f; do _cpe_dn["$f"]="" _cpe_ctx["$f"]=""; done
    if [ -n "$titles" ]; then
        while IFS=$'\t' read -r f v; do
            _cage_picker_field norm "$v"
            _cpe_dn["$f"]="$norm"
        done <<< "$titles"
    fi
    local -A found=()
    if [ -n "$prompts" ]; then
        while IFS=$'\t' read -r f v; do
            found["$f"]=1
            # Only the displayed snippet is kept: full pasted prompts would
            # bloat the cache that every open re-reads
            _cage_picker_field norm "$v" "$_CAGE_PICKER_SNIPPET_LEN"
            _cpe_ctx["$f"]="$norm"
        done <<< "$prompts"
    fi
    local summary count
    for f; do
        [ -n "${found[$f]}" ] && continue
        summary=$(cage_prompt_summary_of_file "$f" 1) || {
            _cpe_failed["$f"]=1
            continue
        }
        IFS=$'\t' read -r count v <<< "$summary"
        _cage_picker_field norm "$v" "$_CAGE_PICKER_SNIPPET_LEN"
        _cpe_ctx["$f"]="$norm"
    done
}

# Interactive session picker across all dated dirs, resumable sessions only
# (a row without a transcript cannot be resumed). Prints the selected
# session's absolute handle (cage-YYYY-MM-DD-N) to stdout; the handle is
# rebuilt from the meta path, so it resolves regardless of the stored name.
# The registry holds hundreds of rows, so per-row work avoids forks (one
# batched stat, cache hits, nameref helpers); the remaining ones are a
# memoized `date` per distinct day and the transcript scans of cache misses.
# Choosing a session needs neither the prune nor the cache write, so a
# failure of either (e.g. a read-only registry inside a sandbox) prints its
# error and the picker still opens. An unreadable registry (a corrupt
# meta.json, reported with the files named) is the exception: the picker
# does not open. Returns 0 on a selection, 1 when nothing was selected or
# the registry is unreadable, 2 on a selection after such a failure.
_cage_resume_picker() {
    command -v gum >/dev/null 2>&1 || {
        echo -e "${RED}Error:${NC} gum is required for the session picker (https://github.com/charmbracelet/gum)" >&2
        return 1
    }
    local housekeeping_rc=0
    # An unreadable registry (rc 2, files named) stops here: the picker's own
    # read would only fail again with the same error
    cage_tidy_registry
    case $? in
        0) ;;
        2) return 1 ;;
        *) housekeeping_rc=2 ;;
    esac
    local cache_file
    cache_file=$(_cage_picker_cache_path)
    local meta_rows
    meta_rows=$(cage_meta_rows '.uuid // "", .cwd // "", .name // "", .profile // "default", .start_time // ""') || return 1
    local r_mf=() r_uuid=() r_name=() r_profile=() r_start=() r_tr=()
    local hidden=0 mf uuid cwd name profile start_time tr
    if [ -n "$meta_rows" ]; then
        while IFS="$_CAGE_ROW_SEP" read -r mf uuid cwd name profile start_time; do
            cage_transcript_path_var tr "$cwd" "$uuid"
            [ -f "$tr" ] || { hidden=$((hidden + 1)); continue; }
            r_mf+=("$mf") r_uuid+=("$uuid") r_name+=("$name")
            r_profile+=("$profile") r_start+=("$start_time") r_tr+=("$tr")
        done <<< "$meta_rows"
    fi
    if [ ${#r_mf[@]} -eq 0 ]; then
        echo -e "${RED}Error:${NC} no resumable sessions in ${CAGE_STORAGE}" >&2
        return 1
    fi

    local -A mtime_of cache_mtime cache_dn cache_ctx day_epoch
    local m p
    while IFS=$'\t' read -r m p; do
        mtime_of["$p"]="$m"
    done < <(stat --printf '%Y\t%n\n' -- "${r_tr[@]}")
    local cu cm cdn cctx sep="$_CAGE_ROW_SEP"
    if [ -f "$cache_file" ]; then
        while IFS="$sep" read -r cu cm cdn cctx; do
            cache_mtime["$cu"]="$cm" cache_dn["$cu"]="$cdn" cache_ctx["$cu"]="$cctx"
        done < "$cache_file"
    fi

    # The cache-hit decision is made once per row; the rows the cache cannot
    # serve (new or changed transcripts) are computed together, in one batch
    local i
    local -a miss_tr=() hit=()
    local -A miss_dn miss_ctx miss_failed
    for i in "${!r_mf[@]}"; do
        m="${mtime_of[${r_tr[$i]}]}"
        if [ -n "$m" ] && [ "${cache_mtime[${r_uuid[$i]}]}" = "$m" ]; then
            hit[$i]=1
        else
            miss_tr+=("${r_tr[$i]}")
        fi
    done
    _cage_picker_entries miss_dn miss_ctx miss_failed "${miss_tr[@]}"

    local today_epoch
    today_epoch=$(cage_today_epoch)
    local rows=() cache_out=() day_raw session_num state dn ctx when code label snippet row pad
    for i in "${!r_mf[@]}"; do
        uuid="${r_uuid[$i]}" name="${r_name[$i]}"
        m="${mtime_of[${r_tr[$i]}]}"
        if [ -n "${hit[$i]}" ]; then
            dn="${cache_dn[$uuid]}" ctx="${cache_ctx[$uuid]}"
            cache_out+=("${uuid}${sep}${m}${sep}${dn}${sep}${ctx}")
        else
            dn="${miss_dn[${r_tr[$i]}]}" ctx="${miss_ctx[${r_tr[$i]}]}"
            # A failed scan (error printed) is shown but not cached, so the
            # next open scans it again
            [ -n "${miss_failed[${r_tr[$i]}]}" ] || cache_out+=("${uuid}${sep}${m}${sep}${dn}${sep}${ctx}")
        fi

        cage_meta_parts_var day_raw session_num "${r_mf[$i]}"
        cage_day_code_var code day_epoch "$today_epoch" "$day_raw" "$session_num"
        state="FINISHED"
        cage_meta_running "${r_mf[$i]}" && state="RUNNING"
        when="${r_start[$i]:0:16}"
        when="${when/T/ }"
        # NAME column: the /rename'd title (blank when never renamed, i.e. the
        # title is still cage's launch name); the snippet fills in otherwise
        label="" snippet="$ctx"
        if cage_is_renamed "$dn" "$name"; then
            label="$dn" snippet=""
            [ ${#label} -gt $_CAGE_PICKER_NAME_LEN ] && label="${label:0:_CAGE_PICKER_NAME_LEN-3}..."
        fi
        # Padded by character count: printf's %-Ns pads by bytes, so a title
        # with non-ASCII characters would shift the columns after it
        printf -v pad '%*s' $(( _CAGE_PICKER_NAME_LEN - ${#label} )) ''
        printf -v row "%-21s %s %-7s %-16s %-8s %-9s %s" \
            "cage-${day_raw}-${session_num}" "$label$pad" "$code" \
            "$when" "$state" "${r_profile[$i]}" "$snippet"
        rows+=("$row")
    done

    local tmp_cache="" old
    if tmp_cache=$(mktemp "${cache_file}.XXXXXX") \
        && printf '%s\n' "${cache_out[@]}" > "$tmp_cache" \
        && mv "$tmp_cache" "$cache_file"; then
        # Caches keyed to an older version of the extraction code are dead
        for old in "${CAGE_STORAGE}"/picker-cache.*.dat; do
            [ "$old" = "$cache_file" ] || rm -f "$old"
        done
    else
        [ -n "$tmp_cache" ] && rm -f "$tmp_cache"
        echo -e "${RED}Error:${NC} cannot write picker cache: $cache_file" >&2
        housekeeping_rc=2
    fi

    local header="Resume a session"
    [ "$hidden" -gt 0 ] && header+="  (${hidden} record(s) without transcript hidden)"
    local selected
    selected=$(printf '%s\n' "${rows[@]}" | gum filter --height 20 \
        --header "$header" --placeholder "Type to filter (name, date, profile)...") || {
        echo -e "${DIM}No session selected.${NC}" >&2
        return 1
    }
    echo "${selected%% *}"
    return $housekeeping_rc
}

cage_resume() {
    local session=""
    local prompt=""
    local fork_mode=false
    local tail_mode=false
    local md_mode=false
    local housekeeping_rc=0

    # Parse options with GNU getopt
    local opts
    opts=$(getopt -o p:tfmh \
                  --long prompt:,tail,fork,md,help \
                  -n 'cage resume' -- "$@") || return 1
    eval set -- "$opts"

    while true; do
        case "$1" in
            -p|--prompt) prompt="$2"; shift 2 ;;
            -t|--tail) tail_mode=true; shift ;;
            -f|--fork) fork_mode=true; shift ;;
            -m|--md) md_mode=true; shift ;;
            -h|--help) _cage_resume_help; return 0 ;;
            --) shift; break ;;
            *) echo "Internal error"; return 1 ;;
        esac
    done

    # Remaining argument is the session
    session="$1"

    # The close menu needs the user settings. Loaded after the options, so
    # --help still works when the settings file is missing or invalid.
    cage_load_config || return 1

    # Background-only flags are meaningless on an interactive resume — refuse
    # loudly instead of silently resuming the parent conversation
    if [ -z "$prompt" ] && { [ "$fork_mode" = true ] || [ "$md_mode" = true ] || [ "$tail_mode" = true ]; }; then
        echo -e "${RED}Error:${NC} --fork/--md/--tail require -p" >&2
        return 1
    fi

    if [ -z "$session" ]; then
        if [ -n "$prompt" ]; then
            echo -e "${RED}Error:${NC} -p requires an explicit session" >&2
            return 1
        fi
        # 2 = a session was picked but the picker's follow, prune or cache
        # write failed (error already printed): resume anyway, exit non-zero
        # after
        session=$(_cage_resume_picker)
        housekeeping_rc=$?
        [ "$housekeeping_rc" -eq 1 ] && return 1
    else
        # Rows Claude Code moved are followed before the reference resolves:
        # a /rename'd name and the new session id live in the new transcript
        # (the picker's tidy does the same). A failed follow of another row
        # (error printed) does not stop this resume; this row is checked
        # again, strictly, by cage_load_resume_meta.
        cage_follow_moved_sessions
        case $? in
            0) ;;
            2) return 1 ;;
            *) housekeeping_rc=2 ;;
        esac
    fi

    cage_handle_of_ref session "$session" || return 1

    local uuid=$(cage_resolve_uuid "$session")
    if [ -z "$uuid" ]; then
        echo -e "${RED}Error:${NC} Session not found: $session" >&2
        echo "Use 'cage status' to see available sessions." >&2
        return 1
    fi

    # Mode 1: Interactive (no prompt)
    if [ -z "$prompt" ]; then
        cage_load_resume_meta "$session" "$uuid" || return 1
        uuid="$_cage_resume_uuid"
        local meta_file="$_cage_meta_file"
        local session_name="$_cage_name" profile="$_cage_profile" orig_cwd="$_cage_cwd"
        local orig_model="$_cage_model" orig_effort="$_cage_effort" orig_tools="$_cage_tools" orig_sys_prompt="$_cage_sys_prompt"
        local orig_plugin_dirs=("${_cage_plugin_dirs[@]}")
        # Canonicalize to the absolute handle: relative codes shift at midnight,
        # and the pid/status paths below are re-derived from $session after
        # claude exits — possibly on a later day.
        session="$session_name"

        local display="$session_name" current_name named
        cage_named_var current_name named "$orig_cwd" "$uuid" "$session_name"
        [ "$named" = true ] && display="$current_name ($session_name)"
        cage_print_session_header "$display" "$profile" "$orig_model" "$orig_cwd"

        # Re-apply the session's Remote Control choice and sandbox (stored in
        # meta) for this resume
        local orig_sandbox="" settings_file
        [ -f "$meta_file" ] && orig_sandbox=$(jq -c '.sandbox // empty' "$meta_file")
        [ -n "$orig_sandbox" ] && { cage_validate_sandbox "$orig_sandbox" "$session" || return 1; }
        settings_file=$(cage_get_session_file "$session" "settings.json")
        cage_write_session_settings "$settings_file" "$_cage_remote_control" "$orig_sandbox" || return 1

        # Re-apply the profile's system prompt (read from meta above). --append-system-prompt
        # is per-invocation, so a resume must re-pass it to keep the standing instructions.
        local sysprompt_args=()
        [ -n "$orig_sys_prompt" ] && sysprompt_args=(--append-system-prompt "$orig_sys_prompt")

        # Re-apply the session's --plugin-dir flags (per-invocation, like the prompt above)
        local plugin_args=() d
        for d in "${orig_plugin_dirs[@]}"; do plugin_args+=(--plugin-dir "$d"); done

        local resume_pid_file=$(cage_get_session_file "$session" "pid")
        cage_write_cwd_handoff "$orig_cwd"
        cage_interactive_start "$resume_pid_file"
        trap 'cage_interactive_end "$resume_pid_file"' EXIT
        trap 'cage_interactive_end "$resume_pid_file"; trap - INT; kill -INT $$' INT TERM
        # A hang-up (tab or window closed) only sets a flag, so the status
        # write and the follow below still run once claude has exited (see
        # new.sh). Never `trap '' HUP`: claude would inherit the ignore.
        _cage_hup=false
        trap '_cage_hup=true' HUP
        (cd "$orig_cwd" && claude --resume "$uuid" ${orig_model:+--model "$orig_model"} ${orig_effort:+--effort "$orig_effort"} ${orig_tools:+--allowedTools "$orig_tools"} --settings "$settings_file" "${sysprompt_args[@]}" "${plugin_args[@]}")
        local _exit_code=$?
        # Shell colors for the close menu; the pid file and the traps stay
        # until it is done (see cage_interactive_start)
        cage_interactive_colors_off
        local status_file=$(cage_get_session_file "$session" "status")
        echo "$_exit_code" > "$status_file"
        [ "$_cage_hup" = true ] && cage_event "$session_name" hang-up "claude exited $_exit_code"
        # claude's own failure wins; otherwise a housekeeping failure surfaces
        # here
        local final_rc=$_exit_code
        [ "$final_rc" -eq 0 ] && final_rc=$housekeeping_rc
        # Same close menu as a fresh session (keep, pin, name, delete), on the
        # session id Claude Code ended with (cage_follow_session). The
        # transcript was verified before launch; if it disappeared during the
        # session, or the follow failed (error printed), the menu would decide
        # on facts it cannot read, so it is skipped and everything is kept
        local close_rc followed
        if ! followed=$(cage_follow_session "$meta_file" "$orig_cwd" "$uuid"); then
            echo -e "${RED}Error:${NC} cannot tell whether Claude Code moved $session to a new session id — registry files kept, close menu skipped" >&2
            close_rc=1
        elif uuid="$followed"; cage_has_conversation "$orig_cwd" "$uuid"; then
            cage_close_session "$orig_cwd" "$uuid" "$meta_file" "$session_name" "$_cage_hup"
            close_rc=$?
        else
            echo -e "${RED}Error:${NC} transcript for $session disappeared during the session — registry files kept, close menu skipped" >&2
            close_rc=1
        fi
        trap - EXIT INT TERM HUP
        cage_interactive_end "$resume_pid_file"
        case $close_rc in
            0) cage_print_resume_hint "$session_name" ;;
            10) ;;
            *) return 1 ;;
        esac
        return $final_rc
    fi

    # Mode 2: Non-interactive with prompt
    cage_load_resume_meta "$session" "$uuid" || return 1
    uuid="$_cage_resume_uuid"
    local meta_file="$_cage_meta_file"
    local orig_name="$_cage_name" orig_cwd="$_cage_cwd" orig_profile="$_cage_profile"
    local orig_tools="$_cage_tools" orig_model="$_cage_model" orig_effort="$_cage_effort" orig_sys_prompt="$_cage_sys_prompt"
    local orig_plugin_dirs=("${_cage_plugin_dirs[@]}")
    # Canonical absolute handle (date-stable for all path lookups below); the
    # wrapper later cd's into the ensured cwd before claude --resume
    session="$orig_name"

    # Carry the parent session's sandbox (stored in meta) into the new sub-session.
    # Read shape matches the interactive path above (guarded, no error suppression).
    local orig_sandbox=""
    [ -f "$meta_file" ] && orig_sandbox=$(jq -c '.sandbox // empty' "$meta_file")
    [ -n "$orig_sandbox" ] && { cage_validate_sandbox "$orig_sandbox" "$session" || return 1; }

    # Non-fork: a background job on the EXISTING conversation — it reuses the
    # session's own registry row (no new sX-N handle; the log appends, the
    # result is overwritten by the next job). Fork: a genuinely NEW
    # conversation — it gets its own row, name, and a real uuid via
    # --session-id (claude honors it alongside --resume --fork-session).
    local job_session run_uuid claude_session_flags
    local new_session="" new_uuid=""
    if [ "$fork_mode" = true ]; then
        cage_alloc_session
        new_session="$_cage_session_name"
        new_uuid="$_cage_uuid"
        job_session="$new_session"
        run_uuid="$new_uuid"
        claude_session_flags="--resume $uuid --fork-session --session-id $new_uuid --name $new_session"
    else
        job_session="$session"
        run_uuid="$uuid"
        # No --name here: without a fork it would rename the parent conversation
        claude_session_flags="--resume $uuid"
    fi

    local log_file=$(cage_get_session_file "$job_session" "log")
    local pid_file=$(cage_get_session_file "$job_session" "pid")
    local result_file=$(cage_get_session_file "$job_session" "result.json")
    local status_file=$(cage_get_session_file "$job_session" "status")

    # Generate the per-session settings file for the run (Remote Control
    # choice and sandbox, both carried from the parent's meta). A fork whose
    # row cannot be completed leaves no placeholder behind.
    local settings_file settings_flag
    settings_file=$(cage_get_session_file "$job_session" "settings.json")
    cage_write_session_settings "$settings_file" "$_cage_remote_control" "$orig_sandbox" || {
        [ "$fork_mode" = true ] && cage_remove_session_files "$(cage_get_session_file "$job_session" "meta.json")"
        return 1
    }
    # The wrapper heredoc below is unquoted and interpolates this verbatim; the
    # settings path is under CAGE_STORAGE (no spaces) — the same invariant that
    # $claude_session_flags and $output_flags already rely on for word-splitting.
    settings_flag="--settings $settings_file"

    # Re-apply the profile's system prompt to the -p run. --append-system-prompt is
    # per-invocation and is NOT stored in the resumed transcript, so it must be re-passed
    # (same as interactive resume). The prompt may be multi-line, so it is written to a file
    # and read at wrapper runtime — only the space-free file path is interpolated.
    local sysprompt_file="" append_flag=""
    if [ -n "$orig_sys_prompt" ]; then
        sysprompt_file=$(cage_get_session_file "$job_session" "sysprompt")
        printf '%s' "$orig_sys_prompt" > "$sysprompt_file"
        append_flag="--append-system-prompt \"\$(cat '$sysprompt_file')\""
    fi

    # Re-apply the session's --plugin-dir flags (passed to the wrapper as args)
    local plugin_args=() d
    for d in "${orig_plugin_dirs[@]}"; do plugin_args+=(--plugin-dir "$d"); done

    # Build output flags
    local output_flags
    if [ "$md_mode" = true ]; then
        output_flags="--output-format text"
    else
        output_flags="$CAGE_JSON_OUTPUT_FLAGS"
    fi

    # Store metadata — forks only: a non-fork job belongs to the parent's meta
    if [ "$fork_mode" = true ]; then
        local new_meta_file=$(cage_get_session_file "$job_session" "meta.json")
        jq -n \
            --arg uuid "$new_uuid" \
            --arg name "$new_session" \
            --arg profile "$orig_profile" \
            --arg task "$prompt" \
            --arg start_time "$(date -Iseconds)" \
            --arg model "$orig_model" \
            --arg effort "$orig_effort" \
            --arg tools "$orig_tools" \
            --arg cwd "$orig_cwd" \
            --arg parent_session "$session" \
            --arg parent_uuid "$uuid" \
            --arg system_prompt "$orig_sys_prompt" \
            --argjson sandbox "${orig_sandbox:-null}" \
            --argjson remote_control "$_cage_remote_control" \
            '{uuid: $uuid, name: $name, profile: $profile, task: $task, start_time: $start_time, model: $model, effort: $effort, tools: $tools, cwd: $cwd, parent_session: $parent_session, parent_uuid: $parent_uuid, system_prompt: $system_prompt, remote_control: $remote_control}
             + (if $sandbox != null then {sandbox: $sandbox} else {} end)
             + (if ($ARGS.positional | length) > 0 then {plugin_dirs: $ARGS.positional} else {} end)' \
            --args "${orig_plugin_dirs[@]}" \
            > "$new_meta_file"
    fi

    # Atomic single-job claim: a noclobber create of the pid file closes the
    # window between cage_refuse_if_running's check and the launch below —
    # two concurrent resumes would otherwise both pass the guard and run two
    # claudes on one transcript (and truncate each other's wrapper script).
    if ! (set -o noclobber; echo $$ > "$pid_file") 2>/dev/null; then
        cage_refuse_if_running "$session" || return 1
        # pid file exists but its process is dead — take over the stale claim
        echo $$ > "$pid_file"
    fi

    # Record the job on the parent row AFTER the claim succeeds (a losing
    # concurrent invocation must not relabel the winner's job): cage status
    # shows the latest task, and the meta mtime bump keeps the row at the top
    # of the mtime-sorted list.
    if [ "$fork_mode" = false ]; then
        cage_meta_set "$meta_file" task "$prompt" || { rm -f "$pid_file"; return 1; }
    fi

    # Create wrapper script (job_session is unique here: the pid-file claim
    # above allows at most one active run per session)
    local wrapper_script="/tmp/cage_wrapper_${job_session}.sh"
    cat > "$wrapper_script" << WRAPPER_EOF
#!/bin/bash
# The task arrives as \$1 and the --plugin-dir pairs after it: interpolating
# them into this unquoted heredoc would re-parse quotes and \\\$(...) as shell
# syntax.
TASK="\$1"
shift
PLUGIN_ARGS=("\$@")
LOG_FILE="$log_file"
RESULT_FILE="$result_file"
STATUS_FILE="$status_file"
PID_FILE="$pid_file"
MD_MODE="$md_mode"
SYSPROMPT_FILE="$sysprompt_file"
# Single-quoted so the JSON schema's double quotes survive the wrapper's own
# parse; expanded unquoted below to word-split into flags (same as new.sh's
# OUTPUT_FLAGS argument). Inlining \$output_flags in the claude call instead
# makes bash strip the JSON's quotes and claude rejects the schema.
OUTPUT_FLAGS='$output_flags'

{
    echo "---"
    echo "Start: \$(date)"
    echo "PID: \$\$"
    echo "Session: $job_session"
    echo "UUID: $run_uuid"
    echo "Task: \$TASK"
    echo "---"
} >> "\$LOG_FILE"

# claude --resume resolves the transcript relative to the cwd it was recorded
# under — without this cd the background resume inherits the caller's cwd and
# finds nothing. Failure is recorded (log + status) rather than dying silently
# with a stale pid file.
cd "$orig_cwd" || {
    echo "Error: cannot cd to session cwd: $orig_cwd" >> "\$LOG_FILE"
    echo 1 > "\$STATUS_FILE"
    rm -f "\$PID_FILE"
    exit 1
}

# Headless: convert would-be permission asks to denies (see new.sh) so an
# unanswerable prompt can't hang the background resume.
export CAGE_HEADLESS=1

OUTPUT=\$(claude -p "\$TASK" \\
    $claude_session_flags \\
    --model "$orig_model" \\
    --effort "$orig_effort" \\
    --allowedTools "$orig_tools" \\
    $settings_flag \\
    $append_flag \\
    "\${PLUGIN_ARGS[@]}" \\
    \$OUTPUT_FLAGS 2>&1)
EXIT_CODE=\$?

echo "\$OUTPUT" >> "\$LOG_FILE"
if [ "\$MD_MODE" = "true" ]; then
    # Markdown goes to a sidecar .md — result.json keeps the last STRUCTURED
    # result (for a non-fork job it is the parent session's file)
    echo "\$OUTPUT" > "\${RESULT_FILE%.json}.md"
else
    echo "\$OUTPUT" > "\$RESULT_FILE"
fi
echo "\$EXIT_CODE" > "\$STATUS_FILE"

{
    echo "~~~"
    echo "Exit code: \$EXIT_CODE"
    echo "Session ended at \$(date)"
} >> "\$LOG_FILE"

rm -f "\$PID_FILE"
[ -n "\$SYSPROMPT_FILE" ] && rm -f "\$SYSPROMPT_FILE"
rm -f "\$0"
WRAPPER_EOF

    chmod +x "$wrapper_script"

    # Run in background — the prompt and plugin dirs travel as arguments,
    # never as interpolated script text
    nohup "$wrapper_script" "$prompt" "${plugin_args[@]}" < /dev/null > /dev/null 2>&1 &

    local pid=$!
    echo $pid > "$pid_file"
    disown

    if [ "$fork_mode" = true ]; then
        echo -e "${GREEN}✓${NC} Forked from: ${BOLD}$session${NC}"
        echo -e "${GREEN}✓${NC} New session: ${BOLD}$new_session${NC}"
        echo -e "${GREEN}✓${NC} UUID: ${CYAN}${new_uuid}${NC}"
    else
        echo -e "${GREEN}✓${NC} Resumed in background: ${BOLD}$session${NC}"
    fi
    echo -e "${GREEN}✓${NC} PID: ${YELLOW}$pid${NC}"
    echo -e "${GREEN}✓${NC} Log: ${CYAN}$log_file${NC}"
    echo ""
    echo -e "${BOLD}Commands:${NC}"
    echo -e "  ${BLUE}Check logs:${NC}    tail -f $log_file"
    echo -e "  ${BLUE}Read result:${NC}   cage result $job_session"
    echo -e "  ${BLUE}Kill job:${NC}      cage kill $job_session"

    if [ "$tail_mode" = true ]; then
        echo ""
        source "$CAGE_ROOT/lib/tail.sh"
        cage_tail "$job_session"
    fi
    return $housekeeping_rc
}
