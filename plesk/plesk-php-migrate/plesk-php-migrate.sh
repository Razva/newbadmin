#!/usr/bin/env bash
# Migrate Plesk websites between PHP versions, preserving handler type.
# Linux / Bash 4+. Run as root. No direct writes to the Plesk database.
set -euo pipefail
export LC_ALL=C
umask 077

usage() {
  cat <<'HELP'
Usage:
  plesk-php-migrate.sh                         Interactive version selection
  plesk-php-migrate.sh --from 7.4 --to 8.3       Preview, then confirm
  plesk-php-migrate.sh --from 7.4 --to 8.3 --dry-run
  plesk-php-migrate.sh --from 7.4 --to 8.3 --limit 1
  plesk-php-migrate.sh --from 7.4 --to 8.3 --exclude /root/exclude.txt
  plesk-php-migrate.sh --rollback /root/plesk-php-migrations/RUN/plan.tsv
  plesk-php-migrate.sh --rollback /path/to/plan.tsv --dry-run

Only hosted sites with PHP enabled are considered. Handler types are preserved;
ambiguous or unavailable mappings are skipped. The target must be registered
and enabled. Exclusions: one exact domain per line, # comments allowed.
--limit selects the first N eligible sites in alphabetical order.
No domain changes occur without typing APPLY (or ROLLBACK).
Keep the whole migration log directory for rollback (plan.tsv and attempted.tsv).
HELP
}
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
from='' to='' exclude='' rollback='' limit=0 dry=0
while (($#)); do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --from|--to|--exclude|--limit|--rollback)
      (($# >= 2)) || die "$1 requires an argument"
      case "$1" in
        --from) from=$2 ;; --to) to=$2 ;; --exclude) exclude=$2 ;;
        --limit) limit=$2 ;; --rollback) rollback=$2 ;;
      esac; shift 2 ;;
    --dry-run) dry=1; shift ;;
    *) die "Unknown option: $1" ;;
  esac
done
[[ $EUID -eq 0 ]] || die 'Run as root.'
command -v plesk >/dev/null || die 'Plesk CLI not found.'
command -v flock >/dev/null || die 'flock not found.'
[[ $limit =~ ^(0|[1-9][0-9]{0,8})$ ]] || die '--limit must be a non-negative integer.'
[[ -z $rollback || ( -z $from && -z $to && -z $exclude && $limit == 0 ) ]] || die 'Use --rollback separately from migration options.'
exec 9>/run/plesk-php-migrate.lock
flock -n 9 || die 'Another migration is running.'
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Parse the documented plain-text handler list. Locate the major.minor column
# followed by a handler type instead of assuming a fixed display-name width.
plesk bin php_handler --list > "$work/handlers.raw" || die 'Cannot list handlers.'
awk '
  $NF == "enabled" || $NF == "disabled" {
    for (i=3; i<NF; i++) {
      if ($i ~ /^[0-9]+\.[0-9]+$/ && $(i+1) ~ /^(cgi|fastcgi|fpm|module|fpm-dedicated|dedicated-fpm|isapi)$/) {
        t=$(i+1)
        if (t=="fpm" && $1 ~ /-dedicated$/) t="fpm-dedicated"
        if (t=="dedicated-fpm") t="fpm-dedicated"
        print $1 "\t" $i "\t" t "\t" $NF
        break
      }
    }
  }' "$work/handlers.raw" > "$work/handlers.tsv"
[[ -s $work/handlers.tsv ]] || die 'Unrecognized PHP handler listing; run plesk bin php_handler --list manually.'
declare -A vers=() kind=() status=() counts=() excluded=()
while IFS=$'\t' read -r id version type state; do
  [[ $id =~ ^[A-Za-z0-9_.:-]+$ && $id != -* ]] || continue
  vers[$id]=$version; kind[$id]=$type; status[$id]=$state
done < "$work/handlers.tsv"

# Read-only query: domain, assigned handler, and explicitly stored nginx mode.
# If Plesk has no explicit nginx setting, do not invent one.
query_base="SELECT d.name, COALESCE(NULLIF(h.php_handler_id,''),'UNASSIGNED'),
COALESCE(NULLIF(w.value,''),'unset')
FROM domains d JOIN hosting h ON h.dom_id=d.id
LEFT JOIN dom_param dp ON dp.dom_id=d.id AND dp.param='webServerSettingsId'
LEFT JOIN WebServerSettingsParameters w ON w.webServerSettingsId=dp.val AND w.name='nginxServePhp'
WHERE d.htype='vrt_hst' AND h.php='true'"
query() { plesk db -sNe "$1"; }
query "$query_base ORDER BY d.name" > "$work/sites.tsv" || die 'Cannot read hosted PHP sites from Plesk.'
# Reject ambiguous rows rather than changing a site twice.
awk -F '\t' 'NF!=3 || seen[$1]++ {bad=1} END {exit bad}' "$work/sites.tsv" || die 'Unexpected or duplicate Plesk site records.'
valid_domain() { [[ $1 =~ ^[A-Za-z0-9_][A-Za-z0-9._-]*$ ]]; }
valid_mode() { [[ $1 == true || $1 == false || $1 == unset ]]; }
known() { [[ -n ${vers[$1]+x} ]]; }
enabled() { [[ ${status[$1]:-} == enabled ]]; }

while IFS=$'\t' read -r domain id mode; do
  [[ -n $domain && -n $id ]] || continue
  if known "$id"; then
    v=${vers[$id]}; counts[$v]=$(( ${counts[$v]:-0} + 1 ))
  else
    printf 'WARNING: %s has an unrecognized handler %s; it will not be changed.\n' "$domain" "$id" >&2
  fi
done < "$work/sites.tsv"

# Show useful versions and their domain counts.
if [[ -z $rollback ]]; then
  printf '\n%-12s %10s %15s\n' 'PHP version' 'Sites' 'Enabled handlers'
  while IFS= read -r v; do
    n=0
    for id in "${!vers[@]}"; do
      if [[ ${vers[$id]} == "$v" ]] && enabled "$id"; then n=$((n+1)); fi
    done
    printf '%-12s %10d %15d\n' "$v" "${counts[$v]:-0}" "$n"
  done < <(printf '%s\n' "${vers[@]}" | sort -Vu)
  printf '\n'
  if [[ -z $from ]]; then read -r -p 'Move FROM PHP version (e.g. 7.4): ' from || die 'No input.'; fi
  if [[ -z $to ]]; then read -r -p 'Move TO PHP version (e.g. 8.3): ' to || die 'No input.'; fi
  [[ $from =~ ^[0-9]+\.[0-9]+$ && $to =~ ^[0-9]+\.[0-9]+$ ]] || die 'Enter versions as major.minor.'
  [[ $from != "$to" ]] || die 'Source and target versions are identical.'
  if [[ -n $exclude ]]; then
    [[ -r $exclude ]] || die "Cannot read exclusion file: $exclude"
    while IFS= read -r line || [[ -n $line ]]; do
      line=${line%%#*}; line=${line//[[:space:]]/}
      [[ -n $line ]] || continue
      valid_domain "$line" || die "Invalid exclusion: $line"
      excluded[$line]=1
    done < "$exclude"
  fi
  # Map each source handler only to a target of the same type. Prefer an
  # exact Plesk family/suffix match; otherwise accept only a unique candidate.
  declare -A mapping=()
  for id in "${!vers[@]}"; do
    [[ ${vers[$id]} == "$from" ]] || continue
    if ! enabled "$id"; then
      printf 'SKIP handler %s: source is disabled; rollback would not be reliable.\n' "$id"
      continue
    fi
    target=''
    oldprefix="plesk-php${from//./}-"
    if [[ $id == "$oldprefix"* ]]; then
      preferred="plesk-php${to//./}-${id#"$oldprefix"}"
      if known "$preferred" && enabled "$preferred" && [[ ${vers[$preferred]} == "$to" && ${kind[$preferred]} == "${kind[$id]}" ]]; then target=$preferred; fi
    fi
    if [[ -z $target ]]; then
      candidates=()
      for candidate in "${!vers[@]}"; do
        if enabled "$candidate" && [[ ${vers[$candidate]} == "$to" && ${kind[$candidate]} == "${kind[$id]}" ]]; then candidates+=("$candidate"); fi
      done
      if ((${#candidates[@]} == 1)); then target=${candidates[0]}; fi
      if [[ -z $target ]]; then
        printf 'SKIP handler %s: no unique enabled %s target (%s).\n' "$id" "${kind[$id]}" "${candidates[*]:-none}"
        continue
      fi
    fi
    mapping[$id]=$target
    printf 'Mapping: %s -> %s\n' "$id" "$target"
  done
  printf '\n'
  count=0
  while IFS=$'\t' read -r domain id mode; do
    [[ -n $domain && -n $id ]] || continue
    [[ ${vers[$id]:-} == "$from" ]] || continue
    if [[ -n ${excluded[$domain]+x} ]]; then printf 'SKIP %s: excluded\n' "$domain"; continue; fi
    if ! valid_domain "$domain" || ! valid_mode "$mode"; then printf 'SKIP %s: unrecognized domain or nginx setting\n' "$domain"; continue; fi
    target=${mapping[$id]:-}
    if [[ -z $target ]]; then printf 'SKIP %s: no safe handler mapping\n' "$domain"; continue; fi
    if [[ $limit != 0 && $count -ge $limit ]]; then continue; fi
    printf '%s\t%s\t%s\t%s\n' "$domain" "$id" "$target" "$mode" >> "$work/plan"
    count=$((count+1))
  done < "$work/sites.tsv"
  action=APPLY
else
  [[ -r $rollback ]] || die "Cannot read plan: $rollback"
  IFS= read -r header < "$rollback" || die 'Empty rollback plan.'
  [[ $header == "# host=$(hostname)" ]] || die 'Rollback plan is not from this host (or hostname changed).'
  # Reverse only rows actually attempted, never unattempted plan entries.
  attempts=$(dirname -- "$rollback")/attempted.tsv
  [[ -r $attempts ]] || die 'Missing attempted.tsv next to rollback plan; keep the full run directory.'
  awk -F '\t' 'FILENAME==ARGV[1] {if(NF!=4 || tried[$0]++) exit 1; total++; next}
    FNR>1 {if(NF!=4 || seen[$1]++) exit 1; if($0 in tried) {matched++; print $1 "\t" $3 "\t" $2 "\t" $4}}
    END {if(matched+0 != total+0) exit 1}' "$attempts" "$rollback" > "$work/plan" || die 'Invalid rollback plan or attempt log.' 
  action=ROLLBACK
fi
[[ -s $work/plan ]] || { echo 'No eligible sites. Nothing changed.'; exit 0; }
# Validate the complete plan before making changes, including rollback input.
while IFS=$'\t' read -r domain old new mode; do
  valid_domain "$domain" && valid_mode "$mode" || die "Invalid plan row for $domain"
  [[ $old =~ ^[A-Za-z0-9_.:-]+$ && $new =~ ^[A-Za-z0-9_.:-]+$ && $old != -* && $new != -* ]] || die "Invalid handler ID for $domain"
  known "$old" && known "$new" && enabled "$new" || die "Handler unavailable or disabled for $domain: $old -> $new"
  [[ ${kind[$old]} == "${kind[$new]}" && $old != "$new" ]] || die "Unsafe handler mapping for $domain"
done < "$work/plan"
printf '\n%-38s %-28s %-28s %s\n' 'Domain' 'Current handler' 'Target handler' 'nginx PHP'
while IFS=$'\t' read -r domain old new mode; do printf '%-38s %-28s %-28s %s\n' "$domain" "$old" "$new" "$mode"; done < "$work/plan"
printf '\n%s: %s planned site(s).\n' "$action" "$(wc -l < "$work/plan")"
if ((dry)); then echo 'DRY RUN: no domain changes made.'; exit 0; fi
printf 'PHP changes may break applications or restart web services. Verify backups first.\n'
read -r -p "Type $action to proceed: " answer || die 'Confirmation not provided.'
[[ $answer == "$action" ]] || { echo 'Cancelled. Nothing changed.'; exit 0; }

logroot=/root/plesk-php-migrations
mkdir -p -m 700 "$logroot"
run=$(mktemp -d "$logroot/$(date +%Y%m%d-%H%M%S)-XXXXXX")
{ printf '# host=%s\n' "$(hostname)"; cat "$work/plan"; } > "$run/plan.tsv"
printf 'domain\told_handler\tnew_handler\tnginx_mode\tresult\n' > "$run/results.tsv"
: > "$run/commands.log"
: > "$run/attempted.tsv"
printf 'Saved plan: %s/plan.tsv\n' "$run"

# Recheck each domain immediately before updating (avoid stale preview).
# Use documented Plesk CLI for writes, and confirm the resulting assignment.
current() { query "$query_base AND d.name='$1'"; }
ok=0 failed=0 skipped=0
record() { printf '%s\t%s\t%s\t%s\t%s\n' "$domain" "$old" "$new" "$mode" "$1" >> "$run/results.tsv"; }
while IFS=$'\t' read -r domain old new mode; do
  printf '\n[%s] %s -> %s\n' "$domain" "$old" "$new"
  if ! row=$(current "$domain"); then
    echo 'FAILED: cannot read current state.'; record read-failed; failed=$((failed+1)); continue
  fi
  IFS=$'\t' read -r actual_domain actual actual_mode <<< "$row"
  if [[ $row == *$'\n'* || $actual_domain != "$domain" || $actual != "$old" ]]; then
    echo 'SKIPPED: site no longer has the expected source handler (or PHP is disabled).'
    record state-changed; skipped=$((skipped+1)); continue
  fi
  if [[ $action == APPLY && $actual_mode != "$mode" ]]; then
    echo 'SKIPPED: nginx setting changed since preview.'; record state-changed; skipped=$((skipped+1)); continue
  fi
  if [[ $action == ROLLBACK && $actual_mode != "$mode" ]]; then
    echo 'SKIPPED: nginx setting changed since migration; review manually.'; record state-changed; skipped=$((skipped+1)); continue
  fi
  cmd=(plesk bin domain -u "$domain" -php_handler_id "$new")
  # Do not toggle nginx/Apache mode; retain an explicit FPM setting.
  if [[ ${kind[$new]} == fpm* && $mode != unset ]]; then cmd+=(-nginx-serve-php "$mode"); fi
  printf '%s\t%s\t%s\t%s\n' "$domain" "$old" "$new" "$mode" >> "$run/attempted.tsv"
  { printf '%q ' "${cmd[@]}"; printf '\n'; } >> "$run/commands.log"
  if "${cmd[@]}" </dev/null 2>&1 | tee -a "$run/commands.log"; then
    if row=$(current "$domain"); then
      IFS=$'\t' read -r actual_domain actual actual_mode <<< "$row"
      if [[ $row != *$'\n'* && $actual_domain == "$domain" && $actual == "$new" && ( $mode == unset || $actual_mode == "$mode" ) ]]; then
        printf 'OK: handler assignment verified.\n'; record success; ok=$((ok+1)); continue
      fi
    fi
    echo 'FAILED: post-change assignment/settings could not be verified.'; record verification-failed
  else
    echo 'FAILED: Plesk command returned an error; review logs.'; record command-failed
  fi
  failed=$((failed+1))
  # Stop on the first failure to avoid repeated disruptions.
  echo 'Stopping remaining changes. Review the saved plan and log.'
  break
done < "$work/plan"
printf '\nSuccess: %d | Failed: %d | Skipped: %d | Not attempted: %d\n' "$ok" "$failed" "$skipped" "$(( $(wc -l < "$work/plan") - ok - failed - skipped ))"
printf 'Logs and original assignments: %s\n' "$run"
if [[ $action == APPLY ]]; then printf 'Rollback: %q --rollback %q\n' "$0" "$run/plan.tsv"; fi
printf 'Verify websites and application logs; a successful CLI change does not prove PHP compatibility.\n'
((failed == 0))
