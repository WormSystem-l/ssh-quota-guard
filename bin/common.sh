#!/bin/bash
# ============================================================
# common.sh - دوال مشتركة تُستخدم في جميع سكربتات SSH Quota Guard
# لا تشغّل هذا الملف مباشرة، يتم تحميله (source) من السكربتات الأخرى.
# ============================================================

# ------------------------------------------------------------
# تثبيت PATH كامل وصريح.
# سبب هذا مهم جداً: عند التشغيل من cron، البيئة الافتراضية غالباً
# ما تكون PATH محدودة جداً (مثل /usr/bin:/bin فقط)، بينما أوامر
# أساسية تعتمد عليها الأداة مثل userdel و usermod وأحياناً iptables
# موجودة فعلياً في /usr/sbin أو /sbin. غياب هذه المسارات من PATH
# تحت cron كان يتسبب سابقاً في فشل userdel بصمت والانتقال لخطة
# الطوارئ (قفل الحساب بدل حذفه) رغم أن نفس السكربت يعمل بشكل صحيح
# تماماً عند تشغيله يدوياً من تيرمينال عادي (الذي يملك PATH كاملة).
# ------------------------------------------------------------
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

# تحديد مسار الأداة تلقائياً بناءً على مكان هذا الملف
GUARD_BIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GUARD_BASE_DIR="$(dirname "$GUARD_BIN_DIR")"

# تحميل ملف الإعدادات العامة
SETTINGS_FILE="${GUARD_BASE_DIR}/conf/settings.conf"
if [[ ! -f "$SETTINGS_FILE" ]]; then
    echo "[FATAL] ملف الإعدادات غير موجود: $SETTINGS_FILE" >&2
    exit 1
fi
# shellcheck source=/dev/null
source "$SETTINGS_FILE"

# التأكد أن الأوامر الحرجة التي تعتمد عليها الأداة فعلاً موجودة
# ومتاحة في PATH الحالي؛ لو أي منها غائب نسجل تحذيراً واضحاً باللوق
# فوراً بدل ما نكتشف فشلها بصمت لاحقاً في منتصف تنفيذ enforce_block.
check_required_commands() {
    local missing=()
    local cmd
    for cmd in userdel usermod passwd pkill iptables flock awk; do
        command -v "$cmd" &>/dev/null || missing+=("$cmd")
    done
    if [[ "${#missing[@]}" -gt 0 ]]; then
        echo "[FATAL] أوامر أساسية غير موجودة في PATH الحالي: ${missing[*]}. تحقق من تثبيتها أو من قيمة PATH." >&2
        exit 1
    fi
}

# التأكد أن الأداة تعمل بصلاحيات root (مطلوبة لـ iptables/userdel/passwd)
require_root() {
    if [[ "$EUID" -ne 0 ]]; then
        echo "[FATAL] يجب تشغيل هذا السكربت بصلاحيات root (استخدم sudo)." >&2
        exit 1
    fi
}

# ------------------------------------------------------------
# قفل مشترك (global lock) تستخدمه كل السكربتات التي تلمس
# iptables أو users.conf، لمنع أي تعارض لو اتشغّلوا في نفس الوقت
# (مثلاً: manage_user.sh add وقت ما guard.sh شغال من الـ cron).
# الاستخدام: acquire_global_lock "اسم_العملية" ثم استكمال الشغل،
# والقفل بينفك تلقائياً عند خروج السكربت.
# ------------------------------------------------------------
GLOBAL_LOCK_FILE="/tmp/ssh_quota_guard.lock"
GLOBAL_LOCK_FD=200

acquire_global_lock() {
    local caller="${1:-unknown}"
    local timeout="${2:-30}"   # ثواني الانتظار الأقصى قبل الاستسلام
    local hard_fail="${3:-yes}"  # yes = اعمل exit مباشرة عند الفشل (السلوك القديم)
                                  # no  = رجّع كود خطأ فقط واترك القرار للمستدعي
    eval "exec ${GLOBAL_LOCK_FD}>\"$GLOBAL_LOCK_FILE\""
    if ! flock -w "$timeout" "$GLOBAL_LOCK_FD"; then
        if [[ "$hard_fail" == "yes" ]]; then
            echo "[FATAL] تعذّر الحصول على القفل المشترك خلال ${timeout}s (عملية أخرى '$caller' قيد التشغيل؟)." >&2
            exit 1
        fi
        return 1
    fi
    return 0
}

# التحقق من صحة اسم مستخدم لينكس (يمنع أي حروف قد تكسر sed/grep/iptables)
# قواعد usernames في دبيان: يبدأ بحرف صغير أو _، يتبعه حروف/أرقام/_/- بحد أقصى 32 حرف
valid_username() {
    local username="$1"
    [[ "$username" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]
}

require_valid_username() {
    local username="$1"
    if ! valid_username "$username"; then
        echo "[FATAL] اسم المستخدم '$username' غير صالح (مسموح فقط بحروف صغيرة/أرقام/_/- ولا يبدأ برقم)." >&2
        exit 1
    fi
}

# دالة تسجيل موحدة في ملف اللوق + الشاشة
log_msg() {
    local level="$1"
    shift
    local msg="$*"
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    mkdir -p "$(dirname "$LOG_FILE")"
    echo "[$ts] [$level] $msg" | tee -a "$LOG_FILE" >/dev/null
    # اطبع أيضاً على الشاشة إذا كان التشغيل تفاعلي
    if [[ -t 1 ]]; then
        echo "[$ts] [$level] $msg"
    fi
}

log_info()  { log_msg "INFO"  "$@"; }
log_warn()  { log_msg "WARN"  "$@"; }
log_error() { log_msg "ERROR" "$@"; }
log_action(){ log_msg "ACTION" "$@"; }

# التأكد من وجود المجلدات المطلوبة
ensure_dirs() {
    mkdir -p "$DATA_DIR"
    mkdir -p "$(dirname "$LOG_FILE")"
}

# اسم السلسلة الخاصة بمستخدم معيّن في iptables (mangle table)
chain_name_for() {
    local username="$1"
    # نحد الطول تحسباً لقيود iptables على أسماء السلاسل (28 حرف)
    echo "${CHAIN_PREFIX}_${username}" | cut -c1-28
}

# جلب الـ UID الرقمي لمستخدم، أو سلسلة فارغة إذا غير موجود
get_uid() {
    local username="$1"
    id -u "$username" 2>/dev/null
}

# التحقق من وجود مستخدم فعلياً على النظام
user_exists() {
    local username="$1"
    id "$username" &>/dev/null
}

# ملف تخزين الاستهلاك التراكمي (بالبايت) لكل مستخدم
usage_file_for() {
    local username="$1"
    echo "${DATA_DIR}/${username}.usage"
}

# قراءة الاستهلاك التراكمي المخزّن (بالبايت) لمستخدم، افتراضي 0
read_stored_usage() {
    local username="$1"
    local f
    f="$(usage_file_for "$username")"
    if [[ -f "$f" ]]; then
        cat "$f"
    else
        echo 0
    fi
}

# كتابة الاستهلاك التراكمي (بالبايت) لمستخدم
write_stored_usage() {
    local username="$1"
    local bytes="$2"
    echo "$bytes" > "$(usage_file_for "$username")"
}

# تحويل ميجابايت إلى بايت
mb_to_bytes() {
    local mb="$1"
    echo $(( mb * 1024 * 1024 ))
}

# تحويل بايت إلى ميجابايت (مع كسور عشرية، لعرض تقارير مقروءة فقط)
bytes_to_mb_display() {
    local bytes="$1"
    awk -v b="$bytes" 'BEGIN { printf "%.2f", b/1024/1024 }'
}

# التحقق من وجود قواعد iptables لمستخدم معيّن
chain_exists() {
    local chain="$1"
    iptables -t mangle -L "$chain" -n &>/dev/null
}

# ------------------------------------------------------------
# ملفات وحالة "فترة السماح" (grace period) قبل التنفيذ الفعلي
# للحظر، بدل القطع الفوري في نفس لحظة تجاوز الحد. هذا يقلل من
# أثر أي خطأ عابر في القياس (مثلاً قفزة لحظية غير متوقعة) ويدي
# فرصة للتراجع لو تم رفع الحد يدوياً خلال المهلة.
# ------------------------------------------------------------
overlimit_marker_file_for() {
    local username="$1"
    echo "${DATA_DIR}/${username}.overlimit_since"
}

# يسجل أول لحظة اكتُشف فيها تجاوز الحد (إن لم تكن مسجّلة من قبل)
# ويرجع عدد الثواني المنقضية منذ ذلك التسجيل
mark_overlimit_and_get_elapsed() {
    local username="$1"
    local f
    f="$(overlimit_marker_file_for "$username")"
    local now
    now="$(date +%s)"
    if [[ ! -f "$f" ]]; then
        echo "$now" > "$f"
        echo 0
        return
    fi
    local since
    since="$(cat "$f" 2>/dev/null || echo "$now")"
    echo $(( now - since ))
}

clear_overlimit_marker() {
    local username="$1"
    rm -f "$(overlimit_marker_file_for "$username")"
}

# ------------------------------------------------------------
# نسخ احتياطي سريع لملف users.conf ومجلد data قبل أي عملية حساسة
# (إضافة/تعديل/حذف مستخدم أو تنفيذ حظر). يحترم AUTO_BACKUP/BACKUP_DIR
# ويحذف النسخ الأقدم بحيث لا يتجاوز عددها BACKUP_RETENTION_COUNT.
# ------------------------------------------------------------
backup_state() {
    local reason="${1:-manual}"
    [[ "${AUTO_BACKUP:-no}" != "yes" ]] && return

    local dir="${BACKUP_DIR:-${BASE_DIR}/backups}"
    mkdir -p "$dir"
    local ts
    ts="$(date +%Y%m%d_%H%M%S)"
    local target="${dir}/backup_${ts}_${reason}"
    mkdir -p "$target"

    [[ -f "$USERS_CONF" ]] && cp -a "$USERS_CONF" "$target/users.conf"
    [[ -d "$DATA_DIR" ]] && cp -a "$DATA_DIR" "$target/data"

    # تنظيف النسخ الأقدم فوق حد الاحتفاظ
    local keep="${BACKUP_RETENTION_COUNT:-20}"
    # نرتب حسب الاسم (يحتوي timestamp) تنازلياً، ونحذف الزائد عن الحد
    local total
    total="$(find "$dir" -maxdepth 1 -mindepth 1 -type d | wc -l)"
    if [[ "$total" -gt "$keep" ]]; then
        find "$dir" -maxdepth 1 -mindepth 1 -type d -printf '%T@ %p\n' 2>/dev/null \
            | sort -n | head -n "$(( total - keep ))" | cut -d' ' -f2- \
            | xargs -r rm -rf
    fi
}
