-- =====================================================================
-- Aşama 8: Flashback Query, Flashback Table, Flashback Drop
-- BANKDB ile çalıştırılır. Yeniden çalıştırılabilir; sonunda veri ilk haline döner.
--   sqlplus -S -L "bankdb/<şifre>@localhost:1521/FREEPDB1" "@06_recovery/03_flashback_demo.sql"
-- Ön koşul: 06_recovery/01_enable_archivelog.sql (DBMS_FLASHBACK yetkisi)
--
-- Üçü de undo ya da geri dönüşüm kutusu (recycle bin) üzerinden çalışır;
-- yedekten geri yükleme gerekmez, saniyeler sürer:
--   * Flashback Query  : SELECT ... AS OF SCN/TIMESTAMP — tablonun geçmiş bir
--                        andaki hali. VERSIONS BETWEEN — bir satırın her sürümü.
--   * Flashback Table  : tabloyu geçmiş bir ana geri sarar (yanlış DELETE/UPDATE).
--   * Flashback Drop   : DROP edilen tabloyu geri getirir (recycle bin).
-- Sınır: Flashback Query/Table ancak undo'da o anın bilgisi duruyorsa çalışır
-- (undo_retention, burada undo tablespace 1,5 GB). Daha eskisi için ORA-01555.
-- Bu projede "bu hesap dün 14:00'te ne durumdaydı" sorusunun kalıcı cevabı
-- defterdir: bakiye - o andan sonraki LEDGER_ENTRY hareketleri (faiz
-- tahakkukunda kullanılan formül). Flashback, operasyon hatalarını dakikalar
-- içinde geri almak içindir. Yıllar geriye sürüm geçmişi gerekirse
-- Flashback Data Archive (Flashback Time Travel) kullanılır.
-- =====================================================================

SET SERVEROUTPUT ON SIZE UNLIMITED
SET PAGESIZE 100 LINESIZE 200 FEEDBACK OFF VERIFY OFF
WHENEVER SQLERROR EXIT FAILURE ROLLBACK

COLUMN account_id FORMAT 99999999
COLUMN balance    FORMAT 999G999G990D00
COLUMN anlik      FORMAT A22
COLUMN op         FORMAT A3

VARIABLE acc_a NUMBER
VARIABLE acc_b NUMBER
VARIABLE scn0  NUMBER
VARIABLE scn1  NUMBER
VARIABLE scn2  NUMBER
VARIABLE scn3  NUMBER

PROMPT
PROMPT ===== 1) FLASHBACK QUERY: bir hesabın geçmiş bakiyesi =====

-- Demo hesapları: aktif, vadesiz TRY, bakiyesi yeterli; deterministik seçim
BEGIN
    SELECT MIN(account_id), MAX(account_id) INTO :acc_a, :acc_b
      FROM (SELECT account_id
              FROM account
             WHERE account_type = 'C' AND currency_code = 'TRY' AND status = 'A'
               AND balance > 5000
               AND ORA_HASH(account_id, 9999, 88) = 0
             ORDER BY account_id
             FETCH FIRST 2 ROWS ONLY);
END;
/

-- Her adımda SCN (system change number: veritabanının işlem saati) alınır.
-- AS OF TIMESTAMP de olur, ama zaman-SCN eşlemesi ~3 sn hassasiyetlidir;
-- saniyeler içindeki demo için SCN kesin sonuç verir.
DECLARE
    v_txn txn.txn_id%TYPE;
    v_tag VARCHAR2(20) := TO_CHAR(SYSTIMESTAMP, 'YYYYMMDDHH24MISSFF3');
BEGIN
    :scn0 := DBMS_FLASHBACK.GET_SYSTEM_CHANGE_NUMBER;
    transfer_pkg.transfer('FBQ-' || v_tag || '-1', :acc_a, :acc_b, 1000, 'MOBILE', 'Flashback demo', v_txn);
    COMMIT;
    :scn1 := DBMS_FLASHBACK.GET_SYSTEM_CHANGE_NUMBER;
    transfer_pkg.transfer('FBQ-' || v_tag || '-2', :acc_a, :acc_b, 250, 'MOBILE', 'Flashback demo', v_txn);
    COMMIT;
    :scn2 := DBMS_FLASHBACK.GET_SYSTEM_CHANGE_NUMBER;
    -- geri gönderim: demo sonunda bakiyeler başlangıçtaki gibi
    transfer_pkg.transfer('FBQ-' || v_tag || '-3', :acc_b, :acc_a, 1250, 'MOBILE', 'Flashback demo (iade)', v_txn);
    COMMIT;
    :scn3 := DBMS_FLASHBACK.GET_SYSTEM_CHANGE_NUMBER;
END;
/

PROMPT >> A hesabının bakiyesi dört farklı anda (AS OF SCN)
SELECT 'işlemlerden önce' AS anlik, balance FROM account AS OF SCN :scn0 WHERE account_id = :acc_a
UNION ALL
SELECT '1.000 TL sonrası', balance FROM account AS OF SCN :scn1 WHERE account_id = :acc_a
UNION ALL
SELECT '250 TL sonrası', balance FROM account AS OF SCN :scn2 WHERE account_id = :acc_a
UNION ALL
SELECT 'şimdi (iade sonrası)', balance FROM account WHERE account_id = :acc_a;

PROMPT
PROMPT >> Satırın sürümleri (VERSIONS BETWEEN): her COMMIT edilmiş değişiklik bir satır
SELECT versions_startscn - :scn0 AS scn_farki,
       versions_operation       AS op,
       balance
  FROM account VERSIONS BETWEEN SCN :scn0 AND :scn3
 WHERE account_id = :acc_a
 ORDER BY versions_startscn NULLS FIRST;

PROMPT
PROMPT >> Aynı soru defterden (kalıcı yöntem): bakiye - o andan sonraki hareketler
SELECT a.balance
       - NVL((SELECT SUM(CASE le.dc_flag WHEN 'C' THEN le.amount ELSE -le.amount END)
                FROM ledger_entry le
               WHERE le.account_id = a.account_id
                 AND le.entry_at  >= SCN_TO_TIMESTAMP(:scn0)), 0) AS balance
  FROM account a
 WHERE a.account_id = :acc_a;

PROMPT
PROMPT ===== 2) FLASHBACK TABLE: yanlışlıkla silinen faiz tarifesi =====

-- Güvenlik kopyası: demo yarıda kalırsa tarife buradan geri konur
BEGIN
    EXECUTE IMMEDIATE 'DROP TABLE fb_interest_rate_bak PURGE';
EXCEPTION
    WHEN OTHERS THEN
        IF SQLCODE <> -942 THEN RAISE; END IF;
END;
/
CREATE TABLE fb_interest_rate_bak AS SELECT * FROM interest_rate;

-- FLASHBACK TABLE satırları yeniden yazar; rowid değişebileceği için
-- tablo bunu açıkça izin vermeli (ROW MOVEMENT). Sonda kapatılır.
ALTER TABLE interest_rate ENABLE ROW MOVEMENT;

EXEC :scn0 := DBMS_FLASHBACK.GET_SYSTEM_CHANGE_NUMBER

PROMPT >> Önce
SELECT COUNT(*) AS tarife_satiri FROM interest_rate;

-- "Yanlışlıkla" WHERE'siz DELETE ve COMMIT: ROLLBACK artık işe yaramaz
DELETE FROM interest_rate;
COMMIT;

PROMPT >> Hatalı DELETE + COMMIT sonrası
SELECT COUNT(*) AS tarife_satiri FROM interest_rate;

FLASHBACK TABLE interest_rate TO SCN :scn0;

PROMPT >> FLASHBACK TABLE sonrası
SELECT COUNT(*) AS tarife_satiri FROM interest_rate;

PROMPT >> Güvenlik kopyasıyla fark (0 olmalı: satırlar birebir aynı)
SELECT COUNT(*) AS fark
  FROM ((SELECT * FROM interest_rate MINUS SELECT * FROM fb_interest_rate_bak)
        UNION ALL
        (SELECT * FROM fb_interest_rate_bak MINUS SELECT * FROM interest_rate));

ALTER TABLE interest_rate DISABLE ROW MOVEMENT;
DROP TABLE fb_interest_rate_bak PURGE;

PROMPT
PROMPT ===== 3) FLASHBACK DROP: silinen tabloyu geri getirme =====

BEGIN
    EXECUTE IMMEDIATE 'DROP TABLE fb_demo_branch PURGE';
EXCEPTION
    WHEN OTHERS THEN
        IF SQLCODE <> -942 THEN RAISE; END IF;
END;
/
CREATE TABLE fb_demo_branch AS SELECT * FROM branch;
DROP TABLE fb_demo_branch;

PROMPT >> DROP sonrası geri dönüşüm kutusu
COLUMN original_name FORMAT A20
COLUMN object_name   FORMAT A32
SELECT original_name, object_name, operation, droptime
  FROM user_recyclebin
 WHERE original_name = 'FB_DEMO_BRANCH';

FLASHBACK TABLE fb_demo_branch TO BEFORE DROP;

PROMPT >> Geri gelen tablo
SELECT (SELECT COUNT(*) FROM fb_demo_branch) AS geri_gelen,
       (SELECT COUNT(*) FROM branch)         AS orijinal
  FROM dual;

-- PURGE: geri dönüşüm kutusuna gitmeden kalıcı silme (demo temizliği)
DROP TABLE fb_demo_branch PURGE;

EXIT
