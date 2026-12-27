#!/bin/bash
# Multi-Report External Notification Add-On (BETA)
# Version 0.10
#
# Optional companion script for Multi-Report.  When
#   External_Notification="enable"
# is set in multi_report_config.txt, Multi-Report runs this script after generating
# the report and passes:
#   MR_NOTIFY_HOST            host name
#   MR_NOTIFY_SUBJECT         report subject line
#   MR_NOTIFY_STATUS          critical | warning | normal
#   MR_NOTIFY_CRITICAL_FILE   file containing the CRITICAL log entries (HTML fragment)
#   MR_NOTIFY_WARNING_FILE    file containing the WARNING log entries (HTML fragment)
#
# This script loads notification profiles from multi_report_notify.conf (next to
# this script, or MR_NOTIFY_CONFIG) and sends only the CRITICAL / WARNING entries
# to each configured destination.  Supported providers:
#   gotify, ntfy, slack, discord, webhook
#
# Normal ("All is Good") reports do not generate notifications.
#
# Manual usage / testing:
#   ./multi_report_notify.sh --help
#   ./multi_report_notify.sh --dry-run --status warning --host testhost \
#       --subject "Test warning" --critical-file /dev/null \
#       --warning-file <(printf 'Drive sda high temp<br>Pool full')
#
# Failures are logged to multi_report_notify.log and returned as exit code 1.
# Multi-Report ignores the exit code, so a failed notification never fails the report.

LANG="en_US.UTF-8"

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )
CONFIG_FILE="${MR_NOTIFY_CONFIG:-$SCRIPT_DIR/multi_report_notify.conf}"
LOG_FILE="${MR_NOTIFY_LOG:-$SCRIPT_DIR/multi_report_notify.log}"
TIMEOUT="${MR_NOTIFY_TIMEOUT:-15}"

HOST="${MR_NOTIFY_HOST:-$(hostname -s 2>/dev/null || echo unknown)}"
SUBJECT="${MR_NOTIFY_SUBJECT:-}"
STATUS="${MR_NOTIFY_STATUS:-}"
CRITICAL_FILE="${MR_NOTIFY_CRITICAL_FILE:-}"
WARNING_FILE="${MR_NOTIFY_WARNING_FILE:-}"
DRY_RUN="false"

usage () {
	cat <<'EOF'
Usage: multi_report_notify.sh [options]

Reads MR_NOTIFY_* environment variables (normally set by Multi-Report) or options:
  --config FILE         profile config (default: multi_report_notify.conf)
  --host HOST           host name (default: MR_NOTIFY_HOST or hostname -s)
  --subject SUBJECT     notification subject/title
  --status STATUS       critical | warning | normal (default: inferred from files)
  --critical-file FILE  file with CRITICAL entries (may be HTML)
  --warning-file FILE   file with WARNING entries (may be HTML)
  --dry-run             print what would be sent; do not call any provider
  --help                show this help

Profiles live in the config file.  See multi_report_notify.conf.example for
syntax and examples (Gotify, ntfy, Slack, Discord, generic webhook).
EOF
}

need_value () {
	if [[ -z "${2:-}" ]]; then
		echo "Option $1 requires a value" >&2
		usage >&2
		exit 2
	fi
}

while [[ $# -gt 0 ]]; do
	case "$1" in
		--config)        need_value "$@"; CONFIG_FILE="$2"; shift 2 ;;
		--host)          need_value "$@"; HOST="$2"; shift 2 ;;
		--subject)       need_value "$@"; SUBJECT="$2"; shift 2 ;;
		--status)        need_value "$@"; STATUS="$2"; shift 2 ;;
		--critical-file) need_value "$@"; CRITICAL_FILE="$2"; shift 2 ;;
		--warning-file)  need_value "$@"; WARNING_FILE="$2"; shift 2 ;;
		--dry-run)       DRY_RUN="true"; shift ;;
		--help|-h)       usage; exit 0 ;;
		*)               echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
	esac
done

log_msg () {
	printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG_FILE" 2>/dev/null || true
}

# Convert a Multi-Report HTML log fragment to plain text, one entry per line.
# Uses python3 (already required by Multi-Report) so HTML tags/entities are
# handled without mangling literal text like "temp < 50 and > 40".
html_to_text () {
	local file="$1"
	if [[ -z "$file" || ! -s "$file" ]]; then return 0; fi
	python3 - "$file" <<'PY'
import html
import re
import sys

with open(sys.argv[1], "r", errors="replace") as f:
    s = f.read()

s = re.sub(r"<br\s*/?\s*>", "\n", s, flags=re.I)
s = re.sub(
    r"</?(?:b|i|u|s|p|div|span|font|pre|code|table|thead|tbody|tr|td|th|a|img|"
    r"strong|em|small|big|center|hr|ul|ol|li|style|script)\b[^>\n]*>",
    " ",
    s,
    flags=re.I,
)
s = html.unescape(s).replace("\r\n", "\n").replace("\r", "\n")
lines = []
for line in s.split("\n"):
    line = " ".join(line.split())
    if line:
        lines.append(line)
sys.stdout.write("\n".join(lines) + ("\n" if lines else ""))
PY
}

truncate_text () {
	local text="$1" max="$2"
	if [[ ${#text} -gt $max ]]; then
		printf '%s\n... (truncated)' "${text:0:$((max - 20))}"
	else
		printf '%s' "$text"
	fi
}

if [[ ! -f "$CONFIG_FILE" ]]; then
	echo "Notification config not found: $CONFIG_FILE" >&2
	echo "Copy multi_report_notify.conf.example to multi_report_notify.conf and edit it." >&2
	exit 0
fi

# shellcheck disable=SC1090
. "$CONFIG_FILE"

CRITICAL_LINES="$(html_to_text "$CRITICAL_FILE")"
WARNING_LINES="$(html_to_text "$WARNING_FILE")"

if [[ -z "$STATUS" ]]; then
	if [[ -n "$CRITICAL_LINES" ]]; then
		STATUS="critical"
	elif [[ -n "$WARNING_LINES" ]]; then
		STATUS="warning"
	else
		STATUS="normal"
	fi
fi

if [[ -z "$SUBJECT" ]]; then
	case "$STATUS" in
		critical) SUBJECT="*CRITICAL ERROR*  Multi-Report for ${HOST}  *CRITICAL ERROR*" ;;
		warning)  SUBJECT="*WARNING*  Multi-Report for ${HOST}  *WARNING*" ;;
		*)        SUBJECT="Multi-Report for ${HOST} - All is Good" ;;
	esac
fi

BODY=""
if [[ -n "$CRITICAL_LINES" ]]; then
	BODY+="CRITICAL:"$'\n'"${CRITICAL_LINES}"$'\n\n'
fi
if [[ -n "$WARNING_LINES" ]]; then
	BODY+="WARNING:"$'\n'"${WARNING_LINES}"$'\n'
fi
BODY="$(printf '%s' "$BODY" | sed -E 's/[[:space:]]+$//')"

if [[ "$STATUS" == "normal" || -z "$BODY" ]]; then
	exit 0
fi

get_field () {
	local idx="$1" field="$2" def="${3:-}"
	local var="Notify_${idx}_${field}"
	local val="${!var:-}"
	if [[ -z "$val" ]]; then val="$def"; fi
	printf '%s' "$val"
}

send_gotify () {
	local url="$1" token="$2" priority="$3" title="$4" message="$5"
	if [[ -z "$url" || -z "$token" ]]; then
		echo "gotify: URL and Token are required" >&2
		return 1
	fi
	if [[ "$DRY_RUN" == "true" ]]; then
		echo "[dry-run] gotify POST ${url%/}/message priority=${priority} title=${title}"
		return 0
	fi
	curl -fsS --max-time "$TIMEOUT" -X POST "${url%/}/message?token=${token}" \
		--data-urlencode "title=${title}" \
		--data-urlencode "message=${message}" \
		--data-urlencode "priority=${priority}" > /dev/null
}

send_ntfy () {
	local url="$1" topic="$2" token="$3" priority="$4" tags="$5" title="$6" message="$7"
	if [[ -z "$url" || -z "$topic" ]]; then
		echo "ntfy: URL and Topic are required" >&2
		return 1
	fi
	if [[ "$DRY_RUN" == "true" ]]; then
		echo "[dry-run] ntfy POST ${url%/}/${topic} priority=${priority} title=${title}"
		return 0
	fi
	local -a hdrs=(-H "Title: ${title}" -H "Priority: ${priority}")
	if [[ -n "$token" ]]; then hdrs+=(-H "Authorization: Bearer ${token}"); fi
	if [[ -n "$tags" ]]; then hdrs+=(-H "Tags: ${tags}"); fi
	curl -fsS --max-time "$TIMEOUT" -X POST "${url%/}/${topic}" \
		"${hdrs[@]}" \
		--data-binary "$message" > /dev/null
}

send_slack () {
	local url="$1" title="$2" message="$3"
	if [[ -z "$url" ]]; then
		echo "slack: URL is required" >&2
		return 1
	fi
	local text
	text=$(printf '*%s*\n%s' "$title" "$message")
	text=$(truncate_text "$text" 3900)
	local payload
	payload=$(jq -n --arg text "$text" '{text: $text}') || return 1
	if [[ "$DRY_RUN" == "true" ]]; then
		echo "[dry-run] slack POST ${url} payload=${payload}"
		return 0
	fi
	curl -fsS --max-time "$TIMEOUT" -X POST \
		-H "Content-Type: application/json" \
		--data "$payload" "$url" > /dev/null
}

send_discord () {
	local url="$1" title="$2" message="$3"
	if [[ -z "$url" ]]; then
		echo "discord: URL is required" >&2
		return 1
	fi
	local text
	text=$(printf '**%s**\n%s' "$title" "$message")
	text=$(truncate_text "$text" 1980)
	local payload
	payload=$(jq -n --arg content "$text" '{content: $content}') || return 1
	if [[ "$DRY_RUN" == "true" ]]; then
		echo "[dry-run] discord POST ${url} payload=${payload}"
		return 0
	fi
	curl -fsS --max-time "$TIMEOUT" -X POST \
		-H "Content-Type: application/json" \
		--data "$payload" "$url" > /dev/null
}

send_webhook () {
	local url="$1" token="$2" priority="$3" title="$4" message="$5"
	if [[ -z "$url" ]]; then
		echo "webhook: URL is required" >&2
		return 1
	fi
	local payload
	payload=$(jq -n \
		--arg source "Multi-Report" \
		--arg host "$HOST" \
		--arg subject "$title" \
		--arg status "$STATUS" \
		--arg priority "$priority" \
		--arg message "$message" \
		'{source: $source, host: $host, subject: $subject, status: $status, priority: ($priority | if test("^[0-9]+$") then tonumber else . end), message: $message}') || return 1
	if [[ "$DRY_RUN" == "true" ]]; then
		echo "[dry-run] webhook POST ${url} payload=${payload}"
		return 0
	fi
	local -a hdrs=(-H "Content-Type: application/json")
	if [[ -n "$token" ]]; then hdrs+=(-H "Authorization: Bearer ${token}"); fi
	curl -fsS --max-time "$TIMEOUT" -X POST "${hdrs[@]}" --data "$payload" "$url" > /dev/null
}

SENT=0
FAILED=0
SKIPPED=0

for (( i=1; i<=50; i++ )); do
	PROVIDER="$(get_field "$i" Provider "")"
	if [[ -z "$PROVIDER" ]]; then continue; fi
	NAME="$(get_field "$i" Name "Profile $i")"
	MIN_SEV="$(get_field "$i" MinSeverity "warning")"
	URL="$(get_field "$i" URL "")"
	TOKEN="$(get_field "$i" Token "")"
	TOPIC="$(get_field "$i" Topic "")"
	TAGS="$(get_field "$i" Tags "")"
	PRIORITY="$(get_field "$i" Priority "")"

	if [[ "$MIN_SEV" == "critical" && "$STATUS" != "critical" ]]; then
		SKIPPED=$((SKIPPED + 1))
		continue
	fi

	result=0
	case "$PROVIDER" in
		gotify)
			if [[ -z "$PRIORITY" ]]; then
				if [[ "$STATUS" == "critical" ]]; then PRIORITY=8; else PRIORITY=5; fi
			fi
			send_gotify "$URL" "$TOKEN" "$PRIORITY" "$SUBJECT" "$BODY" || result=1
			;;
		ntfy)
			if [[ -z "$PRIORITY" ]]; then
				if [[ "$STATUS" == "critical" ]]; then PRIORITY=5; else PRIORITY=3; fi
			fi
			send_ntfy "$URL" "$TOPIC" "$TOKEN" "$PRIORITY" "$TAGS" "$SUBJECT" "$BODY" || result=1
			;;
		slack)
			send_slack "$URL" "$SUBJECT" "$BODY" || result=1
			;;
		discord)
			send_discord "$URL" "$SUBJECT" "$BODY" || result=1
			;;
		webhook)
			if [[ -z "$PRIORITY" ]]; then PRIORITY="8"; fi
			send_webhook "$URL" "$TOKEN" "$PRIORITY" "$SUBJECT" "$BODY" || result=1
			;;
		*)
			echo "Profile ${i} (${NAME}): unknown provider '${PROVIDER}'" >&2
			result=1
			;;
	esac

	if [[ $result -eq 0 ]]; then
		SENT=$((SENT + 1))
		if [[ "$DRY_RUN" == "true" ]]; then
			echo "[dry-run] status=${STATUS} provider=${PROVIDER} profile=\"${NAME}\" ok"
		else
			log_msg "status=${STATUS} provider=${PROVIDER} profile=\"${NAME}\" result=ok"
		fi
	else
		FAILED=$((FAILED + 1))
		if [[ "$DRY_RUN" != "true" ]]; then
			log_msg "status=${STATUS} provider=${PROVIDER} profile=\"${NAME}\" result=failed"
		fi
		echo "Notification failed: profile=\"${NAME}\" provider=${PROVIDER} (see ${LOG_FILE})" >&2
	fi
done

if [[ $FAILED -gt 0 ]]; then
	exit 1
fi
if [[ $SENT -eq 0 && $SKIPPED -eq 0 && "$DRY_RUN" != "true" ]]; then
	log_msg "status=${STATUS} result=no_profiles_configured"
fi
exit 0
