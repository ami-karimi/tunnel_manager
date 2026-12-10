#!/usr/bin/env bash
# ==============================================================================
# Arta V2Ray Traffic Gateway - terminal UI helpers (whiptail with plain fallback)
# All menu entries use the "tag|item|description" form.
# ==============================================================================

ARTA_BACKTITLE="Arta V2Ray Traffic Gateway v${ARTA_VERSION}"
ARTA_UI_WIDTH="${ARTA_UI_WIDTH:-78}"
ARTA_UI_HEIGHT="${ARTA_UI_HEIGHT:-24}"
ARTA_UI_BOX_H="${ARTA_UI_BOX_H:-16}"

ui_tty_ok() { [[ -t 0 && -t 1 ]] && [[ "${TERM:-dumb}" != "dumb" ]]; }

ui_whiptail() {
    arta_cmd_exists whiptail && ui_tty_ok && [[ "${ARTA_NONINTERACTIVE:-0}" != "1" ]]
}

ui_msgbox() {
    local title="$1" text="$2"
    if ui_whiptail; then
        whiptail --backtitle "$ARTA_BACKTITLE" --title "$title" --msgbox "$text" "$ARTA_UI_BOX_H" "$ARTA_UI_WIDTH" 3>&1 1>&2 2>&3
        return 0
    fi
    printf '\n== %s ==\n%s\n' "$title" "$text"
    [[ "${ARTA_NONINTERACTIVE:-0}" == "1" || ! -t 0 ]] || arta_pause
}

ui_yesno() {
    local title="$1" text="$2" default="${3:-yes}"
    if ui_whiptail; then
        local -a extra=()
        [[ "$default" == "no" ]] && extra=(--defaultno)
        whiptail --backtitle "$ARTA_BACKTITLE" --title "$title" "${extra[@]}" --yesno "$text" "$ARTA_UI_BOX_H" "$ARTA_UI_WIDTH" 3>&1 1>&2 2>&3
        return $?
    fi
    arta_confirm "$text" "$([[ "$default" == "yes" ]] && echo y || echo n)"
}

ui_inputbox() {
    local title="$1" text="$2" default="${3:-}" value
    if ui_whiptail; then
        value="$(whiptail --backtitle "$ARTA_BACKTITLE" --title "$title" --inputbox "$text" 12 "$ARTA_UI_WIDTH" "$default" 3>&1 1>&2 2>&3)" || return 1
        printf '%s' "$value"
        return 0
    fi
    printf '%s' "$(arta_prompt "$text" "$default")"
}

ui_passwordbox() {
    local title="$1" text="$2" value
    if ui_whiptail; then
        value="$(whiptail --backtitle "$ARTA_BACKTITLE" --title "$title" --passwordbox "$text" 12 "$ARTA_UI_WIDTH" 3>&1 1>&2 2>&3)" || return 1
        printf '%s' "$value"
        return 0
    fi
    printf '%s' "$(arta_prompt_secret "$text")"
}

# ui_menu <title> <text> [entries...]; echoes the selected tag.
ui_menu() {
    local title="$1" text="$2"; shift 2
    local -a entries=("$@") wt=()
    local entry tag item desc choice
    if ui_whiptail; then
        for entry in "${entries[@]}"; do
            IFS='|' read -r tag item desc <<<"$entry"
            wt+=("$tag" "$item" "$desc")
        done
        choice="$(whiptail --backtitle "$ARTA_BACKTITLE" --title "$title" --menu "$text" \
            "$ARTA_UI_HEIGHT" "$ARTA_UI_WIDTH" $((ARTA_UI_HEIGHT - 6)) "${wt[@]}" 3>&1 1>&2 2>&3)" || return 1
        printf '%s' "$choice"
        return 0
    fi
    printf '\n%s\n%s\n' "$title" "$text" >&2
    for entry in "${entries[@]}"; do
        IFS='|' read -r tag item desc <<<"$entry"
        if [[ -n "$desc" ]]; then
            printf '  %s) %s - %s\n' "$tag" "$item" "$desc" >&2
        else
            printf '  %s) %s\n' "$tag" "$item" >&2
        fi
    done
    printf 'Select: ' >&2
    read -r choice || return 1
    for entry in "${entries[@]}"; do
        IFS='|' read -r tag item desc <<<"$entry"
        if [[ "$choice" == "$tag" ]]; then printf '%s' "$choice"; return 0; fi
    done
    arta_err "Invalid selection: $choice"
    return 1
}

# ui_checklist <title> <text> [entries "tag|item|on|off"...]; echoes selected tags.
ui_checklist() {
    local title="$1" text="$2"; shift 2
    local -a entries=("$@") wt=()
    local entry tag item state out
    if ! ui_whiptail; then
        arta_err "Checklist needs whiptail/dialog"
        return 1
    fi
    for entry in "${entries[@]}"; do
        IFS='|' read -r tag item state <<<"$entry"
        wt+=("$tag" "$item" "${state:-off}")
    done
    out="$(whiptail --backtitle "$ARTA_BACKTITLE" --title "$title" --checklist "$text" \
        "$ARTA_UI_HEIGHT" "$ARTA_UI_WIDTH" $((ARTA_UI_HEIGHT - 6)) "${wt[@]}" 3>&1 1>&2 2>&3)" || return 1
    out="${out//\"/}"
    printf '%s' "$out"
}

ui_textbox() {
    local title="$1" file="$2"
    if ui_whiptail; then
        whiptail --backtitle "$ARTA_BACKTITLE" --title "$title" --scrolltext --textbox "$file" "$ARTA_UI_HEIGHT" "$ARTA_UI_WIDTH" 3>&1 1>&2 2>&3
        return 0
    fi
    printf '\n== %s ==\n' "$title"
    cat "$file"
    [[ "${ARTA_NONINTERACTIVE:-0}" == "1" ]] || arta_pause
}

ui_confirm_summary() {
    local title="$1"; shift
    local l
    printf '\n%s\n' "$(printf '='%.0s {1..62})"
    printf '%s\n' "$title"
    printf '%s\n' "$(printf '-'%.0s {1..62})"
    for l in "$@"; do printf '  %s\n' "$l"; done
    printf '%s\n\n' "$(printf '='%.0s {1..62})"
    ui_yesno "Confirm" "Apply the changes shown above?" yes
}

ui_header() {
    [[ "${ARTA_QUIET}" == "1" ]] && return 0
    printf '\n%s\n' "$(printf '='%.0s {1..62})"
    printf '  %s\n' "$1"
    printf '%s\n' "$(printf '='%.0s {1..62})"
}

ui_section() {
    [[ "${ARTA_QUIET}" == "1" ]] && return 0
    printf '\n%s\n' "$1"
    printf '%s\n' "$(printf '-'%.0s {1..62})"
}

:
