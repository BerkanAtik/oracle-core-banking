-- 26ai
-- =====================================================================
-- Şema yetkisi (schema privilege): denetçiye tek komutla bütün şema
-- 19c'de yok (23ai ile geldi). 19c yolu 02_plsql/06_security_policies.sql
-- içinde: her tabloya ayrı GRANT READ, yeni tablo gelince yeniden çalıştırılır.
--
-- Fark:
--   19c  : GRANT READ ON customer TO auditor;  ... (tablo sayısı kadar)
--          Yeni tablo eklenince denetçi onu göremez, biri unutursa açık kalır.
--   26ai : GRANT READ ANY TABLE ON SCHEMA bankdb TO auditor;
--          Şemaya sonradan eklenen tablolar da kendiliğinden kapsanır.
--          "ANY" yalnız bu şemayla sınırlıdır; SYS vb. şemalara uzanmaz.
--
-- PowerShell'den:
--   sqlplus -S -L /nolog "@26ai/02_schema_privileges.sql" $env:BANK_DEMO_PASSWORD $env:BANKDB_PASSWORD
-- Geri dönüş: REVOKE READ ANY TABLE ON SCHEMA bankdb FROM auditor;
--   sonra 02_plsql/06_security_policies.sql yeniden çalıştırılır.
-- =====================================================================

WHENEVER SQLERROR CONTINUE
SET VERIFY OFF
SET SERVEROUTPUT ON
SET LINESIZE 120

CONNECT bankdb/"&2"@localhost:1521/FREEPDB1

-- 1) Tablo tablo verilmiş okuma yetkilerini geri al
BEGIN
    FOR p IN (SELECT table_name FROM user_tab_privs_made
               WHERE grantee = 'AUDITOR' AND privilege = 'READ')
    LOOP
        EXECUTE IMMEDIATE 'REVOKE READ ON ' || p.table_name || ' FROM auditor';
    END LOOP;
END;
/
SELECT COUNT(*) AS auditor_table_grants FROM user_tab_privs_made WHERE grantee = 'AUDITOR';

-- 2) Yerine tek bir şema yetkisi. Şema sahibi kendi şeması için verebilir.
GRANT READ ANY TABLE ON SCHEMA bankdb TO auditor;

-- 3) Kanıt: yeni bir tablo aç, denetçiye ayrıca GRANT verme
CREATE TABLE schema_priv_demo (id NUMBER, note VARCHAR2(30));
INSERT INTO schema_priv_demo VALUES (1, 'grant verilmedi');
COMMIT;

CONNECT auditor_01/"&1"@localhost:1521/FREEPDB1
COL privilege FORMAT A16
COL schema    FORMAT A8
PROMPT -- Oturumda acik sema yetkileri (rol uzerinden):
SELECT privilege, schema FROM session_schema_privs;
PROMPT -- Yeni tablo, ayri GRANT olmadan okunur (1 satir beklenir):
SELECT * FROM bankdb.schema_priv_demo;
PROMPT -- VPD hala gecerli: denetci tum subeleri gorur
SELECT COUNT(DISTINCT branch_id) AS sube_sayisi FROM bankdb.customer;
PROMPT -- Sema yetkisi yalniz okuma: yazamaz (ORA-41900 beklenir):
INSERT INTO bankdb.schema_priv_demo VALUES (2, 'yazilamaz');

CONNECT bankdb/"&2"@localhost:1521/FREEPDB1
DROP TABLE schema_priv_demo PURGE;

DISCONNECT
EXIT
