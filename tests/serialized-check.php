<?php
// الاستعمال: php serialized-check.php DBNAME — يعدّ القيم المسلسلة التي فيها example.com ولا تُفك
// يعدّ القيم المسلسلة التي فيها رابط ولا تُفك بعد الاستبدال
[$db] = array_slice($argv, 1);
$pdo = $db === 'wp_site' ? new PDO('mysql:unix_socket=/run/mysqld/mysqld.sock;dbname=wp_site;charset=utf8mb4', 'root', '') : new PDO("mysql:host=localhost;dbname=$db;charset=utf8mb4", 'oldwp', 'OldPass_123');
$rows = [];
foreach (['SELECT option_name n, option_value v FROM wp_options', 'SELECT CONCAT(post_id, ":", meta_key) n, meta_value v FROM wp_postmeta'] as $sql)
    foreach ($pdo->query($sql) as $r) $rows[] = $r;
$ser = $broken = 0; $names = [];
foreach ($rows as $r) {
    if (!preg_match('/^[aOs]:\d+:/', $r['v']) || !str_contains($r['v'], 'example.com')) continue;
    $ser++;
    if (@unserialize($r['v']) === false && $r['v'] !== 'b:0;') { $broken++; $names[] = $r['n']; }
}
echo "$db: قيم مسلسلة فيها الرابط الجديد: {$ser}، لا تُفك: {$broken}" . ($names ? ' (' . implode('، ', $names) . ')' : '') . "\n";
