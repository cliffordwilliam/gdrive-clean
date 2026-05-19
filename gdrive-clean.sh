#!/usr/bin/env bash
# gdrive-clean — Google Drive CLI for spring cleaning
# Works great interactively and with Claude Code.
#
# QUICK START:
#   1. Get a token from https://developers.google.com/oauthplayground
#      using scope: https://www.googleapis.com/auth/drive
#   2. echo "ya29.your-token" > ~/gdrive-token.txt && chmod 600 ~/gdrive-token.txt
#   3. ./gdrive-clean.sh scan --token-file ~/gdrive-token.txt
#
# COMMANDS:
#   scan                        Show storage usage and file counts by category
#   preview <category>          Show file names for a category
#   trash <category>            Move files to trash (recoverable)
#   delete <category>           Permanently delete files
#   empty-trash                 Permanently delete all files in trash
#   categories                  List available categories and their queries
#
# CATEGORIES:
#   large       videos      duplicates                <- safe to purge
#   old         bin-files   downloads                 <- review first
#
# OPTIONS:
#   --token-file <file>         Read OAuth token from file (recommended)
#   --token <token>             Pass OAuth token directly
#   --yes                       Skip confirmations (Claude Code mode)
#   --format json               Machine-readable output
#   --limit <n>                 Max files to preview (default: 20)
#   --query <drive-query>       Custom Drive search query
#   --help, -h                  Show help (works on every subcommand too)
#
# EXAMPLES (you, interactively):
#   ./gdrive-clean.sh scan --token-file ~/gdrive-token.txt
#   ./gdrive-clean.sh preview large --token-file ~/gdrive-token.txt
#   ./gdrive-clean.sh trash large --token-file ~/gdrive-token.txt
#
# EXAMPLES (Claude Code, non-interactive):
#   ./gdrive-clean.sh scan --token-file ~/gdrive-token.txt --format json
#   ./gdrive-clean.sh trash large --token-file ~/gdrive-token.txt --yes
#   ./gdrive-clean.sh delete videos --token-file ~/gdrive-token.txt --yes
#   ./gdrive-clean.sh trash --query "modifiedTime < '2023-01-01T00:00:00'" --token-file ~/gdrive-token.txt --yes

set -euo pipefail

# ── Colors (auto-disabled when output is piped) ────────────────────────────────
if [[ -t 1 ]]; then
  RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
  CYAN='\033[0;36m'; BOLD='\033[1m'; DIM='\033[2m'; RESET='\033[0m'
else
  RED=''; GREEN=''; YELLOW=''; CYAN=''; BOLD=''; DIM=''; RESET=''
fi

# ── Helpers ───────────────────────────────────────────────────────────────────
info()    { echo -e "${CYAN}→${RESET} $*" >&2; }
success() { echo -e "${GREEN}✔${RESET} $*" >&2; }
warn()    { echo -e "${YELLOW}⚠${RESET} $*" >&2; }
error()   { echo -e "${RED}✖ $*${RESET}" >&2; exit 1; }

require() {
  for cmd in "$@"; do
    command -v "$cmd" &>/dev/null || error "Required: $cmd not found. Please install it."
  done
}

urlencode() {
  python3 -c "import urllib.parse, sys; print(urllib.parse.quote(sys.argv[1]))" "$1"
}

fmt_bytes() {
  python3 -c "
import sys
b = int(sys.argv[1])
for unit in ['B','KB','MB','GB','TB']:
    if b < 1024:
        print(f'{b:.1f} {unit}')
        break
    b /= 1024
" "$1"
}

# ── Categories ────────────────────────────────────────────────────────────────
BASE_URL="https://www.googleapis.com/drive/v3"

# Note: Drive API q= cannot filter by size directly, so size-based categories
# fetch files ordered by size and filter client-side.
declare -A CATEGORY_QUERY=(
  [large]="SIZE_BASED:52428800"
  [videos]="mimeType contains 'video/' and trashed = false"
  [duplicates]="DUPLICATE_BASED"
  [old]="modifiedTime < '2023-01-01T00:00:00' and trashed = false and mimeType != 'application/vnd.google-apps.folder'"
  [bin-files]="(name contains '.dmg' or name contains '.exe' or name contains '.pkg' or name contains '.iso') and trashed = false"
  [downloads]="'root' in parents and trashed = false and mimeType != 'application/vnd.google-apps.folder'"
)

declare -A CATEGORY_DESC=(
  [large]="Files over 50 MB"
  [videos]="All video files"
  [duplicates]="Files sharing the same name"
  [old]="Files not modified since before 2023"
  [bin-files]="Installers and disk images (.dmg, .exe, .pkg, .iso)"
  [downloads]="Files sitting directly in My Drive root"
)

# ── Token ─────────────────────────────────────────────────────────────────────
TOKEN=""

load_token() {
  local token_file="${1:-}" token_val="${2:-}"
  if [[ -n "$token_val" ]]; then
    TOKEN="$token_val"
  elif [[ -n "$token_file" ]]; then
    if [[ ! -f "$token_file" ]]; then error "Token file not found: $token_file"; fi
    TOKEN=$(tr -d '[:space:]' < "$token_file")
  else
    error "No token provided.\nUse --token-file ~/gdrive-token.txt or --token TOKEN\nGet a token from: https://developers.google.com/oauthplayground\nScope: https://www.googleapis.com/auth/drive"
  fi
  if [[ -z "$TOKEN" ]]; then error "Token is empty. Check your token file."; fi
}

# ── Drive API ─────────────────────────────────────────────────────────────────
drive_get() {
  local response http_code body
  response=$(curl -s -w "\n%{http_code}" -H "Authorization: Bearer $TOKEN" "${BASE_URL}${1}")
  http_code=$(echo "$response" | tail -n1)
  body=$(echo "$response" | sed '$d')
  if [[ "$http_code" == "401" ]]; then
    error "Token expired or invalid. Get a fresh one from:\nhttps://developers.google.com/oauthplayground\nScope: https://www.googleapis.com/auth/drive"
  fi
  echo "$body"
}

drive_patch() {
  curl -sf -X PATCH \
    -H "Authorization: Bearer $TOKEN" \
    -H "Content-Type: application/json" \
    -d "$2" \
    "${BASE_URL}${1}" 2>/dev/null || true
}

drive_delete() {
  curl -sf -X DELETE \
    -H "Authorization: Bearer $TOKEN" \
    "${BASE_URL}${1}" 2>/dev/null || true
}

# Fetch all file IDs (and optionally metadata) for a given q= query.
# Handles pagination automatically.
fetch_files() {
  local query="$1" fields="${2:-files(id,name,size,mimeType,modifiedTime),nextPageToken}"
  local page_token="" all_files="[]"
  while true; do
    local url="/files?q=$(urlencode "$query")&pageSize=1000&fields=$(urlencode "$fields")"
    [[ -n "$page_token" ]] && url+="&pageToken=${page_token}"
    local response
    response=$(drive_get "$url")
    local page_files
    page_files=$(echo "$response" | jq -r '.files // []')
    all_files=$(echo "$all_files $page_files" | jq -s 'add')
    page_token=$(echo "$response" | jq -r '.nextPageToken // empty' 2>/dev/null)
    [[ -z "$page_token" ]] && break
  done
  echo "$all_files"
}

# Fetch large files (>= min_bytes) client-side since q= can't filter by size.
fetch_large_files() {
  local min_bytes="$1"
  local page_token="" all_files="[]"
  while true; do
    local url="/files?q=$(urlencode "trashed = false and mimeType != 'application/vnd.google-apps.folder'")&pageSize=1000&orderBy=quotaBytesUsed+desc&fields=$(urlencode "files(id,name,size,mimeType,modifiedTime),nextPageToken")"
    [[ -n "$page_token" ]] && url+="&pageToken=${page_token}"
    local response
    response=$(drive_get "$url")
    local page_files
    page_files=$(echo "$response" | jq --argjson min "$min_bytes" '[.files[]? | select((.size // "0" | tonumber) >= $min)]')
    # Once files drop below threshold (list is size-ordered), stop paginating
    local page_count
    page_count=$(echo "$page_files" | jq 'length')
    all_files=$(echo "$all_files $page_files" | jq -s 'add')
    local total_on_page
    total_on_page=$(echo "$response" | jq '.files | length')
    [[ "$page_count" -lt "$total_on_page" ]] && break
    page_token=$(echo "$response" | jq -r '.nextPageToken // empty' 2>/dev/null)
    [[ -z "$page_token" ]] && break
  done
  echo "$all_files"
}

# Find duplicate-named files (same name, multiple IDs).
fetch_duplicates() {
  local all_files
  all_files=$(fetch_files "trashed = false and mimeType != 'application/vnd.google-apps.folder'")
  # Group by name, keep only names that appear more than once, flatten back.
  echo "$all_files" | jq '
    group_by(.name)
    | map(select(length > 1))
    | flatten
  '
}

# ── Commands ──────────────────────────────────────────────────────────────────
cmd_scan() {
  local format="$1"
  info "Scanning Drive..."

  local about
  about=$(drive_get "/about?fields=storageQuota,user")
  local email used_bytes limit_bytes
  email=$(echo "$about" | jq -r '.user.emailAddress')
  used_bytes=$(echo "$about" | jq -r '.storageQuota.usage // "0"')
  limit_bytes=$(echo "$about" | jq -r '.storageQuota.limit // "0"')
  local used_fmt limit_fmt
  used_fmt=$(fmt_bytes "$used_bytes")
  limit_fmt=$(fmt_bytes "$limit_bytes")

  if [[ "$format" == "json" ]]; then
    local cats=()
    for cat in large videos duplicates old bin-files downloads; do
      local count=0
      case "$cat" in
        large)      count=$(fetch_large_files 52428800 | jq 'length') ;;
        duplicates) count=$(fetch_duplicates | jq 'length') ;;
        *)          count=$(fetch_files "${CATEGORY_QUERY[$cat]}" "files(id),nextPageToken" | jq 'length') ;;
      esac
      cats+=("{\"category\":\"$cat\",\"count\":$count,\"description\":\"${CATEGORY_DESC[$cat]}\"}")
    done
    local cats_json
    cats_json=$(IFS=,; echo "[${cats[*]}]")
    echo "{\"account\":\"$email\",\"used\":\"$used_fmt\",\"limit\":\"$limit_fmt\",\"categories\":$cats_json}" | jq .
  else
    echo ""
    echo -e "  ${BOLD}Account${RESET} : ${CYAN}${email}${RESET}"
    echo -e "  ${BOLD}Storage${RESET} : ${used_fmt} used of ${limit_fmt}"
    echo ""
    printf "  ${BOLD}%-14s %-8s %-40s %s${RESET}\n" "CATEGORY" "COUNT" "DESCRIPTION" "SAFETY"
    echo "  $(printf '%.0s─' {1..72})"
    for cat in large videos duplicates; do
      local count=0
      case "$cat" in
        large)      count=$(fetch_large_files 52428800 | jq 'length') ;;
        duplicates) count=$(fetch_duplicates | jq 'length') ;;
        *)          count=$(fetch_files "${CATEGORY_QUERY[$cat]}" "files(id),nextPageToken" | jq 'length') ;;
      esac
      printf "  ${CYAN}%-14s${RESET} ${YELLOW}%-8s${RESET} %-40s ${GREEN}%s${RESET}\n" \
        "$cat" "$count" "${CATEGORY_DESC[$cat]}" "safe to purge"
    done
    for cat in old bin-files downloads; do
      local count=0
      count=$(fetch_files "${CATEGORY_QUERY[$cat]}" "files(id),nextPageToken" | jq 'length')
      printf "  ${CYAN}%-14s${RESET} ${YELLOW}%-8s${RESET} %-40s ${YELLOW}%s${RESET}\n" \
        "$cat" "$count" "${CATEGORY_DESC[$cat]}" "review first"
    done
    echo ""
    echo -e "  ${DIM}Run: ./gdrive-clean.sh preview <category> --token-file ~/gdrive-token.txt${RESET}"
    echo ""
  fi
}

cmd_preview() {
  local category="$1" limit="$2" format="$3"
  info "Fetching up to ${limit} files for: ${category}..."

  local files
  case "$category" in
    large)      files=$(fetch_large_files 52428800 | jq --argjson n "$limit" '.[0:$n]') ;;
    duplicates) files=$(fetch_duplicates     | jq --argjson n "$limit" '.[0:$n]') ;;
    *)          files=$(fetch_files "${CATEGORY_QUERY[$category]}" | jq --argjson n "$limit" '.[0:$n]') ;;
  esac

  if [[ "$format" == "json" ]]; then
    echo "$files"
  else
    local count
    count=$(echo "$files" | jq 'length')
    echo ""
    echo -e "  ${BOLD}Preview: ${category}${RESET} — ${count} files shown"
    echo "  $(printf '%.0s─' {1..72})"
    echo "$files" | jq -r \
      '.[] | "  \(.modifiedTime | .[0:10])  \(.size // "—" | if . == "—" then "—      " else (. | tonumber | if . >= 1073741824 then "\(. / 1073741824 | floor)GB    " elif . >= 1048576 then "\(. / 1048576 | floor)MB    " elif . >= 1024 then "\(. / 1024 | floor)KB    " else "\(.)B     " end) end | .[0:7])  \(.name | .[0:50])"' \
      2>/dev/null
    echo ""
    echo -e "  ${DIM}Use --limit N to see more.${RESET}"
    echo ""
  fi
}

cmd_trash() {
  local category="$1" yes="$2" format="$3"
  info "Fetching files in: ${category}..."

  local files
  case "$category" in
    large)      files=$(fetch_large_files 52428800) ;;
    duplicates) files=$(fetch_duplicates) ;;
    *)          files=$(fetch_files "${CATEGORY_QUERY[$category]}") ;;
  esac
  local count
  count=$(echo "$files" | jq 'length')
  info "Found ${count} files in: ${category}"

  if [[ "$count" -eq 0 ]]; then
    success "Nothing to trash — already clean!"
    [[ "$format" != "json" ]] || echo '{"trashed":0,"category":"'"$category"'"}'
    return
  fi

  if [[ "$yes" != "true" ]]; then
    echo -e "\n  About to trash ${BOLD}${count}${RESET} files from: ${CYAN}${category}${RESET}"
    echo -e "  ${DIM}Recoverable from Drive trash${RESET}\n"
    read -rp "  Confirm? [y/N]: " confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || { warn "Skipped."; return; }
  fi

  local done_count=0
  while IFS= read -r file_id; do
    drive_patch "/files/${file_id}" '{"trashed":true}' > /dev/null
    done_count=$((done_count + 1))
    echo -ne "  ${done_count}/${count} moved to trash...\r" >&2
  done < <(echo "$files" | jq -r '.[].id')
  echo "" >&2
  success "Trashed ${done_count} files from: ${category}"
  [[ "$format" != "json" ]] || echo '{"trashed":'"$done_count"',"category":"'"$category"'"}'
}

cmd_delete() {
  local category="$1" yes="$2" format="$3"
  info "Fetching files in: ${category}..."

  local files
  case "$category" in
    large)      files=$(fetch_large_files 52428800) ;;
    duplicates) files=$(fetch_duplicates) ;;
    *)          files=$(fetch_files "${CATEGORY_QUERY[$category]}") ;;
  esac
  local count
  count=$(echo "$files" | jq 'length')
  info "Found ${count} files in: ${category}"

  if [[ "$count" -eq 0 ]]; then
    success "Nothing to delete — already clean!"
    [[ "$format" != "json" ]] || echo '{"deleted":0,"category":"'"$category"'"}'
    return
  fi

  if [[ "$yes" != "true" ]]; then
    echo -e "\n  ${RED}About to PERMANENTLY delete${RESET} ${BOLD}${count}${RESET} files from: ${CYAN}${category}${RESET}"
    warn "This CANNOT be undone.\n"
    read -rp "  Type 'yes' to confirm: " confirm
    [[ "$confirm" == "yes" ]] || { warn "Skipped."; return; }
  fi

  local done_count=0
  while IFS= read -r file_id; do
    drive_delete "/files/${file_id}"
    done_count=$((done_count + 1))
    echo -ne "  ${done_count}/${count} deleted...\r" >&2
  done < <(echo "$files" | jq -r '.[].id')
  echo "" >&2
  success "Permanently deleted ${done_count} files from: ${category}"
  [[ "$format" != "json" ]] || echo '{"deleted":'"$done_count"',"category":"'"$category"'"}'
}

cmd_empty_trash() {
  local yes="$1" format="$2"
  info "Fetching files in trash..."

  local files
  files=$(fetch_files "trashed = true" "files(id,name,size),nextPageToken")
  local count
  count=$(echo "$files" | jq 'length')
  info "Found ${count} files in trash"

  if [[ "$count" -eq 0 ]]; then
    success "Trash is already empty!"
    [[ "$format" != "json" ]] || echo '{"deleted":0}'
    return
  fi

  if [[ "$yes" != "true" ]]; then
    echo -e "\n  ${RED}About to PERMANENTLY delete${RESET} ${BOLD}${count}${RESET} files from trash"
    warn "This CANNOT be undone.\n"
    read -rp "  Type 'yes' to confirm: " confirm
    [[ "$confirm" == "yes" ]] || { warn "Skipped."; return; }
  fi

  drive_delete "/files/emptyTrash"
  success "Trash emptied — ${count} files permanently deleted"
  [[ "$format" != "json" ]] || echo '{"deleted":'"$count"'}'
}

cmd_categories() {
  local format="$1"
  if [[ "$format" == "json" ]]; then
    local items=()
    for cat in large videos duplicates old bin-files downloads; do
      local q="${CATEGORY_QUERY[$cat]}"
      items+=("{\"category\":\"$cat\",\"query\":\"$q\",\"description\":\"${CATEGORY_DESC[$cat]}\"}")
    done
    local json
    json=$(IFS=,; echo "[${items[*]}]")
    echo "$json" | jq .
  else
    echo ""
    echo -e "  ${BOLD}Safe to purge:${RESET}"
    for cat in large videos duplicates; do
      echo -e "  ${CYAN}${cat}${RESET}"
      echo -e "    ${CATEGORY_DESC[$cat]}"
      echo -e "    ${DIM}query: ${CATEGORY_QUERY[$cat]}${RESET}"
      echo ""
    done
    echo -e "  ${BOLD}Review first:${RESET}"
    for cat in old bin-files downloads; do
      echo -e "  ${CYAN}${cat}${RESET}"
      echo -e "    ${CATEGORY_DESC[$cat]}"
      echo -e "    ${DIM}query: ${CATEGORY_QUERY[$cat]}${RESET}"
      echo ""
    done
  fi
}

# ── Help ──────────────────────────────────────────────────────────────────────
show_help() {
  case "${1:-}" in
    scan)
      echo "Usage: ./gdrive-clean.sh scan [options]"
      echo ""
      echo "Show storage usage and file counts by category. Run this first."
      echo ""
      echo "Options:"
      echo "  --token-file <file>   Token file path"
      echo "  --token <token>       Token string"
      echo "  --format json         JSON output"
      ;;
    preview)
      echo "Usage: ./gdrive-clean.sh preview <category> [options]"
      echo ""
      echo "Show file names and sizes before acting. Use this before trash or delete."
      echo ""
      echo "Options:"
      echo "  --token-file <file>   Token file path"
      echo "  --limit <n>           How many to show (default: 20)"
      echo "  --query <q>           Custom Drive search query"
      echo "  --format json         JSON output"
      ;;
    trash)
      echo "Usage: ./gdrive-clean.sh trash <category> [options]"
      echo ""
      echo "Move files to Drive trash. Recoverable until trash is emptied."
      echo ""
      echo "Options:"
      echo "  --token-file <file>   Token file path"
      echo "  --yes                 Skip confirmation (Claude Code mode)"
      echo "  --query <q>           Custom Drive search query"
      echo "  --format json         JSON output"
      ;;
    delete)
      echo "Usage: ./gdrive-clean.sh delete <category> [options]"
      echo ""
      echo "Permanently delete files. Cannot be undone."
      echo ""
      echo "Options:"
      echo "  --token-file <file>   Token file path"
      echo "  --yes                 Skip confirmation (Claude Code mode)"
      echo "  --query <q>           Custom Drive search query"
      echo "  --format json         JSON output"
      ;;
    empty-trash)
      echo "Usage: ./gdrive-clean.sh empty-trash [options]"
      echo ""
      echo "Permanently delete everything in Drive trash."
      echo ""
      echo "Options:"
      echo "  --token-file <file>   Token file path"
      echo "  --yes                 Skip confirmation (Claude Code mode)"
      echo "  --format json         JSON output"
      ;;
    categories)
      echo "Usage: ./gdrive-clean.sh categories [--format json]"
      echo ""
      echo "List all categories and their underlying Drive search queries."
      ;;
    *)
      cat <<EOF

  gdrive-clean — Google Drive CLI for spring cleaning

  Usage: ./gdrive-clean.sh <command> [category] [options]

  Commands:
    scan                     Show storage and file counts by category
    preview <category>       Show file names/sizes before acting
    trash <category>         Move to trash (recoverable)
    delete <category>        Permanently delete (cannot undo)
    empty-trash              Permanently empty Drive trash
    categories               List categories + their search queries

  Categories:
    large        videos       duplicates    ← safe to purge
    old          bin-files    downloads     ← review first

  Options:
    --token-file <file>      Read token from file (recommended)
    --token <token>          Pass token directly
    --yes                    Skip confirmations (Claude Code mode)
    --format json            Machine-readable JSON output
    --limit <n>              Preview limit (default: 20)
    --query <drive-query>    Custom Drive search query
    --help, -h               Help (works on every subcommand)

  Examples:
    ./gdrive-clean.sh scan --token-file ~/gdrive-token.txt
    ./gdrive-clean.sh preview large --token-file ~/gdrive-token.txt
    ./gdrive-clean.sh trash large --token-file ~/gdrive-token.txt
    ./gdrive-clean.sh trash large --token-file ~/gdrive-token.txt --yes
    ./gdrive-clean.sh delete videos --token-file ~/gdrive-token.txt --yes
    ./gdrive-clean.sh trash --query "modifiedTime < '2023-01-01T00:00:00'" --token-file ~/gdrive-token.txt --yes
    ./gdrive-clean.sh scan --token-file ~/gdrive-token.txt --format json

  Token:
    Get one from https://developers.google.com/oauthplayground
    Scope: https://www.googleapis.com/auth/drive
    Save:  echo "ya29.token" > ~/gdrive-token.txt && chmod 600 ~/gdrive-token.txt

EOF
      ;;
  esac
}

# ── Argument parsing ──────────────────────────────────────────────────────────
require curl jq python3

COMMAND="${1:-}"
[[ -z "$COMMAND" || "$COMMAND" == "--help" || "$COMMAND" == "-h" ]] && { show_help; exit 0; }
shift || true

CATEGORY=""
TOKEN_FILE=""
TOKEN_VAL=""
YES=false
FORMAT="human"
LIMIT=20
CUSTOM_QUERY=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --help|-h)     show_help "$COMMAND"; exit 0 ;;
    --token-file)  TOKEN_FILE="$2"; shift 2 ;;
    --token)       TOKEN_VAL="$2"; shift 2 ;;
    --yes)         YES=true; shift ;;
    --format)      FORMAT="$2"; shift 2 ;;
    --limit)       LIMIT="$2"; shift 2 ;;
    --query)       CUSTOM_QUERY="$2"; shift 2 ;;
    --*)           error "Unknown option: $1. Run: ./gdrive-clean.sh --help" ;;
    *)             [[ -z "$CATEGORY" ]] && CATEGORY="$1"; shift ;;
  esac
done

resolve_category() {
  if [[ -n "$CUSTOM_QUERY" ]]; then
    echo "custom"
  elif [[ -n "$CATEGORY" ]]; then
    [[ -z "${CATEGORY_QUERY[$CATEGORY]+x}" ]] && \
      error "Unknown category: '$CATEGORY'\nRun: ./gdrive-clean.sh categories"
    echo "$CATEGORY"
  else
    error "No category or --query given.\nRun: ./gdrive-clean.sh --help"
  fi
}

# For custom queries, inject into the CATEGORY_QUERY map so fetch_files picks it up.
inject_custom_query() {
  if [[ -n "$CUSTOM_QUERY" ]]; then
    CATEGORY_QUERY[custom]="$CUSTOM_QUERY"
    CATEGORY_DESC[custom]="Custom query"
  fi
}

# ── Dispatch ──────────────────────────────────────────────────────────────────
case "$COMMAND" in
  scan)
    load_token "$TOKEN_FILE" "$TOKEN_VAL"
    cmd_scan "$FORMAT"
    ;;
  preview)
    inject_custom_query
    load_token "$TOKEN_FILE" "$TOKEN_VAL"
    cmd_preview "$(resolve_category)" "$LIMIT" "$FORMAT"
    ;;
  trash)
    inject_custom_query
    load_token "$TOKEN_FILE" "$TOKEN_VAL"
    cmd_trash "$(resolve_category)" "$YES" "$FORMAT"
    ;;
  delete)
    inject_custom_query
    load_token "$TOKEN_FILE" "$TOKEN_VAL"
    cmd_delete "$(resolve_category)" "$YES" "$FORMAT"
    ;;
  empty-trash)
    load_token "$TOKEN_FILE" "$TOKEN_VAL"
    cmd_empty_trash "$YES" "$FORMAT"
    ;;
  categories)
    cmd_categories "$FORMAT"
    ;;
  *)
    error "Unknown command: '$COMMAND'\nRun: ./gdrive-clean.sh --help"
    ;;
esac
