-- =====================================================================
-- Demo: yarıda kesilen faiz tahakkuku kaldığı yerden devam eder (restart)
-- BANKDB kullanıcısıyla çalıştırılır. Ön koşul: 02_plsql/07_interest_pkg.sql
--
-- Demo günü: içinde bulunulan faiz döneminin ilk günü
-- (interest_pkg.period_start). O günün tahakkuku henüz yapılmamış olmalı;
-- yapılmışsa 1. adım "zaten tamam" der, demo yalnız idempotency'yi gösterir.
--
-- Senaryo:
--   1) İş 5. parçadan (5 x 10.000 hesap) sonra bilerek hata verir
--   2) Durum: 5 parça COMMIT edilmiş, checkpoint orada, GL kaydı YOK
--   3) Aynı çağrı tekrar: 6. parçadan devam eder, gün tamamlanır
--   4) Kontrol: yazılan satır = beklenen hesap sayısı, çift kayıt yok
--   5) Üçüncü çağrı hiçbir şey yapmaz (idempotent)
-- =====================================================================

SET SERVEROUTPUT ON
SET LINESIZE 200
COLUMN error_text FORMAT A80

PROMPT 1) 5. parçadan sonra bilerek hata (fault injection)
BEGIN
    interest_pkg.accrue_day(interest_pkg.period_start(TRUNC(SYSDATE) - 1), p_fail_after_chunk => 5);
EXCEPTION
    WHEN OTHERS THEN
        DBMS_OUTPUT.PUT_LINE('Beklenen hata: ' || SQLERRM);
END;
/

PROMPT 2) Durum: FAILED, last_key = 5. parçanın sonu, 50.000 satır; GL kaydı henüz yok
SELECT business_date, status, last_key, chunks_done, rows_done, restarts, error_text
  FROM batch_run
 WHERE batch_name = 'ACCRUAL'
   AND business_date = interest_pkg.period_start(TRUNC(SYSDATE) - 1);

SELECT (SELECT COUNT(*) FROM interest_accrual
         WHERE accrual_date = interest_pkg.period_start(TRUNC(SYSDATE) - 1)) AS accrual_rows,
       (SELECT COUNT(*) FROM txn
         WHERE txn_ref = 'ACR-' || TO_CHAR(interest_pkg.period_start(TRUNC(SYSDATE) - 1), 'YYYYMMDD')) AS gl_txn
  FROM dual;

PROMPT 3) Aynı çağrı, hata parametresi olmadan: kaldığı yerden devam
EXEC interest_pkg.accrue_day(interest_pkg.period_start(TRUNC(SYSDATE) - 1))

PROMPT 4) Sonuç: OK, restarts = 1; yazılan = beklenen; çift kayıt = 0
SELECT business_date, status, last_key, chunks_done, rows_done, restarts
  FROM batch_run
 WHERE batch_name = 'ACCRUAL'
   AND business_date = interest_pkg.period_start(TRUNC(SYSDATE) - 1);

-- Beklenen: o gün açık olup gün sonu bakiyesi > 0 olan vadeli hesaplar
-- (paketten bağımsız sayım; atlanan parça olsaydı sayılar tutmazdı)
WITH d AS (SELECT interest_pkg.period_start(TRUNC(SYSDATE) - 1) AS day,
                  CAST(interest_pkg.period_start(TRUNC(SYSDATE) - 1) + 1 AS TIMESTAMP) AS next_ts
             FROM dual)
SELECT (SELECT COUNT(*) FROM interest_accrual ia, d WHERE ia.accrual_date = d.day) AS written,
       (SELECT COUNT(*)
          FROM account a, d
         WHERE a.account_type = 'S'
           AND a.opened_at < d.next_ts
           AND (a.closed_at IS NULL OR a.closed_at >= d.next_ts)
           AND a.balance - NVL((SELECT SUM(CASE le.dc_flag WHEN 'C' THEN le.amount ELSE -le.amount END)
                                  FROM ledger_entry le
                                 WHERE le.account_id = a.account_id
                                   AND le.entry_at  >= d.next_ts), 0) > 0) AS expected,
       (SELECT COUNT(*) - COUNT(DISTINCT ia.account_id)
          FROM interest_accrual ia, d WHERE ia.accrual_date = d.day) AS duplicates
  FROM dual;

PROMPT GL kaydı: D 780 Faiz Giderleri / C 381 Gider Tahakkukları, tutar = tahakkuk toplamı
SELECT t.txn_ref, t.amount, g.gl_code, l.dc_flag, l.amount AS entry_amount
  FROM txn t
  JOIN ledger_entry l ON l.txn_id = t.txn_id
  JOIN gl_account g   ON g.gl_account_id = l.gl_account_id
 WHERE t.txn_ref = 'ACR-' || TO_CHAR(interest_pkg.period_start(TRUNC(SYSDATE) - 1), 'YYYYMMDD')
 ORDER BY l.dc_flag DESC;

PROMPT 5) Üçüncü çağrı: "zaten tamam, atlandı" (idempotent)
EXEC interest_pkg.accrue_day(interest_pkg.period_start(TRUNC(SYSDATE) - 1))
