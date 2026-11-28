-- =====================================================================
-- Aşama 5: oturum bilgisi, VPD, Data Redaction ve rol yetkileri
-- BANKDB ile çalıştırılır. Yeniden çalıştırılabilir.
-- Ön koşul: 00_setup/03_security_setup.sql (SYS), 01_schema/06_audit_log.sql,
--           01_schema/07_staff.sql, 02_plsql/05_audit_pkg.sql
--
-- Kim ne görür:
--   TELLER          kendi şubesinin müşteri ve hesapları, TCKN maskeli (*******1234)
--   BRANCH_MANAGER  kendi şubesi, TCKN açık; müşterinin iletişim bilgisini ve
--                   risk seviyesini değiştirebilir; şube gün sonu özetini görür
--   AUDITOR         bütün tablolar, bütün şubeler, yalnız okuma
--   BANKDB          (şema sahibi: gece işi, havale paketi) filtre yok
--
-- Üç katman birbirinden bağımsızdır:
--   1) GRANT  : hangi tabloya erişebilir (tablo düzeyi)
--   2) VPD    : tablonun hangi satırlarını görür (satır düzeyi)
--   3) REDACT : gördüğü satırda bir kolonun değeri nasıl görünür (gösterim)
-- =====================================================================

SET SERVEROUTPUT ON
WHENEVER SQLERROR EXIT FAILURE

-- ---------------------------------------------------------------------
-- 1) Oturum bilgisi: personelin görevi ve şubesi BANK_CTX'e yazılır.
--    DBMS_SESSION.SET_CONTEXT yalnız CREATE CONTEXT'te adı geçen bu
--    paketin içinden çalışır; kullanıcı kendi şubesini değiştiremez.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PACKAGE sec_ctx_pkg AS
    PROCEDURE set_session_ctx;
END sec_ctx_pkg;
/

CREATE OR REPLACE PACKAGE BODY sec_ctx_pkg AS
    PROCEDURE set_session_ctx IS
        v_role   staff.staff_role%TYPE;
        v_branch staff.branch_id%TYPE;
    BEGIN
        DBMS_SESSION.CLEAR_ALL_CONTEXT('BANK_CTX');

        SELECT staff_role, branch_id
          INTO v_role, v_branch
          FROM staff
         WHERE username  = SYS_CONTEXT('USERENV', 'SESSION_USER')
           AND is_active = 'Y';

        DBMS_SESSION.SET_CONTEXT('BANK_CTX', 'STAFF_ROLE', v_role);
        DBMS_SESSION.SET_CONTEXT('BANK_CTX', 'BRANCH_ID',  TO_CHAR(v_branch));
    EXCEPTION
        WHEN NO_DATA_FOUND THEN
            -- Personel değil ya da pasif: context boş kalır, VPD hiçbir satır göstermez
            NULL;
    END set_session_ctx;
END sec_ctx_pkg;
/
SHOW ERRORS

-- Her oturum açılışında context'i doldurur.
-- Hata yutulur: tetikleyici hata verirse personel hiç oturum açamaz.
-- Bu güvenli tarafta kalır, çünkü context boşsa VPD '1 = 0' döner
-- (fail closed: şüphede hiçbir şey gösterme).
CREATE OR REPLACE TRIGGER bank_logon_trg
AFTER LOGON ON DATABASE
BEGIN
    sec_ctx_pkg.set_session_ctx;
EXCEPTION
    WHEN OTHERS THEN
        NULL;
END bank_logon_trg;
/
SHOW ERRORS

-- ---------------------------------------------------------------------
-- 2) VPD politika fonksiyonu. Oracle sorguya bu fonksiyonun döndürdüğü
--    metni WHERE koşulu olarak kendisi ekler; kullanıcı bunu atlatamaz.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PACKAGE sec_policy_pkg AS
    FUNCTION branch_filter (p_schema IN VARCHAR2, p_object IN VARCHAR2)
        RETURN VARCHAR2;
END sec_policy_pkg;
/

CREATE OR REPLACE PACKAGE BODY sec_policy_pkg AS
    FUNCTION branch_filter (p_schema IN VARCHAR2, p_object IN VARCHAR2)
        RETURN VARCHAR2
    IS
    BEGIN
        -- POLICY_INVOKER: SQL'i kimin yetkisiyle çalıştığı. Şema sahibi
        -- (gece işi, ölçüm betikleri) ya da sahibin paketi (TRANSFER_PKG
        -- definer rights çalışır) filtrelenmez; havale başka şubedeki
        -- hesaba da gidebilmeli.
        IF SYS_CONTEXT('USERENV', 'POLICY_INVOKER') = p_schema THEN
            RETURN NULL;
        END IF;

        -- Denetçi bütün şubeleri görür
        IF SYS_CONTEXT('BANK_CTX', 'STAFF_ROLE') = 'AUDITOR' THEN
            RETURN NULL;
        END IF;

        -- Şube personeli yalnız kendi şubesini görür. Değer metne gömülmez,
        -- SYS_CONTEXT olarak kalır: tüm şubeler aynı imleci paylaşır.
        IF SYS_CONTEXT('BANK_CTX', 'BRANCH_ID') IS NOT NULL THEN
            RETURN 'branch_id = TO_NUMBER(SYS_CONTEXT(''BANK_CTX'', ''BRANCH_ID''))';
        END IF;

        -- Tanınmayan kullanıcı: hiçbir satır
        RETURN '1 = 0';
    END branch_filter;
END sec_policy_pkg;
/
SHOW ERRORS

-- Politikaları kur (önce varsa kaldır)
DECLARE
    TYPE t_list IS TABLE OF VARCHAR2(30);
    v_tables t_list := t_list('CUSTOMER', 'ACCOUNT', 'BRANCH_DAILY_SUMMARY');
BEGIN
    FOR p IN (SELECT object_name, policy_name FROM user_policies
               WHERE policy_name LIKE '%\_BRANCH\_VPD' ESCAPE '\')
    LOOP
        DBMS_RLS.DROP_POLICY(USER, p.object_name, p.policy_name);
    END LOOP;

    FOR i IN 1 .. v_tables.COUNT LOOP
        DBMS_RLS.ADD_POLICY(
            object_schema   => USER,
            object_name     => v_tables(i),
            policy_name     => v_tables(i) || '_BRANCH_VPD',
            function_schema => USER,
            policy_function => 'SEC_POLICY_PKG.BRANCH_FILTER',
            statement_types => 'SELECT, INSERT, UPDATE, DELETE',
            -- Güncellenen satır başka şubeye taşınamaz (UPDATE sonrası da filtre kontrol edilir)
            update_check    => TRUE,
            -- DYNAMIC: fonksiyon her çalıştırmada yeniden değerlendirilir.
            -- POLICY_INVOKER aynı oturumda değişebildiği için en güvenlisi.
            policy_type     => DBMS_RLS.DYNAMIC);
        DBMS_OUTPUT.PUT_LINE('VPD: ' || v_tables(i));
    END LOOP;
END;
/

-- ---------------------------------------------------------------------
-- 3) Data Redaction: gişe rolü TCKN'nin yalnız son 4 hanesini görür.
--    Veri diskte değişmez; yalnız sorgu sonucu maskelenir.
-- ---------------------------------------------------------------------
BEGIN
    FOR p IN (SELECT policy_name FROM redaction_policies
               WHERE object_owner = USER AND object_name = 'CUSTOMER')
    LOOP
        DBMS_REDACT.DROP_POLICY(USER, 'CUSTOMER', p.policy_name);
    END LOOP;

    DBMS_REDACT.ADD_POLICY(
        object_schema       => USER,
        object_name         => 'CUSTOMER',
        policy_name         => 'CUSTOMER_PII_REDACT',
        column_name         => 'NATIONAL_ID',
        function_type       => DBMS_REDACT.PARTIAL,
        -- giriş biçimi, çıkış biçimi, maske karakteri, başlangıç, bitiş:
        -- 11 hanenin 1-7. haneleri '*' olur
        function_parameters => 'VVVVVVVVVVV,VVVVVVVVVVV,*,1,7',
        -- Kural yalnız oturumunda TELLER rolü açık olanlara uygulanır
        expression          => 'SYS_CONTEXT(''SYS_SESSION_ROLES'', ''TELLER'') = ''TRUE''',
        policy_description  => 'Gise personeli TCKN son 4 hane',
        column_description  => 'TCKN: KVKK kapsaminda kisisel veri');
    DBMS_OUTPUT.PUT_LINE('Redaction: CUSTOMER.NATIONAL_ID');
END;
/

-- ---------------------------------------------------------------------
-- 4) Personel tablosundaki değişiklikler de denetlenir: birine yeni şube
--    ya da görev vermek, en hassas yetki değişikliğidir.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER staff_audit_trg
AFTER INSERT OR UPDATE OR DELETE ON staff
FOR EACH ROW
DECLARE
    v_key VARCHAR2(40) := CASE WHEN DELETING THEN :OLD.username ELSE :NEW.username END;
    v_op  CHAR(1)      := CASE WHEN INSERTING THEN 'I' WHEN UPDATING THEN 'U' ELSE 'D' END;
BEGIN
    IF INSERTING THEN
        audit_pkg.log_change('STAFF', v_key, 'I', NULL, CAST(NULL AS VARCHAR2), CAST(NULL AS VARCHAR2));
    ELSE
        audit_pkg.log_change('STAFF', v_key, v_op, 'FULL_NAME',  :OLD.full_name,  :NEW.full_name);
        audit_pkg.log_change('STAFF', v_key, v_op, 'STAFF_ROLE', :OLD.staff_role, :NEW.staff_role);
        audit_pkg.log_change('STAFF', v_key, v_op, 'BRANCH_ID',  :OLD.branch_id,  :NEW.branch_id);
        audit_pkg.log_change('STAFF', v_key, v_op, 'IS_ACTIVE',  :OLD.is_active,  :NEW.is_active);
    END IF;
END staff_audit_trg;
/
SHOW ERRORS

-- ---------------------------------------------------------------------
-- 5) Rol yetkileri (19c yolu: tablo tablo). En az yetki ilkesi.
--    READ, SELECT'ten dardır: SELECT ... FOR UPDATE ile satır kilitlenemez.
--    Müdürün UPDATE ... WHERE yazabilmesi için CUSTOMER'da SELECT gerekir.
-- ---------------------------------------------------------------------
GRANT READ ON customer TO teller;
GRANT READ ON account  TO teller;
GRANT READ ON branch   TO teller;
GRANT READ ON currency TO teller;

GRANT SELECT ON customer TO branch_manager;
GRANT UPDATE (phone, email, risk_level) ON customer TO branch_manager;
GRANT READ ON account              TO branch_manager;
GRANT READ ON branch               TO branch_manager;
GRANT READ ON currency             TO branch_manager;
GRANT READ ON branch_daily_summary TO branch_manager;

-- Denetçi: şemadaki bütün tablolar, yalnız okuma.
-- Yeni tablo eklenince bu blok yeniden çalıştırılmalı (26ai/02'deki
-- şema yetkisinde buna gerek kalmaz).
BEGIN
    FOR t IN (SELECT table_name FROM user_tables
               WHERE table_name NOT LIKE 'BIN$%'
                 AND nested = 'NO'
                 AND secondary = 'N'
                 AND (iot_type IS NULL OR iot_type = 'IOT'))
    LOOP
        EXECUTE IMMEDIATE 'GRANT READ ON ' || t.table_name || ' TO auditor';
    END LOOP;
END;
/

COL table_name FORMAT A22
COL grantee    FORMAT A15
COL privilege  FORMAT A8
SELECT table_name, grantee, privilege
  FROM user_tab_privs_made
 WHERE grantee IN ('TELLER', 'BRANCH_MANAGER')
 ORDER BY grantee, table_name;

SELECT COUNT(*) AS auditor_table_count FROM user_tab_privs_made WHERE grantee = 'AUDITOR';

PROMPT Guvenlik politikalari kuruldu.
