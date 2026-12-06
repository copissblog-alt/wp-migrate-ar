#!/bin/bash
# يحتاج: MariaDB و PHP و wp-cli هنا، ونسخة ووردبريس في $WP_SRC (git clone --depth 1 https://github.com/WordPress/WordPress /tmp/wordpress)
# موقع ووردبريس «قديم» حقيقي للتجربة: http://old-site.test
set -e
mariadb -e "DROP DATABASE IF EXISTS oldwp; CREATE DATABASE oldwp CHARACTER SET utf8mb4; CREATE USER IF NOT EXISTS 'oldwp'@'localhost' IDENTIFIED BY 'OldPass_123'; GRANT ALL ON oldwp.* TO 'oldwp'@'localhost';"
rm -rf /srv/oldsite && mkdir -p /srv/oldsite && cp -a ${WP_SRC:-/tmp/wordpress} /srv/oldsite/public
W() { wp --allow-root --quiet --path=/srv/oldsite/public "$@"; }
cd /srv/oldsite/public
W config create --dbname=oldwp --dbuser=oldwp --dbpass=OldPass_123 --dbhost=localhost --locale=ar --skip-check --force
W core install --url=http://old-site.test --title="مدونة التقنية" --admin_user=admin --admin_password=AdminPass_9 --admin_email=admin@old-site.test --skip-email
W option update blogdescription "دروس لينكس وووردبريس"
W rewrite structure '/%postname%/'
# صور حقيقية في مكتبة الوسائط (ووردبريس يولّد أحجامها ويخزن بياناتها مسلسلة)
python3 - <<'P'
from PIL import Image, ImageDraw
import random, os
os.makedirs('/tmp/wpimg', exist_ok=True)
random.seed(1)
for i in range(25):
    im = Image.new('RGB', (1600, 900), tuple(random.randint(0, 255) for _ in range(3)))
    d = ImageDraw.Draw(im)
    for _ in range(300):
        x, y = random.randint(0, 1600), random.randint(0, 900)
        d.ellipse([x, y, x + random.randint(10, 200), y + random.randint(10, 200)], fill=tuple(random.randint(0, 255) for _ in range(3)))
    im.save(f'/tmp/wpimg/photo-{i:02d}.jpg', quality=88)
P
ids=$(W media import /tmp/wpimg/*.jpg --porcelain | tr '\n' ' ')
set -- $ids
# 300 مقالة عربية فيها روابط داخلية وصور بالرابط القديم
python3 - > /tmp/posts.csv <<'P'
import random
random.seed(2)
topics = ['تثبيت Nginx', 'حماية SSH', 'تسريع ووردبريس', 'النسخ الاحتياطي', 'شهادة SSL', 'قواعد MariaDB', 'سكربتات Bash', 'جدار UFW']
for i in range(1, 301):
    t = random.choice(topics)
    print(f"{t} — الدرس {i}")
P
n=0
while IFS= read -r title; do
  n=$((n+1)); a=$(( (n % 25) + 1 )); prev=$(( n > 1 ? n - 1 : 1 ))
  url=$(W eval "echo wp_get_attachment_url(${!a});")
  W post create --post_status=publish --post_title="$title" --post_date="2025-$(printf %02d $(( (n % 12) + 1 )))-15 10:00:00" \
    --post_content="<p>هذا درس عن $title. راجع <a href=\"http://old-site.test/lesson-$prev/\">الدرس السابق</a> وصفحة <a href=\"http://old-site.test/about/\">من نحن</a>.</p><figure><img src=\"$url\" alt=\"صورة\"/></figure><p>$(printf 'نص الدرس التفصيلي %.0s' {1..40})</p>" --post_name="lesson-$n" >/dev/null
done < /tmp/posts.csv
W post create --post_type=page --post_status=publish --post_title="من نحن" --post_name=about --post_content="<p>موقعنا http://old-site.test منذ 2020.</p>"
# بيانات مسلسلة تحوي الرابط القديم: ودجت نص، وقائمة، وإعدادات القالب
W widget add text sidebar-1 --title="روابط" --text="<a href=\"http://old-site.test/about/\">من نحن</a> · <a href=\"http://old-site.test/lesson-1/\">ابدأ هنا</a>" 2>/dev/null || \
  W option update widget_text '{"2":{"title":"روابط","text":"<a href=\"http://old-site.test/about/\">من نحن</a>","filter":false,"visual":false},"_multiwidget":1}' --format=json
W menu create "الرئيسية" >/dev/null; W menu item add-custom "الرئيسية" "ابدأ هنا" "http://old-site.test/lesson-1/" >/dev/null
W option update qeeid_demo_settings '{"logo":"http://old-site.test/wp-content/uploads/logo.png","links":["http://old-site.test/about/","http://old-site.test/lesson-2/"],"label":"مدونة"}' --format=json
# مكتبة وسائط كبيرة: ملفات قديمة لا تحتاج قاعدة البيانات
python3 - <<'P'
import os, random
random.seed(3)
base = '/srv/oldsite/public/wp-content/uploads/2024'
for m in range(1, 13):
    d = f'{base}/{m:02d}'; os.makedirs(d, exist_ok=True)
    for i in range(30):
        open(f'{d}/archive-{i:03d}.jpg', 'wb').write(os.urandom(random.randint(60_000, 260_000)))
P
chown -R www-data:www-data /srv/oldsite/public
echo "posts: $(W post list --post_type=post --format=count)  attachments: $(W post list --post_type=attachment --format=count)"
du -sh /srv/oldsite/public /srv/oldsite/public/wp-content/uploads
