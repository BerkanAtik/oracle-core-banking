-- Aşama 5: roller, demo personel kullanıcıları ve güvenlik yetkileri
-- SYSDBA ile çalıştırılır (yalnız kurulum için). Şifre ortam değişkeninden
-- argüman olarak gelir, ekrana ve dosyaya yazılmaz:
--   $env:ORACLE_SID='FREE'; sqlplus -S -L "/ as sysdba" "@00_setup/03_security_setup.sql" $env:BANK_DEMO_PASSWORD
--
-- Yeniden çalıştırılabilir: kullanıcılar ve roller silinip baştan açılır.
-- Rol silinince ona verilmiş tablo yetkileri de gider; bu betikten sonra
-- 02_plsql/06_security_policies.sql yeniden çalıştırılmalıdır.
--
-- En az yetki ilkesi:
--   * Personel kullanıcıları hiçbir nesneye sahip değildir, yalnız oturum
--     açar; ne görebilecekleri rollerine BANKDB'nin verdiği yetkilerle belirlenir.
--   * BANKDB'ye CREATE ANY CONTEXT verilmez; context'i SYS açar ve
--     yalnız BANKDB.SEC_CTX_PKG paketine bağlar.

WHENEVER SQLERROR EXIT FAILURE
SET VERIFY OFF

ALTER SESSION SET CONTAINER = FREEPDB1;
-- Konteyner değişince oturumun paket durumu (DBMS_OUTPUT) sıfırlanır:
-- SERVEROUTPUT bu yüzden geçişten sonra açılır
SET SERVEROUTPUT ON

-- 1) Temizlik (19c'de DROP ... IF EXISTS yok; hata yakalanır)
BEGIN
    FOR u IN (SELECT username FROM dba_users
               WHERE username IN ('TELLER_0001', 'TELLER_0002', 'MGR_0001', 'AUDITOR_01'))
    LOOP
        EXECUTE IMMEDIATE 'DROP USER ' || u.username || ' CASCADE';
    END LOOP;
    FOR r IN (SELECT role FROM dba_roles
               WHERE role IN ('TELLER', 'BRANCH_MANAGER', 'AUDITOR'))
    LOOP
        EXECUTE IMMEDIATE 'DROP ROLE ' || r.role;
    END LOOP;
END;
/

-- 2) Roller: gişe, şube müdürü, denetçi
CREATE ROLE teller;
CREATE ROLE branch_manager;
CREATE ROLE auditor;

GRANT CREATE SESSION TO teller, branch_manager, auditor;

-- 3) Demo personel. Hangi şubede çalıştıkları BANKDB.STAFF tablosunda durur.
CREATE USER teller_0001 IDENTIFIED BY "&1";
CREATE USER teller_0002 IDENTIFIED BY "&1";
CREATE USER mgr_0001    IDENTIFIED BY "&1";
CREATE USER auditor_01  IDENTIFIED BY "&1";

GRANT teller         TO teller_0001, teller_0002;
GRANT branch_manager TO mgr_0001;
GRANT auditor        TO auditor_01;

-- 4) Oturum bilgisi (application context). Değerleri yalnız
--    BANKDB.SEC_CTX_PKG yazabilir; kullanıcı kendi şubesini değiştiremez.
--    Paket henüz yoksa da context açılabilir.
CREATE OR REPLACE CONTEXT bank_ctx USING bankdb.sec_ctx_pkg;

-- 5) BANKDB'nin politika kurabilmesi için gereken yetkiler
-- VPD (satır düzeyinde güvenlik)
GRANT EXECUTE ON sys.dbms_rls TO bankdb;
-- Data Redaction (ekranda maskeleme)
GRANT EXECUTE ON sys.dbms_redact TO bankdb;
-- 23ai ve sonrası: politika kurmak için ayrıca bu sistem yetkisi gerekir.
-- 19c'de EXECUTE yeterli ve bu yetki yok (ORA-00990). Betik WHENEVER SQLERROR
-- EXIT ile çalıştığı için düz GRANT 19c'de betiği durdururdu: yalnız o hata yutulur.
BEGIN
    EXECUTE IMMEDIATE 'GRANT ADMINISTER REDACTION POLICY TO bankdb';
EXCEPTION
    WHEN OTHERS THEN
        IF SQLCODE = -990 THEN
            DBMS_OUTPUT.PUT_LINE('ADMINISTER REDACTION POLICY bu sürümde yok (19c), atlandı.');
        ELSE
            RAISE;
        END IF;
END;
/
-- Kurulu maskeleme politikalarını görebilmek için (SELECT_CATALOG_ROLE
-- yerine yalnız bu iki görünüm)
GRANT SELECT ON sys.redaction_policies TO bankdb;
GRANT SELECT ON sys.redaction_columns TO bankdb;
-- Oturum açılınca context'i dolduran AFTER LOGON tetikleyicisi için
GRANT ADMINISTER DATABASE TRIGGER TO bankdb;

PROMPT Guvenlik kurulumu tamam: 3 rol, 4 kullanici, bank_ctx.
EXIT
