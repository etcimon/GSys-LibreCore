SELECT u.line_no, u.cycle, u.ktime, u.text
FROM uart u
JOIN run r ON r.id=u.run_id
WHERE r.tag='hyp8-osbi-scalar-r127m'
  AND u.cycle BETWEEN 345000000 AND 375000000
ORDER BY u.line_no;
