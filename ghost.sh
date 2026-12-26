#!/usr/bin/env bash
# Ghost shell frontend with compiled binary

_GHOST_BIN="$(dirname "${BASH_SOURCE[0]}")/ghost"

export GHOST_CTRL_R_COMMAND="${GHOST_CTRL_R_COMMAND:-fzf --height=40% --reverse --scheme=history --tiebreak=index}"
_ghost_status_file="${GHOST_STATUS_FILE:-${XDG_STATE_HOME:-$HOME/.local/state}/ghost/cmd_status}"

_ghost_record_status() {
    local _gs=$1 _gc=$2
    [[ -z "$_gc" ]] && return 0
    command -v od >/dev/null 2>&1 || return 0
    local _dir="${_ghost_status_file%/*}"
    [[ -d "$_dir" ]] || mkdir -p "$_dir" 2>/dev/null || return 0
    local _enc
    _enc=$(printf '%s' "$_gc" | od -An -tx1 | tr -d ' \n') || return 0
    [[ -z "$_enc" ]] && return 0
    printf '%s\t%s\n' "$_gs" "$_enc" >> "$_ghost_status_file" 2>/dev/null || true
}

shopt -s autocd          # Auto-cd into directories
shopt -s cdspell         # Correct directory typos
shopt -s checkwinsize    # Update terminal dimensions
shopt -s histappend      # Append command history
shopt -s cmdhist         # Save multiline commands
shopt -s lithist         # Preserve history newlines
shopt -s direxpand       # Expand directory completion
shopt -s cdable_vars     # Allow variables as directories
shopt -s expand_aliases  # Enable aliases
shopt -s checkjobs       # Warn about running jobs
shopt -s globstar        # Enable recursive ** globbing
shopt -s nocaseglob      # Case-insensitive globbing

_ghost_try_autocd() {
    shopt -q autocd 2>/dev/null || return 1
    local op="[|&;<>()\`]"
    [[ "$1" =~ $op || "$1" == *$'\n'* ]] && return 1
    local -a w=()
    eval "w=($1)" 2>/dev/null || return 1
    (( ${#w[@]} == 1 )) || return 1
    local d="${w[0]}"
    [[ -z "$d" ]] && return 1
    [[ "$1" != *"/"* ]] && type -t "$d" >/dev/null 2>&1 && return 1
    if (cd -- "$d") &>/dev/null; then
        printf 'cd -- %s\n' "$d"
        cd -- "$d"
        return 0
    fi
    return 1
}

_ghost_run_prompt_command() {
    local _ghost_last_status=$1
    if [[ ${_GHOST_SAVED_PC_IS_ARRAY:-0} -eq 1 ]]; then
        local _ghost_hook
        for _ghost_hook in "${_GHOST_SAVED_PC[@]}"; do
            [[ "$_ghost_hook" =~ ^[[:space:]]*_ghost_readline_hook[[:space:]]*$ ]] && continue
            [[ -z "$_ghost_hook" ]] && continue
            (exit "$_ghost_last_status")
            eval "$_ghost_hook"
            _ghost_last_status=$?
        done
    elif [[ -n "${_GHOST_SAVED_PC:-}" ]]; then
        (exit "$_ghost_last_status")
        eval "$_GHOST_SAVED_PC"
        _ghost_last_status=$?
    fi
    return "$_ghost_last_status"
}

_ghost_readline_hook() {
    local _ghost_last_status=$?
    # If binary is not available or terminal not interactive, fall back to standard readline
    if ! command -v "$_GHOST_BIN" >/dev/null 2>&1 || [[ ! -t 0 || ! -t 1 || ! -r /dev/tty ]]; then
        return "$_ghost_last_status"
    fi

    if [[ -n "${_GHOST_DISABLED:-}" ]]; then
        return "$_ghost_last_status"
    fi

    # Recursion guard: prevent re-entering loop if PROMPT_COMMAND invokes this hook
    if [[ -n "${_GHOST_ACTIVE:-}" ]]; then
        return "$_ghost_last_status"
    fi
    local _GHOST_ACTIVE=1

    local hist_file="${HISTFILE:-$HOME/.bash_history}"
    local tmp_out
    if [[ -d /dev/shm && -w /dev/shm ]]; then
        tmp_out="$(mktemp /dev/shm/ghost_out_XXXXXX 2>/dev/null)" || tmp_out="$(mktemp)"
    else
        tmp_out="$(mktemp /tmp/ghost_out_XXXXXX 2>/dev/null)" || tmp_out="$(mktemp)"
    fi

    local _ghost_suppress=""

    while true; do
        if [[ -n "${_GHOST_DISABLED:-}" ]]; then
            break
        fi

        # Run prompt commands (e.g. zoxide, direnv, starship, PS1 generators)
        _ghost_run_prompt_command "$_ghost_last_status"

        # Flush current session history to disk so binary can access the latest commands
        history -a 2>/dev/null

        local prompt_expanded
        (exit "$_ghost_last_status")
        prompt_expanded="${PS1@P}"

        # Run binary with full TTY ownership
        local _ghost_names
        _ghost_names=$({ compgen -A alias; compgen -A function; } 2>/dev/null | tr '\n' ':')
        GHOST_NAMES="$_ghost_names" "$_GHOST_BIN" --prompt "$prompt_expanded" --histfile "$hist_file" --output "$tmp_out" --suppress "$_ghost_suppress" --status-file "$_ghost_status_file" </dev/tty >/dev/tty 2>/dev/tty
        local status=$?

        if (( status == 0 )) && [[ -f "$tmp_out" ]]; then
            local cmd
            cmd=$(<"$tmp_out")
            > "$tmp_out"
            if [[ -n "$cmd" ]]; then
                if [[ "$cmd" != " "* ]]; then
                    history -s "$cmd" 2>/dev/null
                    history -a 2>/dev/null
                fi
                if _ghost_try_autocd "$cmd"; then
                    _ghost_last_status=$?
                else
                    (exit "$_ghost_last_status")
                    eval "$cmd"
                    _ghost_last_status=$?
                fi
                _ghost_record_status "$_ghost_last_status" "$cmd"
                if (( _ghost_last_status == 127 )); then
                    _ghost_suppress="$cmd"
                else
                    _ghost_suppress=""
                fi
            else
                _ghost_suppress=""
            fi
        elif (( status == 1 )); then
            # Ctrl-D on empty line (EOF) -> exit shell immediately
            rm -f "$tmp_out" 2>/dev/null
            exit 0
        elif (( status == 130 )); then
            _ghost_last_status=130
            > "$tmp_out"
            continue
        else
            rm -f "$tmp_out" 2>/dev/null
            break
        fi
    done
    rm -f "$tmp_out" 2>/dev/null
    return "$_ghost_last_status"
}

# Capture original PROMPT_COMMAND once; run it ourselves so bash never double-runs it.
if [[ -z "${_GHOST_SAVED_PC_DONE:-}" ]]; then
    if [[ ${PROMPT_COMMAND+x} ]] && [[ "${PROMPT_COMMAND@a}" == *a* ]]; then
        _GHOST_SAVED_PC_IS_ARRAY=1
        _GHOST_SAVED_PC=()
        for _ghost__pc in "${PROMPT_COMMAND[@]}"; do
            [[ "$_ghost__pc" =~ ^[[:space:]]*_ghost_readline_hook[[:space:]]*$ ]] && continue
            _GHOST_SAVED_PC+=("$_ghost__pc")
        done
        unset _ghost__pc
    else
        _GHOST_SAVED_PC_IS_ARRAY=0
        _GHOST_SAVED_PC="${PROMPT_COMMAND:-}"
        _GHOST_SAVED_PC="${_GHOST_SAVED_PC//; _ghost_readline_hook/}"
        _GHOST_SAVED_PC="${_GHOST_SAVED_PC//_ghost_readline_hook; /}"
        _GHOST_SAVED_PC="${_GHOST_SAVED_PC//_ghost_readline_hook/}"
    fi
    _GHOST_SAVED_PC_DONE=1
fi
PROMPT_COMMAND=(_ghost_readline_hook)

ghost() {
    case "${1:-}" in
        off)
            unset _GHOST_DISABLED 2>/dev/null; export _GHOST_DISABLED=1
            ;;
        on)
            unset _GHOST_DISABLED
            ;;
        *)
            echo "Usage: ghost {off|on}" >&2
            return 1
            ;;
    esac
}
