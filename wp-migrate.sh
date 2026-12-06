#!/usr/bin/env bash
# wp-migrate.sh — نقل موقع ووردبريس من هذا السيرفر إلى سيرفر آخر عبر SSH
# الملفات بـ rsync، والقاعدة بـ mysqldump، والروابط بـ wp search-replace (آمن مع البيانات المسلسلة)،
# ثم تحقق: عدد الصفوف في كل جدول، وعدد الملفات وحجمها، وصفحة الموقع على السيرفر الجديد.
# السيرفر القديم لا يُمس (إلا وضع الصيانة المؤقت إن طلبته).
# MIT — https://github.com/copissblog-alt/wp-migrate-ar
set -Eeuo pipefail

SRC="" DEST="" DEST_PORT=22 DEST_PATH="" NEW_URL="" DB_NAME="" SYNC_ONLY=0 MAINT=0 DRY=0 YES=0 FORCE=0 KEY=""
WP_CLI_VER=2.11.0

usage() {
  cat <<'EOF'
الاستعمال (على السيرفر القديم):
  bash wp-migrate.sh --src /var/www/old/public --dest zabin@203.0.113.10 --dest-path /var/www/example.com/public \
                     --new-url https://example.com [خيارات]

  --src PATH        مجلد ووردبريس هنا (فيه wp-config.php)
  --dest USER@HOST  السيرفر الجديد. المستخدم يدخل بمفتاح ويملك sudo بلا كلمة مرور
  --dest-port N     منفذ SSH (الافتراضي 22)
  -i KEYFILE        مفتاح SSH
  --dest-path PATH  مجلد الموقع هناك
  --new-url URL     رابط الموقع الجديد. اتركه إن بقي النطاق نفسه
  --db NAME         اسم القاعدة هناك (الافتراضي: اسمها هنا). تُنشأ مع مستخدم وكلمة مرور جديدة
  --sync-only       انسخ الملفات فقط (مرحلة أولى قبل يوم النقل، تقصّر التوقف)
  --maintenance     ضع الموقع القديم في وضع الصيانة أثناء نسخ القاعدة، ثم أزله
  --force           اكتب فوق قاعدة غير فارغة هناك
  --dry-run         افحص كل شيء واعرض الخطة دون نقل
  -y                بلا سؤال تأكيد
EOF
}

while [[ $# -gt 0 ]]; do
  case $1 in
    --src) SRC=$2; shift ;;
    --dest) DEST=$2; shift ;;
    --dest-port) DEST_PORT=$2; shift ;;
    -i) KEY=$2; shift ;;
    --dest-path) DEST_PATH=$2; shift ;;
    --new-url) NEW_URL=${2%/}; shift ;;
    --db) DB_NAME=$2; shift ;;
    --sync-only) SYNC_ONLY=1 ;;
    --maintenance) MAINT=1 ;;
    --force) FORCE=1 ;;
    --dry-run) DRY=1 ;;
    -y|--yes) YES=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "خيار غير معروف: $1" >&2; usage; exit 2 ;;
  esac
  shift
done

if [[ -t 1 ]]; then G=$'\e[32m' Y=$'\e[33m' R=$'\e[31m' B=$'\e[1m' N=$'\e[0m'; else G="" Y="" R="" B="" N=""; fi
T0=$(date +%s)
step() { printf '\n%s== %s%s  %s(+%ss)%s\n' "$B" "$*" "$N" "$Y" "$(( $(date +%s) - T0 ))" "$N"; }
ok()   { printf '  %s✓%s %s\n' "$G" "$N" "$*"; }
info() { printf '  · %s\n' "$*"; }
die()  { printf '%sخطأ:%s %s\n' "$R" "$N" "$*" >&2; exit 1; }
MAINT_ON=0
cleanup() {
  ((MAINT_ON)) && rm -f "$SRC/.maintenance" && echo "  · أُزيل وضع الصيانة من الموقع القديم بعد $(( $(date +%s) - MAINT_T )) ثانية"
  [[ -S ${CTL:-} ]] && ssh -o ControlPath="$CTL" -O exit "$DEST" 2>/dev/null
  return 0
}
trap cleanup EXIT
trap 'die "توقف عند السطر $LINENO: $BASH_COMMAND"' ERR

[[ -n $SRC && -n $DEST && -n $DEST_PATH ]] || { usage; exit 2; }
[[ -f $SRC/wp-config.php ]] || die "لا wp-config.php في $SRC"
[[ $DEST_PATH == /* && $DEST_PATH != / ]] || die "--dest-path مسار مطلق غير /"
[[ -z $NEW_URL || $NEW_URL =~ ^https?://[^/[:space:]]+$ ]] || die "--new-url بصيغة https://example.com بلا مسار"
[[ -z $DB_NAME || $DB_NAME =~ ^[a-zA-Z0-9_]{1,48}$ ]] || die "اسم قاعدة غير صالح"
command -v rsync >/dev/null || die "rsync غير مثبت هنا: sudo apt install rsync"

# اتصال SSH واحد يُعاد استعماله لكل الأوامر و rsync: أسرع، ولا يصطدم بحد UFW limit
# (6 اتصالات خلال 30 ثانية) الذي يضبطه server-setup.sh وكثير من السيرفرات
CTL=/tmp/wpm-ctl-$$
SSH_OPTS=(-p "$DEST_PORT" -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=30 -o StrictHostKeyChecking=accept-new
          -o ControlMaster=auto -o ControlPath="$CTL" -o ControlPersist=300)
[[ -n $KEY ]] && SSH_OPTS+=(-i "$KEY")
rsh() { ssh "${SSH_OPTS[@]}" "$DEST" "$@"; }
# أوامر على السيرفر الجديد بصلاحية root، والقيم تمر معاملات لا نصاً مدموجاً
rroot() { rsh sudo -n bash -s -- "$@"; }

# wp-cli: نستعمل المثبت، أو ننزّل الإصدار المحدد من GitHub ونتحقق من بصمته
WP=$(command -v wp || true)
if [[ -z $WP ]]; then
  WP=/tmp/wp-cli-$WP_CLI_VER.phar
  if [[ ! -f $WP ]]; then
    base=https://github.com/wp-cli/wp-cli/releases/download/v$WP_CLI_VER/wp-cli-$WP_CLI_VER.phar
    curl -fsSL -o "$WP.tmp" "$base" && curl -fsSL -o "$WP.sha512" "$base.sha512" || die "تعذر تنزيل wp-cli"
    [[ "$(sha512sum "$WP.tmp" | cut -d' ' -f1)" == "$(cut -d' ' -f1 "$WP.sha512")" ]] || die "بصمة wp-cli لا تطابق"
    mv "$WP.tmp" "$WP"
  fi
  WP="php $WP"
fi
wpl() { if [[ $EUID -eq 0 ]]; then $WP --allow-root --path="$SRC" --skip-plugins --skip-themes "$@"; else $WP --path="$SRC" --skip-plugins --skip-themes "$@"; fi; }

# ---------- 1. فحص المصدر ----------
step "1. الموقع القديم"
wpl core is-installed || die "ووردبريس في $SRC غير مثبت أو لا يصل لقاعدته"
OLD_URL=$(wpl option get home); OLD_URL=${OLD_URL%/}
SRC_DB=$(wpl config get DB_NAME)
PREFIX=$(wpl config get table_prefix)
NEW_URL=${NEW_URL:-$OLD_URL}
DB_NAME=${DB_NAME:-$SRC_DB}
NEW_HOST=${NEW_URL#*://}
files=$(find "$SRC" -type f | wc -l)
bytes=$(du -sb "$SRC" | cut -f1)
db_bytes=$(wpl db size --size_format=b 2>/dev/null | tr -dc 0-9 || echo 0)
ok "ووردبريس $(wpl core version) على $OLD_URL"
info "الملفات: $files ملف، $(numfmt --to=iec "$bytes")  ·  القاعدة $SRC_DB: $(numfmt --to=iec "${db_bytes:-0}")  ·  البادئة $PREFIX"
[[ $OLD_URL != "$NEW_URL" ]] && info "الرابط: $OLD_URL ← $NEW_URL"

# ---------- 2. فحص الوجهة ----------
step "2. السيرفر الجديد $DEST"
rsh true 2>/dev/null || die "تعذر الدخول: ssh -p $DEST_PORT $DEST (يحتاج مفتاحاً، بلا كلمة مرور)"
rsh sudo -n true 2>/dev/null || die "$DEST لا يملك sudo بلا كلمة مرور"
remote=$(rroot "$DEST_PATH" "$DB_NAME" <<'R'
p=$1 db=$2
echo "php=$(php -r 'echo PHP_VERSION;' 2>/dev/null || echo none)"
echo "mysql=$(command -v mariadb || command -v mysql || echo none)"
echo "rsync=$(command -v rsync || echo none)"
echo "free=$(df -B1 --output=avail "$(dirname "$p")" 2>/dev/null | tail -1 | tr -d ' ')"
t=$(mariadb -N -e "SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA='$db'" 2>/dev/null || echo err)
echo "dbtables=$t"
echo "webuser=$(id -u www-data >/dev/null 2>&1 && echo www-data || (id -u nginx >/dev/null 2>&1 && echo nginx || echo none))"
R
)
# نقرأ القيم واحدة واحدة بدل eval: الرد يأتي من سيرفر آخر
php=none mysql=none rsync=none free=0 dbtables=err webuser=none
while IFS='=' read -r k v; do
  case $k in
    php) php=$v ;; mysql) mysql=$v ;; rsync) rsync=$v ;; free) [[ $v =~ ^[0-9]+$ ]] && free=$v ;;
    dbtables) dbtables=$v ;; webuser) webuser=$v ;;
  esac
done <<<"$remote"
[[ $php != none ]] || die "PHP غير مثبت هناك"
[[ $mysql != none ]] || die "MariaDB/MySQL غير مثبت هناك"
[[ $rsync != none ]] || die "rsync غير مثبت هناك: sudo apt install rsync"
[[ $dbtables != err ]] || die "تعذر الدخول إلى MariaDB هناك بحساب root (sudo mariadb)"
need=$(( bytes + db_bytes * 3 ))
(( free > need )) || die "المساحة الحرة هناك $(numfmt --to=iec "$free") والمطلوب نحو $(numfmt --to=iec "$need")"
ok "PHP $php · $(basename "$mysql") · مساحة حرة $(numfmt --to=iec "$free") · مستخدم الويب $webuser"
if ((dbtables > 0 && !FORCE && !SYNC_ONLY)); then die "القاعدة $DB_NAME هناك فيها $dbtables جدولاً. أضف --force للكتابة فوقها"; fi
((dbtables > 0)) && info "القاعدة $DB_NAME فيها $dbtables جدولاً وستُستبدل (--force)"

if ((DRY)); then
  step "الخطة (تجربة)"
  info "rsync $SRC/ ← $DEST:$DEST_PATH/"
  ((SYNC_ONLY)) || { info "تصدير $SRC_DB ← استيراد $DB_NAME بمستخدم جديد"; info "search-replace $OLD_URL ← $NEW_URL"; info "التحقق من الصفوف والملفات والصفحة"; }
  exit 0
fi
if ((!YES)); then read -r -p "متابعة النقل؟ [y/N] " a; [[ $a == [yYنن]* ]] || exit 1; fi

# ---------- 3. الملفات ----------
step "3. نسخ الملفات (rsync)"
rroot "$DEST_PATH" <<'R'
install -d -m 755 "$1"
R
# --delete: الوجهة تصبح نسخة مطابقة؛ والكاش يُعاد بناؤه
stats=$(rsync -aHz --delete --numeric-ids --stats \
  --exclude='/wp-content/cache/' --exclude='/wp-content/upgrade/' --exclude='/.maintenance' \
  --rsync-path="sudo -n rsync" -e "ssh ${SSH_OPTS[*]}" "$SRC/" "$DEST:$DEST_PATH/")
sent=$(awk -F': ' '/Total bytes sent/{gsub(/,/,"",$2); print $2}' <<<"$stats")
nfiles=$(awk -F': ' '/Number of regular files transferred/{gsub(/,/,"",$2); print $2}' <<<"$stats")
ok "نُقل $nfiles ملفاً ($(numfmt --to=iec "${sent:-0}") على الشبكة)"
if ((SYNC_ONLY)); then
  echo; echo "${G}تمت المرحلة الأولى.${N} شغّل نفس الأمر بلا --sync-only يوم النقل: ستُنسخ التغييرات فقط ثم القاعدة."
  exit 0
fi

# ---------- 4. القاعدة ----------
step "4. القاعدة"
if ((MAINT)); then
  echo "<?php \$upgrading = time();" >"$SRC/.maintenance"; MAINT_ON=1; MAINT_T=$(date +%s)
  info "الموقع القديم في وضع الصيانة"
  # ما تغيّر منذ النسخة الأولى (رفع صور أثناء النقل)
  rsync -aHz --delete --numeric-ids --exclude='/wp-content/cache/' --exclude='/.maintenance' \
    --rsync-path="sudo -n rsync" -e "ssh ${SSH_OPTS[*]}" "$SRC/" "$DEST:$DEST_PATH/"
fi
dump=/tmp/wp-migrate-$$.sql.gz
wpl db export - --single-transaction --quick --default-character-set=utf8mb4 --add-drop-table 2>/dev/null | gzip -6 >"$dump"
sum=$(sha256sum "$dump" | cut -d' ' -f1)
ok "تصدير $SRC_DB: $(numfmt --to=iec "$(stat -c %s "$dump")") مضغوطاً"
rsync -az -e "ssh ${SSH_OPTS[*]}" "$dump" "$DEST:/tmp/wp-migrate.sql.gz"
rm -f "$dump"
DB_PASS=$(head -c 48 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-28)
rroot "$DB_NAME" "$DB_PASS" "$sum" <<'R'
set -e
db=$1 pass=$2 sum=$3 f=/tmp/wp-migrate.sql.gz
[ "$(sha256sum $f | cut -d' ' -f1)" = "$sum" ] || { echo "بصمة الملف لا تطابق: النقل تالف" >&2; exit 1; }
mariadb -e "DROP DATABASE IF EXISTS \`$db\`; CREATE DATABASE \`$db\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
            CREATE USER IF NOT EXISTS '$db'@'localhost' IDENTIFIED BY '$pass'; ALTER USER '$db'@'localhost' IDENTIFIED BY '$pass';
            GRANT ALL PRIVILEGES ON \`$db\`.* TO '$db'@'localhost'; FLUSH PRIVILEGES;"
gunzip -c $f | mariadb "$db"
rm -f $f
R
ok "استيراد إلى $DB_NAME (البصمة مطابقة) بمستخدم وكلمة مرور جديدين"

# ---------- 5. الإعداد والروابط ----------
step "5. wp-config والروابط"
WPR=/tmp/wp-cli-$WP_CLI_VER.phar
rsh "test -f $WPR" 2>/dev/null || {
  src_phar=$(command -v wp || echo "${WP#php }")
  rsync -az -e "ssh ${SSH_OPTS[*]}" "$src_phar" "$DEST:$WPR"
}
replaced=$(rroot "$DEST_PATH" "$DB_NAME" "$DB_PASS" "$OLD_URL" "$NEW_URL" "$WPR" "$webuser" <<'R'
set -e
p=$1 db=$2 pass=$3 old=$4 new=$5 phar=$6 web=$7
w() { php "$phar" --allow-root --path="$p" --skip-plugins --skip-themes "$@"; }
w config set DB_NAME "$db" --quiet
w config set DB_USER "$db" --quiet
w config set DB_PASSWORD "$pass" --quiet
w config set DB_HOST localhost --quiet
total=0
if [ "$old" != "$new" ]; then
  oh=${old#*://} nh=${new#*://}
  # بالترتيب: الرابط الكامل، ثم النسخة الأخرى من البروتوكول، ثم //النطاق، ثم النسخة المهرّبة في JSON
  for pair in "$old|$new" "http://$oh|$new" "https://$oh|$new" "//$oh|//$nh" "http:\\/\\/$oh|${new//\//\\/}" "https:\\/\\/$oh|${new//\//\\/}"; do
    from=${pair%%|*} to=${pair#*|}
    [ "$from" = "$to" ] && continue
    n=$(w search-replace "$from" "$to" --all-tables-with-prefix --precise --skip-columns=guid --format=count 2>/dev/null || echo 0)
    total=$((total + n))
  done
fi
w rewrite flush --quiet 2>/dev/null || true
w cache flush --quiet 2>/dev/null || true
# الصلاحيات: الملفات 644 والمجلدات 755، و wp-config يقرؤه PHP فقط
if [ "$web" != none ]; then chown -R "$web:$web" "$p"; fi
find "$p" -type d -exec chmod 755 {} + ; find "$p" -type f -exec chmod 644 {} +
chmod 640 "$p/wp-config.php"
echo "$total"
R
)
ok "wp-config بإعدادات القاعدة الجديدة"
[[ $OLD_URL != "$NEW_URL" ]] && ok "استُبدل الرابط في $replaced موضعاً (search-replace آمن مع البيانات المسلسلة، والـ guid لم يُمس)"
ok "الصلاحيات: ملفات 644، مجلدات 755، wp-config 640، المالك $webuser"

# ---------- 6. التحقق ----------
step "6. التحقق"
# «الجدول العدد» لكل جدول بالبادئة، بعدّ فعلي COUNT(*) لا التقدير في information_schema
q="SELECT CONCAT('SELECT ''', table_name, ''', COUNT(*) FROM \`', table_name, '\`;') FROM information_schema.tables WHERE table_schema=DATABASE() AND table_name LIKE '${PREFIX//_/\\_}%' ORDER BY table_name"
mine=$(wpl db query "$q" --skip-column-names | wpl db query --skip-column-names)
theirs=$(rroot "$DB_NAME" "$PREFIX" <<'R'
db=$1 pre=$2
q="SELECT CONCAT('SELECT ''', table_name, ''', COUNT(*) FROM \`', table_name, '\`;') FROM information_schema.tables WHERE table_schema='$db' AND table_name LIKE '${pre//_/\\_}%' ORDER BY table_name"
mariadb -N "$db" -e "$q" | mariadb -N "$db"
R
)
ntab=$(wc -l <<<"$mine")
if [[ "$mine" == "$theirs" ]]; then
  ok "القاعدة: $ntab جدولاً، وعدد الصفوف متطابق في كل جدول ($(awk '{s+=$2} END{print s}' <<<"$mine") صفاً)"
else
  diff <(echo "$mine") <(echo "$theirs") | head -10 >&2
  die "عدد الصفوف يختلف في بعض الجداول (أعلاه)"
fi
# wp-config.php تغيّر عمداً (بيانات القاعدة الجديدة)، فلا يدخل المقارنة
left=$(rsync -aHn --delete --itemize-changes --exclude='/wp-content/cache/' --exclude='/wp-content/upgrade/' --exclude='/.maintenance' --exclude='/wp-config.php' \
  --no-perms --no-owner --no-group --rsync-path="sudo -n rsync" -e "ssh ${SSH_OPTS[*]}" "$SRC/" "$DEST:$DEST_PATH/" | grep -v '^\.d' | grep -c . || true)
((left == 0)) && ok "الملفات: $files ملفاً، لا فرق بين النسختين عدا wp-config.php (rsync --dry-run)" || die "$left ملفاً يختلف بين النسختين"

page=$(rroot "$NEW_HOST" <<'R'
code=$(curl -s -o /tmp/wpm-home.html -w '%{http_code}' -H "Host: $1" -H "X-Forwarded-Proto: https" http://127.0.0.1/)
title=$(php -r 'preg_match("~<title>(.*?)</title>~s", file_get_contents("/tmp/wpm-home.html"), $m); echo html_entity_decode(trim($m[1] ?? ""), ENT_QUOTES, "UTF-8");')
echo "$code|$title"; rm -f /tmp/wpm-home.html
R
)
code=${page%%|*}; title=${page#*|}
if [[ $code == 200 ]]; then ok "الصفحة الرئيسية على السيرفر الجديد: 200 «$title»"
else printf '  %s!%s الصفحة الرئيسية ردت %s (تأكد من إعداد Nginx للنطاق %s)\n' "$R" "$N" "$code" "$NEW_HOST"; fi
if [[ $OLD_URL != "$NEW_URL" ]]; then
  leftover=$(rroot "$DEST_PATH" "$WPR" "${OLD_URL#*://}" <<'R'
php "$2" --allow-root --path="$1" --skip-plugins --skip-themes search-replace "$3" "$3" --all-tables-with-prefix --skip-columns=guid --dry-run --format=count 2>/dev/null
R
)
  ((leftover == 0)) && ok "لا أثر للنطاق القديم في القاعدة (عدا عمود guid عمداً)" || info "بقي $leftover موضعاً فيه النطاق القديم"
fi

echo
echo "${G}${B}تم النقل في $(( $(date +%s) - T0 )) ثانية.${N} الموقع القديم لم يُمس."
cat <<EOF
الخطوات التالية:
  1. جرّب الموقع الجديد قبل تغيير DNS، من جهازك: أضف «IP-الجديد $NEW_HOST» إلى ملف hosts
  2. غيّر سجل A للنطاق إلى IP السيرفر الجديد
  3. بعد انتشار DNS: sudo certbot --nginx -d $NEW_HOST
  4. أبقِ القديم أسبوعاً ثم أوقفه
EOF
