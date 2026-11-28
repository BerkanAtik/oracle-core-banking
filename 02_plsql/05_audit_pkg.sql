-- =====================================================================
-- AUDIT_PKG ve denetim trigger'ları (CUSTOMER, ACCOUNT)
-- BANKDB kullanıcısıyla çalıştırılır. CREATE OR REPLACE olduğu için
-- yeniden çalıştırılabilir.
-- Ön koşul: 01_schema/06_audit_log.sql
--
-- Kurallar:
--   * Denetim satırı değişiklikle aynı transaction'da yazılır (autonomous
--     değil); işlem geri alınırsa denetim satırı da geri alınır.
--   * UPDATE'te yalnız gerçekten değişen kolon için satır yazılır; eski ve
--     yeni değer NULL dahil aynıysa hiçbir şey yazılmaz.
--   * ACCOUNT.BALANCE izlenmez: her bakiye değişikliği zaten LEDGER_ENTRY'de
--     (çift taraflı kayıt) durur ve her havale iki hesabı günceller; burada da
--     izlemek her havaleye iki ek insert ve ledger ile aynı bilgiyi ikinci kez
--     saklamak demek olurdu. Yalnız hesap silinirken son bakiye kaydedilir.
--   * Kim bilgisi SYS_CONTEXT('USERENV', ...) ile alınır; uygulama MODULE ve
--     CLIENT_IDENTIFIER'ı ayarlarsa ayrıca kaydedilir.
-- =====================================================================

CREATE OR REPLACE PACKAGE audit_pkg AS

    -- Tek bir kolon değişikliğini audit_log'a yazar.
    -- p_op = 'U' iken eski/yeni değer (NULL-güvenli) aynıysa hiçbir şey yazmaz.
    PROCEDURE log_change (p_table  IN VARCHAR2,
                          p_row_key IN VARCHAR2,
                          p_op     IN VARCHAR2,
                          p_column IN VARCHAR2,
                          p_old    IN VARCHAR2,
                          p_new    IN VARCHAR2);

    -- Aşağıdakiler, değeri metne çevirip yukarıdakini çağıran overload'lardır
    -- (sayı: noktalı gösterim, tarih: YYYY-MM-DD,
    --  timestamp: YYYY-MM-DD HH24:MI:SS.FF3)
    PROCEDURE log_change (p_table  IN VARCHAR2,
                          p_row_key IN VARCHAR2,
                          p_op     IN VARCHAR2,
                          p_column IN VARCHAR2,
                          p_old    IN NUMBER,
                          p_new    IN NUMBER);

    PROCEDURE log_change (p_table  IN VARCHAR2,
                          p_row_key IN VARCHAR2,
                          p_op     IN VARCHAR2,
                          p_column IN VARCHAR2,
                          p_old    IN DATE,
                          p_new    IN DATE);

    PROCEDURE log_change (p_table  IN VARCHAR2,
                          p_row_key IN VARCHAR2,
                          p_op     IN VARCHAR2,
                          p_column IN VARCHAR2,
                          p_old    IN TIMESTAMP,
                          p_new    IN TIMESTAMP);

END audit_pkg;
/

CREATE OR REPLACE PACKAGE BODY audit_pkg AS

    PROCEDURE log_change (p_table  IN VARCHAR2,
                          p_row_key IN VARCHAR2,
                          p_op     IN VARCHAR2,
                          p_column IN VARCHAR2,
                          p_old    IN VARCHAR2,
                          p_new    IN VARCHAR2) IS
    BEGIN
        -- Güncellemede değer değişmediyse kayıt yazma (NULL = NULL sayılır)
        IF p_op = 'U'
           AND ((p_old IS NULL AND p_new IS NULL) OR p_old = p_new) THEN
            RETURN;
        END IF;

        INSERT INTO audit_log
            (audit_id, table_name, row_key, operation, column_name,
             old_value, new_value,
             db_user, os_user, client_host, ip_address, module, client_identifier)
        VALUES
            (audit_log_seq.NEXTVAL, p_table, p_row_key, p_op, p_column,
             p_old, p_new,
             SUBSTR(SYS_CONTEXT('USERENV', 'SESSION_USER'),      1, 128),
             SUBSTR(SYS_CONTEXT('USERENV', 'OS_USER'),           1, 128),
             SUBSTR(SYS_CONTEXT('USERENV', 'HOST'),              1, 128),
             SUBSTR(SYS_CONTEXT('USERENV', 'IP_ADDRESS'),        1, 45),
             SUBSTR(SYS_CONTEXT('USERENV', 'MODULE'),            1, 64),
             SUBSTR(SYS_CONTEXT('USERENV', 'CLIENT_IDENTIFIER'), 1, 64));
    END log_change;

    PROCEDURE log_change (p_table  IN VARCHAR2,
                          p_row_key IN VARCHAR2,
                          p_op     IN VARCHAR2,
                          p_column IN VARCHAR2,
                          p_old    IN NUMBER,
                          p_new    IN NUMBER) IS
    BEGIN
        log_change(p_table, p_row_key, p_op, p_column,
                   TO_CHAR(p_old, 'TM9', 'NLS_NUMERIC_CHARACTERS=''.,'''),
                   TO_CHAR(p_new, 'TM9', 'NLS_NUMERIC_CHARACTERS=''.,'''));
    END log_change;

    PROCEDURE log_change (p_table  IN VARCHAR2,
                          p_row_key IN VARCHAR2,
                          p_op     IN VARCHAR2,
                          p_column IN VARCHAR2,
                          p_old    IN DATE,
                          p_new    IN DATE) IS
    BEGIN
        log_change(p_table, p_row_key, p_op, p_column,
                   TO_CHAR(p_old, 'YYYY-MM-DD'),
                   TO_CHAR(p_new, 'YYYY-MM-DD'));
    END log_change;

    PROCEDURE log_change (p_table  IN VARCHAR2,
                          p_row_key IN VARCHAR2,
                          p_op     IN VARCHAR2,
                          p_column IN VARCHAR2,
                          p_old    IN TIMESTAMP,
                          p_new    IN TIMESTAMP) IS
    BEGIN
        log_change(p_table, p_row_key, p_op, p_column,
                   TO_CHAR(p_old, 'YYYY-MM-DD HH24:MI:SS.FF3'),
                   TO_CHAR(p_new, 'YYYY-MM-DD HH24:MI:SS.FF3'));
    END log_change;

END audit_pkg;
/
SHOW ERRORS

-- ---------------------------------------------------------------------
-- CUSTOMER: tüm kolonlar izlenir (customer_id hariç, o satırın anahtarı)
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER customer_audit_trg
AFTER INSERT OR UPDATE OR DELETE ON customer
FOR EACH ROW
DECLARE
    v_key VARCHAR2(40);
BEGIN
    IF INSERTING THEN
        v_key := TO_CHAR(:NEW.customer_id);
        -- Eklemede tek satır, kolon adı yok
        audit_pkg.log_change('CUSTOMER', v_key, 'I', NULL,
                             CAST(NULL AS VARCHAR2), CAST(NULL AS VARCHAR2));

    ELSIF UPDATING THEN
        v_key := TO_CHAR(:OLD.customer_id);
        audit_pkg.log_change('CUSTOMER', v_key, 'U', 'NATIONAL_ID', :OLD.national_id, :NEW.national_id);
        audit_pkg.log_change('CUSTOMER', v_key, 'U', 'FIRST_NAME',  :OLD.first_name,  :NEW.first_name);
        audit_pkg.log_change('CUSTOMER', v_key, 'U', 'LAST_NAME',   :OLD.last_name,   :NEW.last_name);
        audit_pkg.log_change('CUSTOMER', v_key, 'U', 'BIRTH_DATE',  :OLD.birth_date,  :NEW.birth_date);
        audit_pkg.log_change('CUSTOMER', v_key, 'U', 'PHONE',       :OLD.phone,       :NEW.phone);
        audit_pkg.log_change('CUSTOMER', v_key, 'U', 'EMAIL',       :OLD.email,       :NEW.email);
        audit_pkg.log_change('CUSTOMER', v_key, 'U', 'BRANCH_ID',   :OLD.branch_id,   :NEW.branch_id);
        audit_pkg.log_change('CUSTOMER', v_key, 'U', 'RISK_LEVEL',  :OLD.risk_level,  :NEW.risk_level);
        audit_pkg.log_change('CUSTOMER', v_key, 'U', 'STATUS',      :OLD.status,      :NEW.status);
        audit_pkg.log_change('CUSTOMER', v_key, 'U', 'CREATED_AT',  :OLD.created_at,  :NEW.created_at);

    ELSE
        -- Silmede her kolonun eski değeri ayrı satır
        v_key := TO_CHAR(:OLD.customer_id);
        audit_pkg.log_change('CUSTOMER', v_key, 'D', 'NATIONAL_ID', :OLD.national_id, CAST(NULL AS VARCHAR2));
        audit_pkg.log_change('CUSTOMER', v_key, 'D', 'FIRST_NAME',  :OLD.first_name,  CAST(NULL AS VARCHAR2));
        audit_pkg.log_change('CUSTOMER', v_key, 'D', 'LAST_NAME',   :OLD.last_name,   CAST(NULL AS VARCHAR2));
        audit_pkg.log_change('CUSTOMER', v_key, 'D', 'BIRTH_DATE',  :OLD.birth_date,  CAST(NULL AS DATE));
        audit_pkg.log_change('CUSTOMER', v_key, 'D', 'PHONE',       :OLD.phone,       CAST(NULL AS VARCHAR2));
        audit_pkg.log_change('CUSTOMER', v_key, 'D', 'EMAIL',       :OLD.email,       CAST(NULL AS VARCHAR2));
        audit_pkg.log_change('CUSTOMER', v_key, 'D', 'BRANCH_ID',   :OLD.branch_id,   CAST(NULL AS NUMBER));
        audit_pkg.log_change('CUSTOMER', v_key, 'D', 'RISK_LEVEL',  :OLD.risk_level,  CAST(NULL AS VARCHAR2));
        audit_pkg.log_change('CUSTOMER', v_key, 'D', 'STATUS',      :OLD.status,      CAST(NULL AS VARCHAR2));
        audit_pkg.log_change('CUSTOMER', v_key, 'D', 'CREATED_AT',  :OLD.created_at,  CAST(NULL AS TIMESTAMP));
    END IF;
END customer_audit_trg;
/
SHOW ERRORS

-- ---------------------------------------------------------------------
-- ACCOUNT: balance izlenmez (başlık yorumuna bak). UPDATE OF listesi,
-- yalnız bu kolonlar SET'te geçince trigger'ın çalışmasını sağlar; bakiye
-- güncellemeleri (her havale) trigger'ı hiç tetiklemez.
-- ---------------------------------------------------------------------
CREATE OR REPLACE TRIGGER account_audit_trg
AFTER INSERT OR DELETE
   OR UPDATE OF status, branch_id, closed_at, customer_id, currency_code, account_type
ON account
FOR EACH ROW
DECLARE
    v_key VARCHAR2(40);
BEGIN
    IF INSERTING THEN
        v_key := TO_CHAR(:NEW.account_id);
        audit_pkg.log_change('ACCOUNT', v_key, 'I', NULL,
                             CAST(NULL AS VARCHAR2), CAST(NULL AS VARCHAR2));

    ELSIF UPDATING THEN
        v_key := TO_CHAR(:OLD.account_id);
        audit_pkg.log_change('ACCOUNT', v_key, 'U', 'STATUS',        :OLD.status,        :NEW.status);
        audit_pkg.log_change('ACCOUNT', v_key, 'U', 'BRANCH_ID',     :OLD.branch_id,     :NEW.branch_id);
        audit_pkg.log_change('ACCOUNT', v_key, 'U', 'CLOSED_AT',     :OLD.closed_at,     :NEW.closed_at);
        audit_pkg.log_change('ACCOUNT', v_key, 'U', 'CUSTOMER_ID',   :OLD.customer_id,   :NEW.customer_id);
        audit_pkg.log_change('ACCOUNT', v_key, 'U', 'CURRENCY_CODE', :OLD.currency_code, :NEW.currency_code);
        audit_pkg.log_change('ACCOUNT', v_key, 'U', 'ACCOUNT_TYPE',  :OLD.account_type,  :NEW.account_type);

    ELSE
        -- Silmede izlenen kolonlar + son bakiye
        v_key := TO_CHAR(:OLD.account_id);
        audit_pkg.log_change('ACCOUNT', v_key, 'D', 'STATUS',        :OLD.status,        CAST(NULL AS VARCHAR2));
        audit_pkg.log_change('ACCOUNT', v_key, 'D', 'BRANCH_ID',     :OLD.branch_id,     CAST(NULL AS NUMBER));
        audit_pkg.log_change('ACCOUNT', v_key, 'D', 'CLOSED_AT',     :OLD.closed_at,     CAST(NULL AS TIMESTAMP));
        audit_pkg.log_change('ACCOUNT', v_key, 'D', 'CUSTOMER_ID',   :OLD.customer_id,   CAST(NULL AS NUMBER));
        audit_pkg.log_change('ACCOUNT', v_key, 'D', 'CURRENCY_CODE', :OLD.currency_code, CAST(NULL AS VARCHAR2));
        audit_pkg.log_change('ACCOUNT', v_key, 'D', 'ACCOUNT_TYPE',  :OLD.account_type,  CAST(NULL AS VARCHAR2));
        audit_pkg.log_change('ACCOUNT', v_key, 'D', 'BALANCE',       :OLD.balance,       CAST(NULL AS NUMBER));
    END IF;
END account_audit_trg;
/
SHOW ERRORS
