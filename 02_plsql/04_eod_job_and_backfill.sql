-- =====================================================================
-- Gün sonu işi (scheduler job), geçmişi doldurma (backfill) ve kontroller
-- BANKDB kullanıcısıyla çalıştırılır.
-- Ön koşul: 01_schema/05_branch_daily_summary.sql, 02_plsql/03_eod_pkg.sql
--
-- Yeniden çalıştırılabilir: job düşürülüp yeniden kurulur; backfill her
-- günün özetini silip baştan yazdığı için aynı sonucu verir.
-- =====================================================================

SET SERVEROUTPUT ON
SET TIMING ON

-- 1) Her gece 00:30'da bir önceki günü kapatan job
--    (CREATE JOB yetkisi 00_setup betiğinde BANKDB'ye verilmiştir)
--    Aşama 6'da 02_plsql/09_eod_batch_job.sql job'ın eylemini bütün gece
--    zincirine (EOD_BATCH_PKG.run_eod: faiz + gün kapatma) çevirir. Bu betik
--    sonradan yeniden çalıştırılırsa zincir sessizce yalnız gün kapatmaya
--    dönmesin diye: paket kuruluysa job doğrudan run_eod ile kurulur.
DECLARE
    v_action  VARCHAR2(200)  := 'BEGIN eod_pkg.close_day(TRUNC(SYSDATE) - 1); END;';
    v_comment VARCHAR2(200)  := 'Her gece 00:30''da bir önceki günün şube özetini yazar (gün sonu).';
    v_cnt     PLS_INTEGER;
BEGIN
    SELECT COUNT(*) INTO v_cnt
      FROM user_objects
     WHERE object_name = 'EOD_BATCH_PKG' AND object_type = 'PACKAGE BODY';
    IF v_cnt > 0 THEN
        v_action  := 'BEGIN eod_batch_pkg.run_eod; END;';
        v_comment := 'Her gece 00:30: kaçırılan günler dahil tahakkuk, dönem sonu faiz ödemesi ve gün kapatma.';
    END IF;

    FOR j IN (SELECT job_name
                FROM user_scheduler_jobs
               WHERE job_name = 'EOD_CLOSE_DAY_JOB')
    LOOP
        DBMS_SCHEDULER.DROP_JOB(job_name => j.job_name, force => TRUE);
    END LOOP;

    DBMS_SCHEDULER.CREATE_JOB(
        job_name        => 'EOD_CLOSE_DAY_JOB',
        job_type        => 'PLSQL_BLOCK',
        job_action      => v_action,
        -- Saat dilimi bölge adıyla verilir. start_date boşsa Oracle oturumun
        -- saat dilimine bakar; sqlplus yalnız '+03:00' gönderdiği için
        -- Scheduler varsayılanına (US/Pacific) düşer ve job 11:30'da çalışır.
        start_date      => SYSTIMESTAMP AT TIME ZONE 'Europe/Istanbul',
        repeat_interval => 'FREQ=DAILY;BYHOUR=0;BYMINUTE=30',
        enabled         => TRUE,
        comments        => v_comment);
END;
/

-- 2) Geçmişi doldurma: ilk işlemden dünün sonuna kadar her gün kapatılır.
--    ~750 gün; Free sürümde birkaç dakika sürebilir. Her gün kendi COMMIT'ini
--    yaptığı için yarıda kesilirse biten günler kalır, tekrar çalıştırılabilir.
DECLARE
    v_first DATE;
    v_last  DATE := TRUNC(SYSDATE) - 1;
BEGIN
    SELECT TRUNC(MIN(entry_at)) INTO v_first FROM ledger_entry;
    eod_pkg.close_range(v_first, v_last);
END;
/

-- Toplu doldurmadan sonra istatistik: yoksa optimizer tablonun boyutunu
-- bilmez ve bir aylık rapor için PK'de aralık okuması (INDEX RANGE SCAN)
-- yerine bütün tabloyu tarar. Sonraki günlerde Oracle'ın gece bakım işi
-- istatistikleri kendisi tazeler.
BEGIN
    DBMS_STATS.GATHER_TABLE_STATS(USER, 'BRANCH_DAILY_SUMMARY', cascade => TRUE);
    DBMS_STATS.GATHER_TABLE_STATS(USER, 'EOD_RUN_LOG', cascade => TRUE);
END;
/

-- 3) Kontroller

-- (a) Başarısız ya da yarım kalmış çalışma sayısı (0 beklenir)
SELECT COUNT(*) AS not_ok_runs
  FROM eod_run_log
 WHERE status <> 'OK';

-- (b) Son 3 kapanmış gün için mutabakat farkı toplamı (0 beklenir)
SELECT SUM(eod_pkg.reconcile_day(TRUNC(SYSDATE) - n)) AS last3_diff
  FROM (SELECT LEVEL AS n FROM dual CONNECT BY LEVEL <= 3);

-- (c) 2026-10 ayı tam ay mutabakatı: canlı sorgu ile özet iki yönlü MINUS
--     "no rows selected" beklenir
WITH live AS (
    SELECT a.branch_id,
           le.currency_code,
           SUM(CASE WHEN le.dc_flag = 'C' THEN le.amount ELSE 0 END) AS credit_total,
           SUM(CASE WHEN le.dc_flag = 'D' THEN le.amount ELSE 0 END) AS debit_total,
           COUNT(*) AS entry_count
      FROM ledger_entry le
      JOIN account a ON a.account_id = le.account_id
     WHERE le.entry_at >= TIMESTAMP '2026-10-01 00:00:00'
       AND le.entry_at <  TIMESTAMP '2026-11-01 00:00:00'
     GROUP BY a.branch_id, le.currency_code
), summ AS (
    SELECT branch_id,
           currency_code,
           SUM(credit_total) AS credit_total,
           SUM(debit_total)  AS debit_total,
           SUM(entry_count)  AS entry_count
      FROM branch_daily_summary
     WHERE business_date >= DATE '2026-10-01'
       AND business_date <  DATE '2026-11-01'
     GROUP BY branch_id, currency_code
)
SELECT * FROM (SELECT * FROM live MINUS SELECT * FROM summ)
UNION ALL
SELECT * FROM (SELECT * FROM summ MINUS SELECT * FROM live);

-- (d) Job durumu
SELECT job_name, enabled, next_run_date
  FROM user_scheduler_jobs
 WHERE job_name = 'EOD_CLOSE_DAY_JOB';
