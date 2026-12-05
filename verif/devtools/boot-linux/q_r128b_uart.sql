SELECT u.line_no, u.cycle, u.ktime, u.text
FROM uart u
JOIN run r ON r.id=u.run_id
WHERE r.tag='hyp8-osbi-scalar-r128b'
ORDER BY u.line_no DESC
LIMIT 20;
