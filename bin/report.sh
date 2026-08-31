#!/bin/bash
# ============================================================
# report.sh
# تقرير سريع يعرض استهلاك كل مستخدم مقابل حده، مع شريط تقدم.
# الاستخدام: sudo bin/report.sh
# ============================================================

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/common.sh"

draw_bar() {
    local percent="${1:-0}"
    [[ "$percent" =~ ^[0-9]+$ ]] || percent=0
    [[ "$percent" -gt 100 ]] && percent=100
    local filled=$(( percent / 5 ))
    local empty=$(( 20 - filled ))
    printf '['
    # ملاحظة: printf '%0.s#' بدون وسائط (لما filled=0) يطبع نسخة واحدة
    # افتراضياً بدل ولا حاجة، فلازم نتأكد أن العدد > 0 قبل الاستدعاء
    [[ "$filled" -gt 0 ]] && printf '%0.s#' $(seq 1 "$filled")
    [[ "$empty" -gt 0 ]] && printf '%0.s-' $(seq 1 "$empty")
    printf '] %d%%' "$percent"
}

echo "=================================================================="
echo " تقرير استهلاك البيانات - SSH Quota Guard"
echo " $(date '+%Y-%m-%d %H:%M:%S')"
echo "=================================================================="

while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${line// /}" ]] && continue
    u="$(echo "$line" | cut -d: -f1 | xargs)"
    l="$(echo "$line" | cut -d: -f2 | xargs)"
    [[ -z "$u" ]] && continue

    if ! valid_username "$u"; then
        echo "- (سطر غير صالح تم تجاهله: '$line')"
        continue
    fi

    used_bytes="$(read_stored_usage "$u")"
    used_mb="$(bytes_to_mb_display "$used_bytes")"

    status="نشط"
    user_exists "$u" || status="محذوف/غير موجود"

    if [[ ! "$l" =~ ^[0-9]+$ ]]; then
        echo "- $u : سطر غير صالح في users.conf (limit='$l') [$status]"
    elif [[ "$l" -eq 0 ]]; then
        echo "- $u : ${used_mb} MB (بدون حد / مراقبة فقط) [$status]"
    else
        # نحسب النسبة من البايتات مباشرة (وليس من الرقم المقرَّب used_mb)
        # لتفادي فقدان الدقة، ونستخدم awk لأن bash لا يدعم الأعداد العشرية
        percent="$(awk -v b="$used_bytes" -v l="$l" 'BEGIN {
            mb = b/1024/1024
            p = (mb*100)/l
            if (p < 0) p = 0
            printf "%d", p
        }')"
        bar="$(draw_bar "$percent")"
        echo "- $u : ${used_mb} / ${l} MB   $bar   [$status]"
    fi
done < "$USERS_CONF"

echo "=================================================================="
