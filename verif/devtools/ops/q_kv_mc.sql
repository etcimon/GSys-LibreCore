SELECT r.tag, r.test, k.section, k.key, k.value
FROM kv k JOIN run r ON r.id=k.run_id
WHERE r.tag IN ('hyp8-witness-zicclsmfix', 'hyp8-witness-fast-openwrt', 'hyp8-witness-physdbg', 'mc-pipefix-brfix-t1', 'mc-pipefix-smpfix-t1')
  AND k.section IN ('mc_cache', 'mc_hub', 'smt-drain', 'sleep')
ORDER BY r.id DESC, k.section, k.key
LIMIT 80;
