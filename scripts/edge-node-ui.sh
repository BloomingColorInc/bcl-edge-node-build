#!/usr/bin/env bash

: "${EDGE_NODE_OPS_DASHBOARD_CLEAR:=1}"
: "${EDGE_NODE_OPS_PANEL_SPACING_LINES:=1}"

ui_use_color() {
  [[ -z "${NO_COLOR:-}" ]] || return 1

  case "${TERM:-}" in
    ""|dumb) return 1 ;;
  esac

  [[ -t 1 || -w /dev/tty ]]
}

ui_color_code() {
  case "${1:-}" in
    blue) echo "34" ;;
    cyan) echo "36" ;;
    green) echo "32" ;;
    magenta) echo "35" ;;
    red) echo "31" ;;
    yellow) echo "33" ;;
    white) echo "37" ;;
    bright_blue) echo "94" ;;
    bright_cyan) echo "96" ;;
    bright_green) echo "92" ;;
    bright_magenta) echo "95" ;;
    bright_red) echo "91" ;;
    bright_yellow) echo "93" ;;
    bright_white) echo "97" ;;
    *) echo "" ;;
  esac
}

ui_style() {
  local text="$1" color="${2:-}" bold="${3:-0}" code=""

  if ! ui_use_color || [[ -z "${color}" ]]; then
    printf "%s" "${text}"
    return 0
  fi

  code="$(ui_color_code "${color}")"
  if [[ -z "${code}" ]]; then
    printf "%s" "${text}"
    return 0
  fi

  if [[ "${bold}" == "1" ]]; then
    printf '\033[1;%sm%s\033[0m' "${code}" "${text}"
  else
    printf '\033[%sm%s\033[0m' "${code}" "${text}"
  fi
}

ui_menu_item() {
  local number="$1" label="$2"
  printf '%3s %s' "${number})" "$label"
}

ui_dimmer_color() {
  case "${1:-}" in
    bright_blue) echo "blue" ;;
    bright_cyan) echo "cyan" ;;
    bright_green) echo "green" ;;
    bright_magenta) echo "magenta" ;;
    bright_red) echo "red" ;;
    bright_yellow) echo "yellow" ;;
    bright_white) echo "white" ;;
    *) echo "${1:-white}" ;;
  esac
}

ui_clear() {
  if [[ "${EDGE_NODE_OPS_DASHBOARD_CLEAR}" == "1" ]]; then
    if [[ -w /dev/tty ]]; then
      tput clear >/dev/tty 2>/dev/null || printf '\033[2J\033[H' >/dev/tty
    elif [[ -t 1 ]]; then
      tput clear 2>/dev/null || printf '\033[2J\033[H'
    fi
  fi

  if [[ -n "${EDGE_NODE_ACTION_TITLE:-}" ]]; then
    ui_panel_compact "BloomingEdge Node Operations" "bright_magenta" "Action: ${EDGE_NODE_ACTION_TITLE}"
  fi
}

ui_action_header() {
  EDGE_NODE_ACTION_TITLE="$1"
  ui_clear
}

ui_terminal_width() {
  local cols=""
  cols="$(tput cols 2>/dev/null || echo 96)"
  [[ "${cols}" =~ ^[0-9]+$ ]] || cols=96
  (( cols < 72 )) && cols=72
  (( cols > 132 )) && cols=132
  printf "%s" "${cols}"
}

ui_repeat() {
  local char="$1" count="$2" buffer=""
  (( count > 0 )) || { printf ""; return 0; }
  printf -v buffer '%*s' "${count}" ''
  printf "%s" "${buffer// /${char}}"
}

ui_truncate() {
  local text="$1" width="$2"
  (( width > 0 )) || { printf ""; return 0; }

  if (( ${#text} <= width )); then
    printf "%s" "${text}"
    return 0
  fi

  if (( width == 1 )); then
    printf "%s" "${text:0:1}"
    return 0
  fi

  printf "%s..." "${text:0:$((width - 3))}"
}

ui_pad_right() {
  local text="$1" width="$2" pad_len=0
  local text_len="${#text}"

  if (( text_len >= width )); then
    printf "%s" "${text}"
    return 0
  fi

  pad_len=$((width - text_len))
  printf "%s%s" "${text}" "$(ui_repeat " " "${pad_len}")"
}

ui_panel_spacing() {
  local lines="${EDGE_NODE_OPS_PANEL_SPACING_LINES:-1}"
  [[ "${lines}" =~ ^[0-9]+$ ]] || lines=1

  while (( lines > 0 )); do
    echo
    lines=$((lines - 1))
  done
}

if [[ "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" =~ [Uu][Tt][Ff]-?8 ]]; then
  UI_BOX_TL="╭"
  UI_BOX_TR="╮"
  UI_BOX_BL="╰"
  UI_BOX_BR="╯"
  UI_BOX_H="─"
  UI_BOX_V="│"
else
  UI_BOX_TL="+"
  UI_BOX_TR="+"
  UI_BOX_BL="+"
  UI_BOX_BR="+"
  UI_BOX_H="-"
  UI_BOX_V="|"
fi

ui_panel() {
  local title="$1" accent="${2:-bright_magenta}"
  shift 2
  local -a lines=("$@")
  local width="" inner_width="" frame_width="" title_text="" title_len="" horizontal=""
  local top="" bottom="" wrapped="" left_border="" right_border="" padded=""

  width="$(ui_terminal_width)"
  inner_width=$((width - 4))
  (( inner_width < 24 )) && inner_width=24
  frame_width=$((inner_width + 2))

  title_text="$(ui_truncate " ${title} " "${frame_width}")"
  title_len="${#title_text}"
  horizontal="$(ui_repeat "${UI_BOX_H}" "$((frame_width - title_len))")"
  top="${UI_BOX_TL}${title_text}${horizontal}${UI_BOX_TR}"
  printf "%s\n" "$(ui_style "${top}" "${accent}" 1)"

  left_border="$(ui_style "${UI_BOX_V}" "${accent}")"
  right_border="${left_border}"

  if (( ${#lines[@]} == 0 )); then
    lines=("")
  fi

  for line in "${lines[@]}"; do
    if [[ -z "${line}" ]]; then
      printf "%s %s %s\n" "${left_border}" "$(ui_repeat " " "${inner_width}")" "${right_border}"
      continue
    fi

    while IFS= read -r wrapped; do
      if (( ${#wrapped} > inner_width )); then
        wrapped="$(ui_truncate "${wrapped}" "${inner_width}")"
      fi
      padded="$(ui_pad_right "${wrapped}" "${inner_width}")"
      printf "%s %s %s\n" "${left_border}" "${padded}" "${right_border}"
    done < <(fold -s -w "${inner_width}" <<<"${line}")
  done

  bottom="${UI_BOX_BL}$(ui_repeat "${UI_BOX_H}" "${frame_width}")${UI_BOX_BR}"
  printf "%s\n" "$(ui_style "${bottom}" "${accent}" 1)"
  ui_panel_spacing
}

ui_panel_compact() {
  local spacing_lines="${EDGE_NODE_OPS_PANEL_SPACING_LINES:-1}"
  EDGE_NODE_OPS_PANEL_SPACING_LINES=0
  ui_panel "$@"
  EDGE_NODE_OPS_PANEL_SPACING_LINES="${spacing_lines}"
}

ui_panel_with_corner() {
  local title="$1" corner_text_raw="$2" accent="${3:-bright_magenta}"
  shift 3
  local -a lines=("$@")
  local width="" inner_width="" frame_width="" title_text="" corner_text="" horizontal=""
  local bottom="" wrapped="" left_border="" right_border="" padded=""
  local title_len=0 corner_len=0 title_room=0 horizontal_len=0 corner_color=""

  width="$(ui_terminal_width)"
  inner_width=$((width - 4))
  (( inner_width < 24 )) && inner_width=24
  frame_width=$((inner_width + 2))

  title_text=" ${title} "
  corner_text=" ${corner_text_raw} "

  if (( ${#corner_text} > frame_width - 1 )); then
    corner_text="$(ui_truncate "${corner_text}" "$((frame_width - 1))")"
  fi

  corner_len=${#corner_text}
  title_room=$((frame_width - corner_len))
  (( title_room < 1 )) && title_room=1
  title_text="$(ui_truncate "${title_text}" "${title_room}")"

  title_len=${#title_text}
  horizontal_len=$((frame_width - title_len - corner_len))
  (( horizontal_len < 0 )) && horizontal_len=0
  horizontal="$(ui_repeat "${UI_BOX_H}" "${horizontal_len}")"

  corner_color="$(ui_dimmer_color "${accent}")"
  printf "%s%s%s\n" \
    "$(ui_style "${UI_BOX_TL}${title_text}${horizontal}" "${accent}" 1)" \
    "$(ui_style "${corner_text}" "${corner_color}")" \
    "$(ui_style "${UI_BOX_TR}" "${accent}" 1)"

  left_border="$(ui_style "${UI_BOX_V}" "${accent}")"
  right_border="${left_border}"

  if (( ${#lines[@]} == 0 )); then
    lines=("")
  fi

  for line in "${lines[@]}"; do
    if [[ -z "${line}" ]]; then
      printf "%s %s %s\n" "${left_border}" "$(ui_repeat " " "${inner_width}")" "${right_border}"
      continue
    fi

    while IFS= read -r wrapped; do
      if (( ${#wrapped} > inner_width )); then
        wrapped="$(ui_truncate "${wrapped}" "${inner_width}")"
      fi
      padded="$(ui_pad_right "${wrapped}" "${inner_width}")"
      printf "%s %s %s\n" "${left_border}" "${padded}" "${right_border}"
    done < <(fold -s -w "${inner_width}" <<<"${line}")
  done

  bottom="${UI_BOX_BL}$(ui_repeat "${UI_BOX_H}" "${frame_width}")${UI_BOX_BR}"
  printf "%s\n" "$(ui_style "${bottom}" "${accent}" 1)"
  ui_panel_spacing
}

ui_nav_panel_full() {
  echo
  ui_panel "Navigation" "bright_magenta" \
    "b) Back" \
    "m) Main (h: Home)" \
    "q) Quit"
}
