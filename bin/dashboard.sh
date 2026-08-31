#!/bin/bash
# ============================================================
# dashboard.sh
# لوحة تحكم تفاعلية بقوائم أرقام (بدون أي مكتبة خارجية مثل
# whiptail/dialog) لإدارة SSH Quota Guard من الترمينال مباشرة.
#
# الاستخدام: sudo bin/dashboard.sh
# ============================================================

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/common.sh"

require_root
ensure_dirs

# ------------------------------------------------------------
# ألوان وتنسيق (تُعطَّل تلقائياً لو الخرج مش لطرفية تفاعلية، أو
# لو الطرفية لا تدعم الألوان)
# ------------------------------------------------------------
if [[ -t 1 ]] && [[ "${TERM:-dumb}" != "dumb" ]]; then
    C_RESET='\033[0m'
    C_BOLD='\033[1m'
    C_DIM='\033[2m'
    C_RED='\033[0;31m'
    C_GREEN='\033[0;32m'
    C_YELLOW='\033[0;33m'
    C_BLUE='\033[0;34m'
    C_CYAN='\033[0;36m'
    C_MAGENTA='\033[0;35m'
else
    C_RESET='' C_BOLD='' C_DIM='' C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_CYAN='' C_MAGENTA=''
fi

TITLE="SSH Quota Guard - لوحة التحكم"

# ------------------------------------------------------------
# أدوات مساعدة عامة للواجهة
# ------------------------------------------------------------

pause() {
    echo ""
    read -r -p "$(echo -e "${C_DIM}اضغط Enter للعودة للقائمة...${C_RESET}")" _
}

clear_screen() {
    clear 2>/dev/null || printf '\033c'
}

draw_header() {
    local subtitle="${1:-}"
    clear_screen
    local width=64
    echo -e "${C_CYAN}$(printf '=%.0s' $(seq 1 $width))${C_RESET}"
    echo -e "${C_BOLD}${C_CYAN}  ${TITLE}${C_RESET}"
    [[ -n "$subtitle" ]] && echo -e "${C_DIM}  ${subtitle}${C_RESET}"
    echo -e "${C_DIM}  $(date '+%Y-%m-%d %H:%M:%S')${C_RESET}"
    echo -e "${C_CYAN}$(printf '=%.0s' $(seq 1 $width))${C_RESET}"
    echo ""
}

# طباعة عنصر قائمة برقم
menu_item() {
    local num="$1"
    local label="$2"
    printf "  ${C_BOLD}${C_YELLOW}%2s)${C_RESET} %s\n" "$num" "$label"
}

# قراءة اختيار المستخدم مع منع القيم الفاضية
read_choice() {
    local prompt="$1"
    local choice
    read -r -p "$(echo -e "${C_GREEN}${prompt}${C_RESET} ")" choice
    echo "$choice"
}

# التحقق من عدد صحيح موجب (أو صفر) قبل تمريره كـ limit_mb
valid_limit() {
    [[ "$1" =~ ^[0-9]+$ ]]
}

confirm_dangerous() {
    local msg="$1"
    echo -e "${C_RED}${C_BOLD}تحذير: ${msg}${C_RESET}"
    local ans
    ans="$(read_choice "اكتب 'yes' بالحروف الإنجليزية للتأكيد، أو أي شيء آخر للإلغاء:")"
    [[ "$ans" == "yes" ]]
}

# ------------------------------------------------------------
# ملخص سريع أعلى القائمة الرئيسية (عدد المستخدمين + تنبيهات)
# ------------------------------------------------------------
quick_summary() {
    local total=0 active=0 over_warn=0
    if [[ -f "$USERS_CONF" ]]; then
        while IFS= read -r line || [[ -n "$line" ]]; do
            [[ "$line" =~ ^[[:space:]]*# ]] && continue
            [[ -z "${line// /}" ]] && continue
            local u l
            u="$(echo "$line" | cut -d: -f1 | xargs)"
            l="$(echo "$line" | cut -d: -f2 | xargs)"
            [[ -z "$u" ]] && continue
            valid_username "$u" || continue
            total=$((total + 1))
            user_exists "$u" && active=$((active + 1))
            if [[ "$l" =~ ^[0-9]+$ ]] && [[ "$l" -gt 0 ]]; then
                local used_bytes limit_bytes warn_bytes
                used_bytes="$(read_stored_usage "$u")"
                limit_bytes="$(mb_to_bytes "$l")"
                warn_bytes=$(( limit_bytes * WARN_THRESHOLD_PERCENT / 100 ))
                [[ "$used_bytes" -ge "$warn_bytes" ]] && over_warn=$((over_warn + 1))
            fi
        done < "$USERS_CONF"
    fi

    echo -e "  ${C_BOLD}عدد المستخدمين المراقَبين:${C_RESET} ${total}  ${C_DIM}(نشط: ${active})${C_RESET}"
    if [[ "$over_warn" -gt 0 ]]; then
        echo -e "  ${C_RED}${C_BOLD}تنبيه:${C_RESET} ${over_warn} مستخدم اقترب/تجاوز حده — راجع 'حالة مستخدم' أو 'تقرير الاستهلاك'."
    fi
    echo ""
}

# ------------------------------------------------------------
# الشاشات الفرعية
# ------------------------------------------------------------

screen_list_users() {
    draw_header "قائمة كل المستخدمين المراقَبين"
    bash "${SCRIPT_DIR}/manage_user.sh" list
    pause
}

screen_report() {
    draw_header "تقرير الاستهلاك (شريط تقدم لكل مستخدم)"
    bash "${SCRIPT_DIR}/report.sh"
    pause
}

screen_status_user() {
    draw_header "عرض حالة مستخدم معيّن"
    local username
    username="$(read_choice "اسم المستخدم:")"
    if [[ -z "$username" ]]; then
        echo -e "${C_RED}لم تُدخل اسم مستخدم.${C_RESET}"
        pause
        return
    fi
    echo ""
    bash "${SCRIPT_DIR}/manage_user.sh" status "$username"
    pause
}

screen_add_user() {
    draw_header "إضافة مستخدم جديد للمراقبة"
    echo -e "${C_DIM}ملاحظة: المستخدم لازم يكون موجود فعلاً على النظام (أنشئه من لوحة SSH Plus أولاً).${C_RESET}"
    echo ""
    local username limit_mb
    username="$(read_choice "اسم المستخدم:")"
    if [[ -z "$username" ]]; then
        echo -e "${C_RED}لم تُدخل اسم مستخدم.${C_RESET}"
        pause
        return
    fi
    limit_mb="$(read_choice "الحد المسموح بالميجابايت (مثلاً 5000 = ~5GB، أو 0 للمراقبة فقط بدون حظر):")"
    if ! valid_limit "$limit_mb"; then
        echo -e "${C_RED}الحد يجب أن يكون رقماً صحيحاً.${C_RESET}"
        pause
        return
    fi
    echo ""
    bash "${SCRIPT_DIR}/manage_user.sh" add "$username" "$limit_mb"
    pause
}

screen_update_user() {
    draw_header "تعديل حد مستخدم موجود"
    local username new_limit
    username="$(read_choice "اسم المستخدم:")"
    if [[ -z "$username" ]]; then
        echo -e "${C_RED}لم تُدخل اسم مستخدم.${C_RESET}"
        pause
        return
    fi
    new_limit="$(read_choice "الحد الجديد بالميجابايت:")"
    if ! valid_limit "$new_limit"; then
        echo -e "${C_RED}الحد يجب أن يكون رقماً صحيحاً.${C_RESET}"
        pause
        return
    fi
    echo ""
    bash "${SCRIPT_DIR}/manage_user.sh" update "$username" "$new_limit"
    pause
}

screen_reset_user() {
    draw_header "تصفير عداد استهلاك مستخدم (عند تجديد الاشتراك)"
    local username
    username="$(read_choice "اسم المستخدم:")"
    if [[ -z "$username" ]]; then
        echo -e "${C_RED}لم تُدخل اسم مستخدم.${C_RESET}"
        pause
        return
    fi
    echo ""
    bash "${SCRIPT_DIR}/manage_user.sh" reset "$username"
    pause
}

screen_remove_user() {
    draw_header "إيقاف مراقبة مستخدم (بدون حذف حسابه من النظام)"
    local username
    username="$(read_choice "اسم المستخدم:")"
    if [[ -z "$username" ]]; then
        echo -e "${C_RED}لم تُدخل اسم مستخدم.${C_RESET}"
        pause
        return
    fi
    if confirm_dangerous "سيتم إيقاف مراقبة '$username' وإزالة قواعد iptables الخاصة به. الحساب نفسه لن يُحذف."; then
        echo ""
        bash "${SCRIPT_DIR}/manage_user.sh" remove "$username"
    else
        echo -e "${C_YELLOW}تم الإلغاء.${C_RESET}"
    fi
    pause
}

screen_run_guard_now() {
    draw_header "تشغيل فحص الاستهلاك الآن (guard.sh) يدوياً"
    echo -e "${C_DIM}عادة يعمل هذا تلقائياً كل 5 دقائق عبر cron. هذا التشغيل اليدوي مفيد للاختبار الفوري.${C_RESET}"
    echo ""
    bash "${SCRIPT_DIR}/guard.sh"
    echo ""
    echo -e "${C_GREEN}انتهى الفحص.${C_RESET}"
    pause
}

screen_sync_rules() {
    draw_header "إعادة مزامنة قواعد iptables لكل المستخدمين"
    echo -e "${C_DIM}مفيد بعد إعادة تشغيل السيرفر يدوياً، أو لو شككت أن القواعد اتغيرت من مكان تاني.${C_RESET}"
    echo ""
    bash "${SCRIPT_DIR}/setup_rules.sh"
    pause
}

screen_view_log() {
    draw_header "آخر 40 سطر من ملف اللوق"
    if [[ -f "$LOG_FILE" ]]; then
        tail -n 40 "$LOG_FILE"
    else
        echo -e "${C_YELLOW}لا يوجد ملف لوق بعد.${C_RESET}"
    fi
    pause
}

screen_view_log_live() {
    draw_header "متابعة اللوق مباشرة (Ctrl+C للخروج والعودة للقائمة)"
    echo -e "${C_DIM}اضغط Ctrl+C في أي وقت للرجوع للقائمة الرئيسية.${C_RESET}"
    echo ""
    # نستخدم trap محلي عشان Ctrl+C يوقف الـ tail بس من غير ما يقفل اللوحة كلها
    trap 'echo -e "\n${C_YELLOW}تم إيقاف المتابعة.${C_RESET}"' INT
    tail -f "$LOG_FILE" 2>/dev/null || echo -e "${C_YELLOW}لا يوجد ملف لوق بعد.${C_RESET}"
    trap - INT
    pause
}

screen_settings_view() {
    draw_header "الإعدادات الحالية (conf/settings.conf)"
    if [[ -f "$SETTINGS_FILE" ]]; then
        grep -vE '^\s*#|^\s*$' "$SETTINGS_FILE" | while IFS= read -r line; do
            echo -e "  ${C_CYAN}${line}${C_RESET}"
        done
    else
        echo -e "${C_RED}ملف الإعدادات غير موجود.${C_RESET}"
    fi
    echo ""
    echo -e "${C_DIM}لتعديل الإعدادات، افتح الملف يدوياً بمحرر نصوص:${C_RESET}"
    echo -e "${C_DIM}  nano ${SETTINGS_FILE}${C_RESET}"
    pause
}

screen_danger_zone() {
    draw_header "منطقة الإجراءات الحساسة"
    menu_item 1 "عرض آخر النسخ الاحتياطية المتوفرة"
    menu_item 2 "استعادة users.conf من نسخة احتياطية معيّنة"
    menu_item 0 "رجوع للقائمة الرئيسية"
    echo ""
    local choice
    choice="$(read_choice "اختر:")"
    case "$choice" in
        1)
            echo ""
            if [[ -d "${BACKUP_DIR:-}" ]]; then
                ls -1t "${BACKUP_DIR}" 2>/dev/null | head -20
            else
                echo -e "${C_YELLOW}لا يوجد مجلد نسخ احتياطي بعد.${C_RESET}"
            fi
            pause
            ;;
        2)
            echo ""
            if [[ ! -d "${BACKUP_DIR:-}" ]]; then
                echo -e "${C_YELLOW}لا يوجد مجلد نسخ احتياطي بعد.${C_RESET}"
                pause
                return
            fi
            ls -1t "${BACKUP_DIR}" 2>/dev/null | head -20
            echo ""
            local backup_name
            backup_name="$(read_choice "اكتب اسم مجلد النسخة الاحتياطية بالكامل كما ظهر أعلاه:")"
            local backup_path="${BACKUP_DIR}/${backup_name}"
            if [[ ! -f "${backup_path}/users.conf" ]]; then
                echo -e "${C_RED}لم يُعثر على users.conf داخل هذه النسخة.${C_RESET}"
                pause
                return
            fi
            if confirm_dangerous "سيتم استبدال users.conf الحالي بمحتوى النسخة الاحتياطية '$backup_name'."; then
                backup_state "before_restore"
                cp -a "${backup_path}/users.conf" "$USERS_CONF"
                log_action "تمت استعادة users.conf من النسخة الاحتياطية: ${backup_name}"
                echo -e "${C_GREEN}تمت الاستعادة. شغّل 'إعادة مزامنة قواعد iptables' من القائمة الرئيسية لتفعيل القواعد.${C_RESET}"
            else
                echo -e "${C_YELLOW}تم الإلغاء.${C_RESET}"
            fi
            pause
            ;;
        0|"") return ;;
        *) echo -e "${C_RED}اختيار غير صحيح.${C_RESET}"; sleep 1 ;;
    esac
}

# ------------------------------------------------------------
# القائمة الرئيسية
# ------------------------------------------------------------
main_menu() {
    while true; do
        draw_header
        quick_summary
        echo -e "${C_BOLD}-- عرض ومتابعة --${C_RESET}"
        menu_item 1 "عرض قائمة كل المستخدمين المراقَبين"
        menu_item 2 "تقرير الاستهلاك (شريط تقدم)"
        menu_item 3 "عرض حالة مستخدم معيّن"
        menu_item 4 "عرض آخر 40 سطر من اللوق"
        menu_item 5 "متابعة اللوق مباشرة (live tail)"
        echo ""
        echo -e "${C_BOLD}-- إدارة المستخدمين --${C_RESET}"
        menu_item 6 "إضافة مستخدم جديد"
        menu_item 7 "تعديل حد مستخدم"
        menu_item 8 "تصفير عداد استهلاك مستخدم (تجديد اشتراك)"
        menu_item 9 "إيقاف مراقبة مستخدم (بدون حذف حسابه)"
        echo ""
        echo -e "${C_BOLD}-- صيانة النظام --${C_RESET}"
        menu_item 10 "تشغيل فحص الاستهلاك الآن يدوياً"
        menu_item 11 "إعادة مزامنة قواعد iptables"
        menu_item 12 "عرض الإعدادات الحالية"
        menu_item 13 "منطقة النسخ الاحتياطي / الاستعادة"
        echo ""
        menu_item 0 "خروج"
        echo ""
        local choice
        choice="$(read_choice "اختر رقم العملية:")"

        case "$choice" in
            1) screen_list_users ;;
            2) screen_report ;;
            3) screen_status_user ;;
            4) screen_view_log ;;
            5) screen_view_log_live ;;
            6) screen_add_user ;;
            7) screen_update_user ;;
            8) screen_reset_user ;;
            9) screen_remove_user ;;
            10) screen_run_guard_now ;;
            11) screen_sync_rules ;;
            12) screen_settings_view ;;
            13) screen_danger_zone ;;
            0)
                echo -e "${C_GREEN}مع السلامة.${C_RESET}"
                exit 0
                ;;
            *)
                echo -e "${C_RED}اختيار غير صحيح، حاول تاني.${C_RESET}"
                sleep 1
                ;;
        esac
    done
}

main_menu
