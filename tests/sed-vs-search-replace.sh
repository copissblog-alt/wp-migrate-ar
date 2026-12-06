#!/bin/bash
# مقارنة: sed على ملف SQL مقابل wp search-replace — كم قيمة مسلسلة تنكسر؟
# يعمل على الموقع التجريبي من make-old-site.sh
set -e
W() { wp --allow-root --path=/srv/oldsite/public --skip-plugins --skip-themes "$@"; }
W db export /tmp/old.sql --quiet
sed 's#http://old-site.test#http://example.com#g' /tmp/old.sql > /tmp/naive.sql
mariadb -e "DROP DATABASE IF EXISTS naive; CREATE DATABASE naive CHARACTER SET utf8mb4; GRANT ALL ON naive.* TO 'oldwp'@'localhost'"
mariadb naive < /tmp/naive.sql
php "$(dirname "$0")/serialized-check.php" naive
