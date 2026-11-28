-- =====================================================================
-- Gece işini yeni gün sonu zincirine bağlama ve faiz tahakkukunu doldurma
-- BANKDB kullanıcısıyla çalıştırılır. Yeniden çalıştırılabilir.
-- Ön koşul: 02_plsql/08_eod_batch_pkg.sql
--
-- run_eod kaçırılan günleri kendisi bulur: ilk çalıştırmada içinde
-- bulunulan faiz döneminin başından (son faiz ödemesinin ertesi) düne kadar
-- her günün tahakkukunu yazar. Ayrı bir backfill betiği gerekmez; gece işi
-- bir hafta çalışmasa da ilk çalıştığı gece aynı şeyi yapar.
-- =====================================================================

SET SERVEROUTPUT ON
SET TIMING ON

-- 1) Job artık yalnız close_day'i değil, bütün zinciri çağırır
--    (job 04_eod_job_and_backfill.sql'de kuruldu; burada yalnız eylemi değişir)
BEGIN
    DBMS_SCHEDULER.SET_ATTRIBUTE(
        name      => 'EOD_CLOSE_DAY_JOB',
        attribute => 'job_action',
        value     => 'BEGIN eod_batch_pkg.run_eod; END;');
    DBMS_SCHEDULER.SET_ATTRIBUTE(
        name      => 'EOD_CLOSE_DAY_JOB',
        attribute => 'comments',
        value     => 'Her gece 00:30: kaçırılan günler dahil tahakkuk, dönem sonu faiz ödemesi ve gün kapatma.');
END;
/

-- 2) Bugüne kadar eksik kalan günler (ilk çalıştırmada: dönem başından düne)
EXEC eod_batch_pkg.run_eod

SET TIMING OFF

-- 3) Kontroller
PROMPT Tahakkuk işleri (her gün OK, restarts sütunu yarıda kalıp devam edenleri gösterir)
SELECT business_date, status, chunks_done, rows_done, restarts,
       ROUND(EXTRACT(SECOND FROM (finished_at - started_at))
             + 60 * EXTRACT(MINUTE FROM (finished_at - started_at)), 1) AS sec
  FROM batch_run
 WHERE batch_name = 'ACCRUAL'
 ORDER BY business_date;

PROMPT Tahakkuk satırları = günlük GL kaydı (fark 0 olmalı)
SELECT ia.accrual_date, COUNT(*) AS accounts,
       ROUND(SUM(ia.accrued_amount), 2) AS accrued,
       t.amount AS gl_posted,
       ROUND(SUM(ia.accrued_amount), 2) - NVL(t.amount, 0) AS diff
  FROM interest_accrual ia
  LEFT JOIN txn t ON t.txn_ref = 'ACR-' || TO_CHAR(ia.accrual_date, 'YYYYMMDD')
 GROUP BY ia.accrual_date, t.amount
 ORDER BY ia.accrual_date;

PROMPT 381 Gider Tahakkukları bakiyesi = dönemdeki tahakkuklar toplamı
SELECT g.gl_code, g.balance,
       (SELECT SUM(amount) FROM txn WHERE txn_ref LIKE 'ACR-%') AS accrued_total
  FROM gl_account g
 WHERE g.gl_code = '381';

SELECT job_name, job_action, enabled, state FROM user_scheduler_jobs;
