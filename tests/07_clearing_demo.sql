-- =====================================================================
-- Kart takası mutabakatı demosu: 2026-10-28
-- BANKDB ile, proje kök klasöründen çalıştırılır (NLS_LANG UTF-8 şart):
--   $env:NLS_LANG='AMERICAN_AMERICA.AL32UTF8'
--   sqlplus -S -L "bankdb/<şifre>@localhost:1521/FREEPDB1" "@tests/07_clearing_demo.sql"
-- Çıktı: benchmarks/results/clearing_demo.txt
--
-- Adımlar:
--   1) Takas dosyasını üret (simulate_network_file)
--   2) Mutabakat (reconcile), özet ve ilk 20 fark
--   3) Bağımsız doğrulama: farkları dosya/banka kümelerinden ayrıca say
--   4) Yeniden çalıştır: sayılar değişmemeli (idempotent)
--   5) Bozuk trailer / bozuk header'lı dosyalar: REJECTED
--
-- Yeniden çalıştırılabilir: aynı dosya adı üzerine yazılır, run'lar yenisiyle
-- değişir. TXN, LEDGER_ENTRY, GL_ACCOUNT'a yazılmaz.
-- Not: CLEARING_DIFF'te OPEN olmayan satır varsa 2) ve 4) -20307 verir
-- (operasyonun işi silinmesin diye).
-- =====================================================================

SET EXITCOMMIT OFF
WHENEVER SQLERROR EXIT FAILURE ROLLBACK
SET ECHO OFF
SET SERVEROUTPUT ON SIZE UNLIMITED FORMAT WRAPPED
SET PAGESIZE 100 LINESIZE 200 FEEDBACK OFF TIMING OFF TAB OFF TRIMSPOOL ON
COLUMN diff_type   FORMAT A18
COLUMN auth_ref    FORMAT A20
COLUMN network_ref FORMAT A16
COLUMN adet        FORMAT 999G990
COLUMN bank_tutar  FORMAT 999G999G999G990D00
COLUMN dosya_tutar FORMAT 999G999G999G990D00
COLUMN bank_amount FORMAT 999G999G990D00
COLUMN file_amount FORMAT 999G999G990D00
COLUMN file_name   FORMAT A32
COLUMN status      FORMAT A9
COLUMN error_text  FORMAT A110 WORD_WRAPPED

SPOOL benchmarks/results/clearing_demo.txt

PROMPT === 1) Takas dosyası üretimi ===
EXEC clearing_pkg.simulate_network_file(DATE '2026-10-28');

PROMPT
PROMPT === 2) Mutabakat ===
EXEC clearing_pkg.reconcile(DATE '2026-10-28');

PROMPT
PROMPT >> Run kaydı
COLUMN k FORMAT A22
COLUMN v FORMAT A60
SELECT k, v FROM (
    SELECT 1 n, 'file_name'      k, file_name                                         v FROM clearing_run WHERE business_date = DATE '2026-10-28' AND file_name = 'CARD_CLR_20261028.csv'
    UNION ALL SELECT 2,  'status',          status                                    FROM clearing_run WHERE business_date = DATE '2026-10-28' AND file_name = 'CARD_CLR_20261028.csv'
    UNION ALL SELECT 3,  'file_seq',        TO_CHAR(file_seq)                         FROM clearing_run WHERE business_date = DATE '2026-10-28' AND file_name = 'CARD_CLR_20261028.csv'
    UNION ALL SELECT 4,  'header_ok / trailer_ok', header_ok || ' / ' || trailer_ok   FROM clearing_run WHERE business_date = DATE '2026-10-28' AND file_name = 'CARD_CLR_20261028.csv'
    UNION ALL SELECT 5,  'trailer count/amount', trailer_count || ' / ' || TO_CHAR(trailer_amount, 'FM999G999G999G990D00') FROM clearing_run WHERE business_date = DATE '2026-10-28' AND file_name = 'CARD_CLR_20261028.csv'
    UNION ALL SELECT 6,  'file count/amount',    file_count || ' / ' || TO_CHAR(file_amount, 'FM999G999G999G990D00')       FROM clearing_run WHERE business_date = DATE '2026-10-28' AND file_name = 'CARD_CLR_20261028.csv'
    UNION ALL SELECT 7,  'bank count/amount',    bank_count || ' / ' || TO_CHAR(bank_amount, 'FM999G999G999G990D00')       FROM clearing_run WHERE business_date = DATE '2026-10-28' AND file_name = 'CARD_CLR_20261028.csv'
    UNION ALL SELECT 8,  'gl 336 (C) amount',    TO_CHAR(gl_amount, 'FM999G999G999G990D00')                                FROM clearing_run WHERE business_date = DATE '2026-10-28' AND file_name = 'CARD_CLR_20261028.csv'
    UNION ALL SELECT 9,  'matched / diff',       matched_count || ' / ' || diff_count                                      FROM clearing_run WHERE business_date = DATE '2026-10-28' AND file_name = 'CARD_CLR_20261028.csv'
) ORDER BY n;

PROMPT
PROMPT >> Tür başına fark özeti
SELECT d.diff_type, COUNT(*) AS adet, SUM(d.bank_amount) AS bank_tutar, SUM(d.file_amount) AS dosya_tutar
  FROM clearing_diff d JOIN clearing_run r ON r.run_id = d.run_id
 WHERE r.business_date = DATE '2026-10-28' AND r.file_name = 'CARD_CLR_20261028.csv'
 GROUP BY d.diff_type
 ORDER BY d.diff_type;

PROMPT
PROMPT >> İlk 20 fark satırı
SELECT d.diff_type, d.auth_ref, d.txn_id, d.bank_amount, d.file_amount, d.network_ref, d.status
  FROM clearing_diff d JOIN clearing_run r ON r.run_id = d.run_id
 WHERE r.business_date = DATE '2026-10-28' AND r.file_name = 'CARD_CLR_20261028.csv'
 ORDER BY d.diff_type, d.auth_ref
 FETCH FIRST 20 ROWS ONLY;

PROMPT
PROMPT === 3) Bağımsız doğrulama (paketten bağımsız küme işlemleriyle) ===
-- Dosya ve banka referansları ayrı ayrı okunur; küme farkı (MINUS) ile sayılır.
-- "beklenen" ile CLEARING_DIFF'teki adet aynı olmalı.
WITH f AS (
    SELECT f3 AS auth_ref, TO_NUMBER(f5, '999999999990.99') AS amount
      FROM card_clearing_ext EXTERNAL MODIFY (LOCATION ('CARD_CLR_20261028.csv'))
     WHERE rec_type = 'D'),
b AS (
    SELECT txn_ref AS auth_ref, amount FROM txn
     WHERE txn_type = 'CARD' AND status = 'C' AND value_date = DATE '2026-10-28'),
beklenen AS (
    SELECT 'MISSING_IN_BANK' AS diff_type, COUNT(*) AS adet
      FROM (SELECT auth_ref FROM f MINUS SELECT auth_ref FROM b)
    UNION ALL
    SELECT 'MISSING_IN_FILE', COUNT(*)
      FROM (SELECT auth_ref FROM b MINUS SELECT auth_ref FROM f)
    UNION ALL
    SELECT 'DUPLICATE_IN_FILE', COUNT(*) - COUNT(DISTINCT auth_ref) FROM f
    UNION ALL
    SELECT 'AMOUNT_MISMATCH', COUNT(*)
      FROM b JOIN (SELECT auth_ref, MIN(amount) AS amount FROM f GROUP BY auth_ref) fd ON fd.auth_ref = b.auth_ref
     WHERE fd.amount <> b.amount),
gercek AS (
    SELECT d.diff_type, COUNT(*) AS adet
      FROM clearing_diff d JOIN clearing_run r ON r.run_id = d.run_id
     WHERE r.business_date = DATE '2026-10-28' AND r.file_name = 'CARD_CLR_20261028.csv'
     GROUP BY d.diff_type)
SELECT e.diff_type, e.adet AS beklenen, NVL(g.adet, 0) AS gercek,
       CASE WHEN e.adet = NVL(g.adet, 0) THEN 'TUTUYOR' ELSE 'TUTMUYOR' END AS sonuc
  FROM beklenen e LEFT JOIN gercek g ON g.diff_type = e.diff_type
 ORDER BY e.diff_type;

PROMPT
PROMPT === 4) İkinci çağrı (idempotent): sayılar aynı kalmalı ===
DECLARE
    v_before VARCHAR2(400);
    v_after  VARCHAR2(400);
    v_run1   NUMBER;
    v_run2   NUMBER;
    v_runs   NUMBER;

    FUNCTION snap RETURN VARCHAR2 IS
        v VARCHAR2(400);
    BEGIN
        SELECT LISTAGG(diff_type || '=' || cnt, ', ') WITHIN GROUP (ORDER BY diff_type)
          INTO v
          FROM (SELECT d.diff_type, COUNT(*) AS cnt
                  FROM clearing_diff d JOIN clearing_run r ON r.run_id = d.run_id
                 WHERE r.business_date = DATE '2026-10-28' AND r.file_name = 'CARD_CLR_20261028.csv'
                 GROUP BY d.diff_type);
        RETURN v;
    END snap;

    FUNCTION cur_run RETURN NUMBER IS
        v NUMBER;
    BEGIN
        SELECT run_id INTO v FROM clearing_run
         WHERE business_date = DATE '2026-10-28' AND file_name = 'CARD_CLR_20261028.csv';
        RETURN v;
    END cur_run;
BEGIN
    v_before := snap;
    v_run1   := cur_run;
    clearing_pkg.reconcile(DATE '2026-10-28');
    v_after  := snap;
    v_run2   := cur_run;
    SELECT COUNT(*) INTO v_runs FROM clearing_run
     WHERE business_date = DATE '2026-10-28' AND file_name = 'CARD_CLR_20261028.csv';
    DBMS_OUTPUT.PUT_LINE('önce  : ' || v_before);
    DBMS_OUTPUT.PUT_LINE('sonra : ' || v_after);
    DBMS_OUTPUT.PUT_LINE('run_id ' || v_run1 || ' -> ' || v_run2 || ' (eski run silinip yenisi yazıldı), aynı dosya için run sayısı: ' || v_runs);
    DBMS_OUTPUT.PUT_LINE('sonuç: ' || CASE WHEN v_before = v_after AND v_runs = 1 THEN 'AYNI (idempotent)' ELSE 'FARKLI!' END);
END;
/

PROMPT
PROMPT === 5) Bozuk dosyalar: REJECTED ===
-- 5a) trailer'daki satır sayısı 1 fazla
EXEC clearing_pkg.simulate_network_file(DATE '2026-10-28', 'CARD_CLR_20261028_BAD.csv', 'TRAILER_COUNT');
-- 5b) header'daki tarih bir gün önce
EXEC clearing_pkg.simulate_network_file(DATE '2026-10-28', 'CARD_CLR_20261028_BADHDR.csv', 'HEADER_DATE');

DECLARE
    PROCEDURE try_reconcile (p_file IN VARCHAR2) IS
    BEGIN
        clearing_pkg.reconcile(DATE '2026-10-28', p_file);
        DBMS_OUTPUT.PUT_LINE('BEKLENMEYEN: ' || p_file || ' reddedilmedi!');
    EXCEPTION
        WHEN OTHERS THEN
            DBMS_OUTPUT.PUT_LINE('Hata yakalandı (' || p_file || '): ' || SQLCODE);
            DBMS_OUTPUT.PUT_LINE('  ' || SUBSTR(SQLERRM, 1, 300));
    END try_reconcile;
BEGIN
    try_reconcile('CARD_CLR_20261028_BAD.csv');
    try_reconcile('CARD_CLR_20261028_BADHDR.csv');
END;
/

PROMPT
PROMPT >> 2026-10-28 için tüm run kayıtları
SELECT r.file_name, r.status, r.header_ok, r.trailer_ok, r.trailer_count, r.file_count, r.diff_count,
       (SELECT COUNT(*) FROM clearing_diff d WHERE d.run_id = r.run_id) AS fark_satiri
  FROM clearing_run r
 WHERE r.business_date = DATE '2026-10-28'
 ORDER BY r.file_name;

PROMPT
PROMPT >> REJECTED nedenleri
SELECT file_name, error_text
  FROM clearing_run
 WHERE business_date = DATE '2026-10-28' AND status = 'REJECTED'
 ORDER BY file_name;

SPOOL OFF
EXIT
