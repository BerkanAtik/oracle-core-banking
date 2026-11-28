-- =====================================================================
-- Denetim izi (audit trail) tablosu (Oracle 19c uyumlu, 19.11+)
-- BANKDB kullanıcısıyla çalıştırılır.
--
-- Amaç: CUSTOMER ve ACCOUNT üzerindeki her değişiklik "kim, ne zaman, hangi
-- satırda, hangi kolonu, eski değer -> yeni değer" olarak kaydedilir.
-- Kayıtları yazan trigger'lar 02_plsql/05_audit_pkg.sql içindedir.
--
-- Neden IMMUTABLE TABLE?
--   * Denetim kaydı sonradan değiştirilemez olmalıdır. Immutable tabloda
--     UPDATE her zaman, DELETE ise saklama süresi dolmadan yasaktır
--     (ORA-05715). Bu yasak tablonun sahibi BANKDB için de, DBA için de geçerlidir;
--     kaydı "sessizce düzeltmek" mümkün olmaz.
--   * NO DELETE UNTIL 16 DAYS AFTER INSERT: satır eklendikten sonra en az
--     16 gün silinemez (Oracle'ın izin verdiği asgari süre 16 gündür).
--   * NO DROP UNTIL 0 DAYS IDLE: tablo hemen düşürülebilir. Bu demo projede
--     betik yeniden kurulabilsin diye böyle; gerçek bankada burası uzun bir
--     süre (ör. yıllar) olur ve tablo düşürülemez.
--
-- Neden aynı transaction'da (AUTONOMOUS_TRANSACTION değil)?
--   Denetim satırı, değişikliği yapan işlemin içinde yazılır. İşlem geri
--   alınırsa (ROLLBACK) denetim satırı da geri alınır; böylece hiç
--   gerçekleşmemiş bir işin kaydı denetim izinde kalmaz. Autonomous
--   olsaydı ana işlem geri alınsa bile kayıt kalır, iz gerçeği yansıtmazdı.
--
-- ID, identity değil sequence'ten gelir (log_change içinde NEXTVAL).
-- CACHE 1000: her insert için sequence'e gitme maliyetini azaltır;
-- instance çökerse numara boşlukları olabilir, denetimde sorun değildir.
--
-- Yeniden çalıştırılabilir: trigger'lar, tablo ve sequence varsa düşürülüp
-- yeniden kurulur (demo ortamında denetim verisi de sıfırlanır).
-- Ön koşul: 01_schema/01_tables.sql
-- Sonra çalıştır: 02_plsql/05_audit_pkg.sql (trigger'ları yeniden kurar)
-- =====================================================================

SET SERVEROUTPUT ON

-- 1) Varsa eski nesneleri düşür (19c'de DROP ... IF EXISTS yok)
DECLARE
    PROCEDURE try_drop (p_sql IN VARCHAR2, p_ignore IN PLS_INTEGER) IS
    BEGIN
        EXECUTE IMMEDIATE p_sql;
        DBMS_OUTPUT.PUT_LINE('Çalıştı: ' || p_sql);
    EXCEPTION
        WHEN OTHERS THEN
            -- Nesne yoksa sessizce geç, başka hatayı yukarı fırlat
            IF SQLCODE != p_ignore THEN
                RAISE;
            END IF;
    END try_drop;
BEGIN
    -- ORA-04080: trigger yok
    try_drop('DROP TRIGGER customer_audit_trg', -4080);
    try_drop('DROP TRIGGER account_audit_trg',  -4080);
    -- ORA-00942: tablo yok
    try_drop('DROP TABLE audit_log', -942);
    -- ORA-02289: sequence yok
    try_drop('DROP SEQUENCE audit_log_seq', -2289);
END;
/

-- 2) Sequence
CREATE SEQUENCE audit_log_seq START WITH 1 INCREMENT BY 1 CACHE 1000;

-- 3) Immutable denetim tablosu
CREATE IMMUTABLE TABLE audit_log (
    audit_id           NUMBER(18)     NOT NULL,
    changed_at         TIMESTAMP      DEFAULT SYSTIMESTAMP NOT NULL,
    table_name         VARCHAR2(30)   NOT NULL,
    row_key            VARCHAR2(40)   NOT NULL,   -- değişen satırın PK değeri
    operation          CHAR(1)        NOT NULL,   -- I ekleme, U güncelleme, D silme
    column_name        VARCHAR2(30),              -- I satırında NULL
    old_value          VARCHAR2(4000),
    new_value          VARCHAR2(4000),
    db_user            VARCHAR2(128)  NOT NULL,   -- SESSION_USER
    os_user            VARCHAR2(128),
    client_host        VARCHAR2(128),
    ip_address         VARCHAR2(45),
    module             VARCHAR2(64),
    client_identifier  VARCHAR2(64),
    CONSTRAINT audit_log_pk     PRIMARY KEY (audit_id),
    CONSTRAINT audit_log_op_chk CHECK (operation IN ('I', 'U', 'D'))
)
NO DROP UNTIL 0 DAYS IDLE
NO DELETE UNTIL 16 DAYS AFTER INSERT;

-- Bir satırın geçmişini sorgulamak için
CREATE INDEX audit_log_row_ix  ON audit_log (table_name, row_key);
-- Zaman aralığına göre denetim sorguları için
CREATE INDEX audit_log_time_ix ON audit_log (changed_at);
