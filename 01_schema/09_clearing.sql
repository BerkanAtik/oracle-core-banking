-- =====================================================================
-- Aşama 6: kart takası (card clearing) mutabakatı tabloları
-- BANKDB kullanıcısıyla çalıştırılır.
-- Ön koşul: 00_setup/04_clearing_directory.sql (CLEARING_DIR, SYS ile kurulur)
--
-- Yeniden çalıştırılabilir: var olan nesne atlanır, veri silinmez.
-- (CLEARING_DIFF operasyon ekibinin iş listesidir; tabloyu düşürmek
--  incelenmiş farkları da siler.)
--
-- Takas (clearing): müşteri kartla harcama yapınca banka işlemi anında
-- kaydeder; kart şeması (network) ise harcamaları ertesi gün dosya olarak
-- bankaya gönderir. Banka kendi CARD işlemleriyle dosyayı karşılaştırır
-- (mutabakat, reconciliation); tutmayan satırlar fark (diff) olarak
-- operasyon ekibine verilir.
--
-- Takas dosyası biçimi (; ayraçlı, UTF-8, satır sonu NEWLINE):
--   H;<YYYYMMDD iş günü>;<dosya sıra no>                 ilk satır (header)
--   D;<network_ref>;<auth_ref>;<YYYYMMDD>;<tutar>;<para birimi>;<işyeri>;<MCC>
--   T;<detay satır sayısı>;<detay tutar toplamı>          son satır (trailer)
-- auth_ref = bankanın txn_ref'i. Tutar nokta ondalıklıdır (örn. 125.50).
-- =====================================================================

SET SERVEROUTPUT ON

DECLARE
    PROCEDURE create_if_missing (p_table IN VARCHAR2, p_ddl IN VARCHAR2) IS
        v_cnt PLS_INTEGER;
    BEGIN
        SELECT COUNT(*) INTO v_cnt FROM user_tables WHERE table_name = p_table;
        IF v_cnt = 0 THEN
            EXECUTE IMMEDIATE p_ddl;
            DBMS_OUTPUT.PUT_LINE(LOWER(p_table) || ' oluşturuldu.');
        ELSE
            DBMS_OUTPUT.PUT_LINE(LOWER(p_table) || ' zaten var, atlandı.');
        END IF;
    END;
BEGIN
    -- 1) Dosya yükleme kaydı: her mutabakat çalıştırması için bir satır.
    --    PK olarak identity (run_id) seçildi: fark satırları (CLEARING_DIFF)
    --    kısa bir sayıyla bağlanır. İş anahtarı (business_date, file_name)
    --    UNIQUE: aynı dosya aynı gün için bir kez kayıtlıdır; tekrar
    --    çalıştırmada eski satır silinip yenisi yazılır (CLEARING_PKG).
    --    REJECTED dosyalar da burada tutulur: "dosya geldi ama reddedildi"
    --    izi denetim için gerekir.
    create_if_missing('CLEARING_RUN', q'[
        CREATE TABLE clearing_run (
            run_id          NUMBER(10)    GENERATED ALWAYS AS IDENTITY,
            file_name       VARCHAR2(100) NOT NULL,
            business_date   DATE          NOT NULL,   -- mutabakat yapılan iş günü (parametre)
            file_seq        NUMBER(10),               -- header'daki dosya sıra no
            header_date     DATE,                     -- header'daki iş günü
            header_ok       CHAR(1)       NOT NULL,   -- header var, ilk satır ve tarih doğru mu
            trailer_count   NUMBER(10),               -- trailer'daki detay sayısı
            trailer_amount  NUMBER(18,2),             -- trailer'daki tutar toplamı
            trailer_ok      CHAR(1)       NOT NULL,   -- trailer var, son satır ve sayı/tutar okunanla aynı mı
            file_count      NUMBER(10),               -- dosyadan fiilen okunan detay sayısı
            file_amount     NUMBER(18,2),             -- okunan detay tutar toplamı
            bank_count      NUMBER(10),               -- bankanın o günkü CARD işlem sayısı
            bank_amount     NUMBER(18,2),             -- bankanın o günkü CARD tutar toplamı
            gl_amount       NUMBER(18,2),             -- GL 336 o günkü alacak (C) hareket toplamı
            matched_count   NUMBER(10),               -- iki tarafta da aynı tutarla bulunan işlem
            diff_count      NUMBER(10),
            status          VARCHAR2(10)  NOT NULL,
            started_at      TIMESTAMP     NOT NULL,
            finished_at     TIMESTAMP,
            error_text      VARCHAR2(4000),           -- REJECTED nedeni
            CONSTRAINT clearing_run_pk         PRIMARY KEY (run_id),
            CONSTRAINT clearing_run_uk         UNIQUE (business_date, file_name),
            CONSTRAINT clearing_run_status_chk CHECK (status IN ('OK', 'DIFF', 'REJECTED')),
            CONSTRAINT clearing_run_hdr_chk    CHECK (header_ok IN ('Y', 'N')),
            CONSTRAINT clearing_run_trl_chk    CHECK (trailer_ok IN ('Y', 'N'))
        )]');

    -- 2) Fark satırları: operasyon ekibinin iş listesi (work queue).
    --    status OPEN ile doğar; ekip inceledikçe INVESTIGATING / RESOLVED yapar.
    --    İncelenmiş (OPEN olmayan) fark varsa aynı dosya yeniden
    --    mutabık edilemez (CLEARING_PKG -20307): ekibin işi silinmesin.
    --    diff_type:
    --      MISSING_IN_BANK   dosyada var, bankada yok (örn. offline işlem)
    --      MISSING_IN_FILE   bankada var, dosyada yok (örn. sunulmamış provizyon)
    --      AMOUNT_MISMATCH   iki tarafta var, tutar/para birimi farklı (kur, bahşiş)
    --      DUPLICATE_IN_FILE aynı auth_ref dosyada birden çok kez (fazla gelen kopya)
    --    Run silinince fark satırları da silinir (ON DELETE CASCADE).
    create_if_missing('CLEARING_DIFF', q'[
        CREATE TABLE clearing_diff (
            diff_id       NUMBER(12)    GENERATED ALWAYS AS IDENTITY,
            run_id        NUMBER(10)    NOT NULL,
            diff_type     VARCHAR2(20)  NOT NULL,
            auth_ref      VARCHAR2(36)  NOT NULL,   -- bankanın txn_ref'i (dosyadaki auth_ref)
            txn_id        NUMBER(14),               -- bankada varsa işlem no
            bank_amount   NUMBER(18,2),
            file_amount   NUMBER(18,2),
            network_ref   VARCHAR2(30),             -- dosyadaki kart şeması referansı
            status        VARCHAR2(15)  DEFAULT 'OPEN' NOT NULL,
            note          VARCHAR2(500),            -- operasyon ekibinin notu
            created_at    TIMESTAMP     DEFAULT SYSTIMESTAMP NOT NULL,
            CONSTRAINT clearing_diff_pk         PRIMARY KEY (diff_id),
            CONSTRAINT clearing_diff_run_fk     FOREIGN KEY (run_id) REFERENCES clearing_run (run_id) ON DELETE CASCADE,
            CONSTRAINT clearing_diff_txn_fk     FOREIGN KEY (txn_id) REFERENCES txn (txn_id),
            CONSTRAINT clearing_diff_type_chk   CHECK (diff_type IN ('MISSING_IN_BANK', 'MISSING_IN_FILE',
                                                                      'AMOUNT_MISMATCH', 'DUPLICATE_IN_FILE')),
            CONSTRAINT clearing_diff_status_chk CHECK (status IN ('OPEN', 'INVESTIGATING', 'RESOLVED'))
        )]');
END;
/

-- Run'a göre sorgu ve ON DELETE CASCADE için; operasyonun açık iş listesi için
DECLARE
    PROCEDURE create_ix_if_missing (p_index IN VARCHAR2, p_ddl IN VARCHAR2) IS
        v_cnt PLS_INTEGER;
    BEGIN
        SELECT COUNT(*) INTO v_cnt FROM user_indexes WHERE index_name = p_index;
        IF v_cnt = 0 THEN
            EXECUTE IMMEDIATE p_ddl;
            DBMS_OUTPUT.PUT_LINE(LOWER(p_index) || ' oluşturuldu.');
        ELSE
            DBMS_OUTPUT.PUT_LINE(LOWER(p_index) || ' zaten var, atlandı.');
        END IF;
    END;
BEGIN
    create_ix_if_missing('CLEARING_DIFF_RUN_IX',  'CREATE INDEX clearing_diff_run_ix ON clearing_diff (run_id)');
    create_ix_if_missing('CLEARING_DIFF_TXN_IX',  'CREATE INDEX clearing_diff_txn_ix ON clearing_diff (txn_id)');
    create_ix_if_missing('CLEARING_DIFF_OPEN_IX', 'CREATE INDEX clearing_diff_open_ix ON clearing_diff (status, diff_type)');
END;
/

-- 3) Dış tablo (external table): takas dosyasını veritabanı tablosu gibi okur.
--    Tüm alanlar CHAR okunur: ilk alan kayıt türüdür (H/D/T) ve diğer
--    alanların anlamı türe göre değişir (header'da f2 = tarih, detayda
--    f2 = network_ref). Tipe çevirme SQL'de yapılır (CLEARING_PKG).
--    line_no (RECNUM): dosyadaki satır numarası; header'ın 1. satır,
--    trailer'ın son satır olduğunu denetlemek için.
--    Dosya adı her çağrıda farklı olduğundan LOCATION burada yer tutucudur;
--    asıl dosya sorguda EXTERNAL MODIFY (LOCATION ('...')) ile verilir
--    (19c'de çalışır, tabloyu ALTER etmeye gerek kalmaz).
--    REJECT LIMIT UNLIMITED: okunamayan satır sorguyu düşürmez, .bad
--    dosyasına yazılır; eksik okunan satır trailer sayı denetimine takılır.
--    Dikkat: her sorgu .log dosyasına ekleme yapar (CLEARING_DIR'de büyür).
DECLARE
    v_cnt PLS_INTEGER;
BEGIN
    SELECT COUNT(*) INTO v_cnt FROM user_tables WHERE table_name = 'CARD_CLEARING_EXT';
    IF v_cnt = 0 THEN
        EXECUTE IMMEDIATE q'[
            CREATE TABLE card_clearing_ext (
                line_no   NUMBER,
                rec_type  VARCHAR2(1),
                f2        VARCHAR2(60),
                f3        VARCHAR2(60),
                f4        VARCHAR2(60),
                f5        VARCHAR2(60),
                f6        VARCHAR2(60),
                f7        VARCHAR2(100),
                f8        VARCHAR2(60)
            )
            ORGANIZATION EXTERNAL (
                TYPE ORACLE_LOADER
                DEFAULT DIRECTORY clearing_dir
                ACCESS PARAMETERS (
                    RECORDS DELIMITED BY NEWLINE
                    CHARACTERSET AL32UTF8
                    BADFILE clearing_dir:'card_clearing_ext.bad'
                    LOGFILE clearing_dir:'card_clearing_ext.log'
                    FIELDS TERMINATED BY ';'
                    MISSING FIELD VALUES ARE NULL
                    (
                        line_no  RECNUM,
                        rec_type CHAR(1),
                        f2       CHAR(60),
                        f3       CHAR(60),
                        f4       CHAR(60),
                        f5       CHAR(60),
                        f6       CHAR(60),
                        f7       CHAR(100),
                        f8       CHAR(60)
                    )
                )
                LOCATION ('card_clearing_placeholder.csv')
            )
            REJECT LIMIT UNLIMITED]';
        DBMS_OUTPUT.PUT_LINE('card_clearing_ext oluşturuldu.');
    ELSE
        DBMS_OUTPUT.PUT_LINE('card_clearing_ext zaten var, atlandı.');
    END IF;
END;
/

SELECT table_name FROM user_tables WHERE table_name IN ('CLEARING_RUN', 'CLEARING_DIFF', 'CARD_CLEARING_EXT') ORDER BY 1;
