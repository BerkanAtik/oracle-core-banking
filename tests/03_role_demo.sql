-- =====================================================================
-- Aşama 5 demo: aynı sorgu, dört kullanıcı, dört farklı sonuç
-- PowerShell'den (şifreler ortam değişkeninden, ekrana yazılmaz):
--   sqlplus -S -L /nolog "@tests/03_role_demo.sql" $env:BANK_DEMO_PASSWORD $env:BANKDB_PASSWORD
--
-- Beklenen:
--   teller_0001  yalnız 0001 şubesi, TCKN *******1234
--   teller_0002  yalnız 0002 şubesi, TCKN *******1234
--   mgr_0001     yalnız 0001 şubesi, TCKN açık; 0001'deki müşteriyi
--                güncelleyebilir, 0002'dekini göremediği için 0 satır
--   auditor_01   bütün şubeler; denetim kaydını okur ama silemez
--   bankdb       denetim kaydını o da silemez (immutable)
--
-- Beklenen hatalar bilerek tetiklenir (ORA-01031/ORA-41900, ORA-00942, ORA-05715);
-- betik durmaz. 23ai+ yetki eksikliğinde ORA-01031 yerine ORA-41900 verir
-- ("missing UPDATE privilege on ...": hangi yetkinin eksik olduğunu söyler).
-- =====================================================================

WHENEVER SQLERROR CONTINUE
SET VERIFY OFF
SET FEEDBACK ON
SET LINESIZE 140
SET PAGESIZE 100

COL rol          FORMAT A15
COL sube         FORMAT A5
COL national_id  FORMAT A11
COL first_name   FORMAT A12
COL last_name    FORMAT A12
COL db_user      FORMAT A12
COL column_name  FORMAT A10
COL old_value    FORMAT A12
COL new_value    FORMAT A12
COL changed_at   FORMAT A23

-- 0) Örnek müşteriler: 0001 ve 0002 şubelerinden birer tane
CONNECT bankdb/"&2"@localhost:1521/FREEPDB1
COL c1 NEW_VALUE c1 NOPRINT
COL c2 NEW_VALUE c2 NOPRINT
SELECT MIN(CASE b.branch_code WHEN '0001' THEN c.customer_id END) AS c1,
       MIN(CASE b.branch_code WHEN '0002' THEN c.customer_id END) AS c2
  FROM customer c JOIN branch b ON b.branch_id = c.branch_id
 WHERE b.branch_code IN ('0001', '0002');

PROMPT
PROMPT ===================== 1) TELLER_0001 (gise, sube 0001) =====================
CONNECT teller_0001/"&1"@localhost:1521/FREEPDB1
SELECT SYS_CONTEXT('BANK_CTX', 'STAFF_ROLE') rol, SYS_CONTEXT('BANK_CTX', 'BRANCH_ID') sube FROM dual;
SELECT COUNT(*) AS gorunen_musteri, COUNT(DISTINCT branch_id) AS sube_sayisi FROM bankdb.customer;
SELECT customer_id, national_id, first_name, last_name, branch_id
  FROM bankdb.customer WHERE customer_id IN (&c1, &c2) ORDER BY customer_id;
PROMPT -- Gise musteri bilgisi degistiremez (19c: ORA-01031, 23ai+: ORA-41900 beklenir):
UPDATE bankdb.customer SET phone = '05550000000' WHERE customer_id = &c1;
PROMPT -- Gise denetim kaydini goremez (ORA-00942 beklenir):
SELECT COUNT(*) FROM bankdb.audit_log;

PROMPT
PROMPT ===================== 2) TELLER_0002 (gise, sube 0002) =====================
CONNECT teller_0002/"&1"@localhost:1521/FREEPDB1
SELECT SYS_CONTEXT('BANK_CTX', 'STAFF_ROLE') rol, SYS_CONTEXT('BANK_CTX', 'BRANCH_ID') sube FROM dual;
SELECT COUNT(*) AS gorunen_musteri, COUNT(DISTINCT branch_id) AS sube_sayisi FROM bankdb.customer;
SELECT customer_id, national_id, first_name, last_name, branch_id
  FROM bankdb.customer WHERE customer_id IN (&c1, &c2) ORDER BY customer_id;

PROMPT
PROMPT ===================== 3) MGR_0001 (sube muduru, sube 0001) =====================
CONNECT mgr_0001/"&1"@localhost:1521/FREEPDB1
SELECT SYS_CONTEXT('BANK_CTX', 'STAFF_ROLE') rol, SYS_CONTEXT('BANK_CTX', 'BRANCH_ID') sube FROM dual;
SELECT COUNT(*) AS gorunen_musteri, COUNT(DISTINCT branch_id) AS sube_sayisi FROM bankdb.customer;
SELECT customer_id, national_id, first_name, last_name, branch_id
  FROM bankdb.customer WHERE customer_id IN (&c1, &c2) ORDER BY customer_id;
PROMPT -- Kendi subesindeki musterinin telefonu (1 satir beklenir):
UPDATE bankdb.customer
   SET phone = '0555' || TO_CHAR(SYSTIMESTAMP, 'HH24MISSFF1')
 WHERE customer_id = &c1;
PROMPT -- Baska subedeki musteri: VPD satiri gizler (0 satir beklenir):
UPDATE bankdb.customer
   SET phone = '05550000000'
 WHERE customer_id = &c2;
COMMIT;

PROMPT
PROMPT ===================== 4) AUDITOR_01 (denetci, tum subeler) =====================
CONNECT auditor_01/"&1"@localhost:1521/FREEPDB1
SELECT SYS_CONTEXT('BANK_CTX', 'STAFF_ROLE') rol, SYS_CONTEXT('BANK_CTX', 'BRANCH_ID') sube FROM dual;
SELECT COUNT(*) AS gorunen_musteri, COUNT(DISTINCT branch_id) AS sube_sayisi FROM bankdb.customer;
SELECT customer_id, national_id, first_name, last_name, branch_id
  FROM bankdb.customer WHERE customer_id IN (&c1, &c2) ORDER BY customer_id;
PROMPT -- Mudurun az onceki degisikligi denetim kaydinda:
SELECT TO_CHAR(changed_at, 'YYYY-MM-DD HH24:MI:SS.FF3') changed_at,
       db_user, operation, column_name, old_value, new_value
  FROM bankdb.audit_log
 WHERE table_name = 'CUSTOMER' AND row_key = TO_CHAR(&c1)
 ORDER BY audit_id DESC
 FETCH FIRST 3 ROWS ONLY;
PROMPT -- Denetci kaydi silemez (19c: ORA-01031, 23ai+: ORA-41900 beklenir):
DELETE FROM bankdb.audit_log;

PROMPT
PROMPT ===================== 5) BANKDB (sema sahibi) =====================
CONNECT bankdb/"&2"@localhost:1521/FREEPDB1
PROMPT -- Sahip bile denetim kaydini degistiremez (ORA-05715 beklenir):
UPDATE audit_log SET db_user = 'BASKASI' WHERE row_key = TO_CHAR(&c1);
DELETE FROM audit_log WHERE row_key = TO_CHAR(&c1);
ROLLBACK;

DISCONNECT
EXIT
