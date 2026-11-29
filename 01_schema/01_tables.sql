-- =====================================================================
-- Mini çekirdek bankacılık şeması (Oracle 19c uyumlu)
-- BANKDB kullanıcısıyla çalıştırılır. Dosya baştan sona tek seferde
-- çalışır; her çalıştırmada tabloları silip yeniden kurar (yalnız geliştirme).
-- =====================================================================

-- 0) Temizlik: varsa tabloları sil (çocuk tablolardan başlayarak)
--    Sonraki aşamaların bu 7 tabloya yabancı anahtarla bağlanan tabloları
--    (gün sonu özeti, personel, faiz, takas farkları, AML, giriş durumu) da
--    silinir. Yalnız CASCADE CONSTRAINTS ile bağları kopsaydı, "tablo varsa
--    atla" diye yazılmış sonraki betikler o yabancı anahtarları bir daha
--    kurmazdı. Bu dosyadan sonra README'deki kurulum sırası baştan izlenir.
--    DİKKAT: bütün müşteri ve işlem verisi silinir.
BEGIN
    -- Bağımlı tablolar: çekirdek tablolara doğrudan ya da dolaylı bağlı olanlar
    FOR t IN (SELECT DISTINCT table_name
                FROM (SELECT c.table_name, p.table_name AS parent_table
                        FROM user_constraints c
                        JOIN user_constraints p ON p.constraint_name = c.r_constraint_name
                       WHERE c.constraint_type = 'R'
                         AND c.table_name <> p.table_name)
               WHERE table_name NOT IN ('LEDGER_ENTRY', 'TXN', 'ACCOUNT', 'GL_ACCOUNT',
                                        'CUSTOMER', 'BRANCH', 'CURRENCY')
               START WITH parent_table IN ('LEDGER_ENTRY', 'TXN', 'ACCOUNT', 'GL_ACCOUNT',
                                           'CUSTOMER', 'BRANCH', 'CURRENCY')
             CONNECT BY NOCYCLE PRIOR table_name = parent_table)
    LOOP
        EXECUTE IMMEDIATE 'DROP TABLE ' || t.table_name || ' CASCADE CONSTRAINTS PURGE';
    END LOOP;

    -- Çekirdek tablolar
    FOR t IN (SELECT table_name
                FROM user_tables
               WHERE table_name IN ('LEDGER_ENTRY', 'TXN', 'ACCOUNT', 'GL_ACCOUNT',
                                    'CUSTOMER', 'BRANCH', 'CURRENCY'))
    LOOP
        EXECUTE IMMEDIATE 'DROP TABLE ' || t.table_name || ' CASCADE CONSTRAINTS PURGE';
    END LOOP;
END;
/

-- 1) Para birimleri (ISO 4217 kodları)
CREATE TABLE currency (
    currency_code   CHAR(3)       NOT NULL,
    currency_name   VARCHAR2(50)  NOT NULL,
    decimal_places  NUMBER(1)     DEFAULT 2   NOT NULL,
    is_active       CHAR(1)       DEFAULT 'Y' NOT NULL,
    CONSTRAINT currency_pk         PRIMARY KEY (currency_code),
    CONSTRAINT currency_code_chk   CHECK (REGEXP_LIKE(currency_code, '^[A-Z]{3}$')),
    CONSTRAINT currency_dec_chk    CHECK (decimal_places BETWEEN 0 AND 4),
    CONSTRAINT currency_active_chk CHECK (is_active IN ('Y', 'N'))
);

-- 2) Şubeler
CREATE TABLE branch (
    branch_id    NUMBER(6)     GENERATED ALWAYS AS IDENTITY,
    branch_code  CHAR(4)       NOT NULL,
    branch_name  VARCHAR2(100) NOT NULL,
    city         VARCHAR2(50)  NOT NULL,
    opened_on    DATE          DEFAULT SYSDATE NOT NULL,
    is_active    CHAR(1)       DEFAULT 'Y'     NOT NULL,
    CONSTRAINT branch_pk         PRIMARY KEY (branch_id),
    CONSTRAINT branch_code_uk    UNIQUE (branch_code),
    CONSTRAINT branch_code_chk   CHECK (REGEXP_LIKE(branch_code, '^[0-9]{4}$')),
    CONSTRAINT branch_active_chk CHECK (is_active IN ('Y', 'N'))
);

-- 3) Müşteriler (yalnız bireysel müşteri)
CREATE TABLE customer (
    customer_id  NUMBER(10)    GENERATED ALWAYS AS IDENTITY,
    national_id  CHAR(11)      NOT NULL,
    first_name   VARCHAR2(50)  NOT NULL,
    last_name    VARCHAR2(50)  NOT NULL,
    birth_date   DATE          NOT NULL,
    phone        VARCHAR2(15),
    email        VARCHAR2(100),
    branch_id    NUMBER(6)     NOT NULL,
    risk_level   CHAR(1)       DEFAULT 'L' NOT NULL,   -- L düşük, M orta, H yüksek
    status       CHAR(1)       DEFAULT 'A' NOT NULL,   -- A aktif, P pasif, C kapalı
    created_at   TIMESTAMP     DEFAULT SYSTIMESTAMP NOT NULL,
    CONSTRAINT customer_pk         PRIMARY KEY (customer_id),
    CONSTRAINT customer_natid_uk   UNIQUE (national_id),
    CONSTRAINT customer_natid_chk  CHECK (REGEXP_LIKE(national_id, '^[1-9][0-9]{10}$')),
    CONSTRAINT customer_branch_fk  FOREIGN KEY (branch_id) REFERENCES branch (branch_id),
    CONSTRAINT customer_risk_chk   CHECK (risk_level IN ('L', 'M', 'H')),
    CONSTRAINT customer_status_chk CHECK (status IN ('A', 'P', 'C')),
    CONSTRAINT customer_birth_chk  CHECK (birth_date >= DATE '1900-01-01')
);

-- Oracle foreign key kolonuna kendiliğinden index açmaz
CREATE INDEX customer_branch_ix ON customer (branch_id);

-- 4) Müşteri hesapları
CREATE TABLE account (
    account_id     NUMBER(12)    GENERATED ALWAYS AS IDENTITY,
    iban           CHAR(26)      NOT NULL,
    customer_id    NUMBER(10)    NOT NULL,
    branch_id      NUMBER(6)     NOT NULL,
    currency_code  CHAR(3)       NOT NULL,
    account_type   CHAR(1)       NOT NULL,                -- C vadesiz, S vadeli
    balance        NUMBER(18,2)  DEFAULT 0   NOT NULL,
    status         CHAR(1)       DEFAULT 'A' NOT NULL,    -- A aktif, F dondurulmuş, C kapalı
    opened_at      TIMESTAMP     DEFAULT SYSTIMESTAMP NOT NULL,
    closed_at      TIMESTAMP,
    CONSTRAINT account_pk          PRIMARY KEY (account_id),
    CONSTRAINT account_iban_uk     UNIQUE (iban),
    CONSTRAINT account_iban_chk    CHECK (REGEXP_LIKE(iban, '^TR[0-9]{24}$')),
    CONSTRAINT account_customer_fk FOREIGN KEY (customer_id)   REFERENCES customer (customer_id),
    CONSTRAINT account_branch_fk   FOREIGN KEY (branch_id)     REFERENCES branch (branch_id),
    CONSTRAINT account_currency_fk FOREIGN KEY (currency_code) REFERENCES currency (currency_code),
    CONSTRAINT account_type_chk    CHECK (account_type IN ('C', 'S')),
    CONSTRAINT account_balance_chk CHECK (balance >= 0),
    CONSTRAINT account_status_chk  CHECK (status IN ('A', 'F', 'C')),
    CONSTRAINT account_closed_chk  CHECK ((status = 'C' AND closed_at IS NOT NULL)
                                       OR (status <> 'C' AND closed_at IS NULL))
);

CREATE INDEX account_customer_ix ON account (customer_id);
CREATE INDEX account_branch_ix   ON account (branch_id);

-- 5) Bankanın iç hesapları (genel muhasebe: kasa, gelir, gider...)
CREATE TABLE gl_account (
    gl_account_id  NUMBER(6)     GENERATED ALWAYS AS IDENTITY,
    gl_code        VARCHAR2(10)  NOT NULL,
    gl_name        VARCHAR2(100) NOT NULL,
    gl_type        CHAR(1)       NOT NULL,   -- A varlık, L yükümlülük, Q özkaynak, I gelir, E gider
    currency_code  CHAR(3)       NOT NULL,
    balance        NUMBER(18,2)  DEFAULT 0   NOT NULL,
    is_active      CHAR(1)       DEFAULT 'Y' NOT NULL,
    CONSTRAINT gl_account_pk          PRIMARY KEY (gl_account_id),
    CONSTRAINT gl_account_code_uk     UNIQUE (gl_code, currency_code),
    CONSTRAINT gl_account_type_chk    CHECK (gl_type IN ('A', 'L', 'Q', 'I', 'E')),
    CONSTRAINT gl_account_currency_fk FOREIGN KEY (currency_code) REFERENCES currency (currency_code),
    CONSTRAINT gl_account_active_chk  CHECK (is_active IN ('Y', 'N'))
);

-- 6) İşlemler: her para hareketinin başlığı (kim, ne, ne zaman, ne kadar)
CREATE TABLE txn (
    txn_id         NUMBER(14)    GENERATED ALWAYS AS IDENTITY,
    txn_ref        VARCHAR2(36)  NOT NULL,                -- dış referans: aynı istek iki kez işlenmesin
    txn_type       VARCHAR2(10)  NOT NULL,
    channel        VARCHAR2(8)   NOT NULL,
    amount         NUMBER(18,2)  NOT NULL,
    currency_code  CHAR(3)       NOT NULL,
    status         CHAR(1)       DEFAULT 'C' NOT NULL,    -- P beklemede, C tamamlandı, R ters kayıtla iptal
    reversal_of    NUMBER(14),                            -- ters kayıtsa, iptal ettiği işlem
    description    VARCHAR2(200),
    value_date     DATE          DEFAULT TRUNC(SYSDATE) NOT NULL,   -- valör tarihi
    created_at     TIMESTAMP     DEFAULT SYSTIMESTAMP   NOT NULL,
    CONSTRAINT txn_pk           PRIMARY KEY (txn_id),
    CONSTRAINT txn_ref_uk       UNIQUE (txn_ref),
    CONSTRAINT txn_type_chk     CHECK (txn_type IN ('DEPOSIT', 'WITHDRAW', 'TRANSFER', 'SALARY',
                                                    'CARD', 'BILL', 'FEE', 'INTEREST', 'REVERSAL')),
    CONSTRAINT txn_channel_chk  CHECK (channel IN ('BRANCH', 'ATM', 'MOBILE', 'INTERNET', 'SYSTEM')),
    CONSTRAINT txn_amount_chk   CHECK (amount > 0),
    CONSTRAINT txn_currency_fk  FOREIGN KEY (currency_code) REFERENCES currency (currency_code),
    CONSTRAINT txn_status_chk   CHECK (status IN ('P', 'C', 'R')),
    CONSTRAINT txn_reversal_fk  FOREIGN KEY (reversal_of) REFERENCES txn (txn_id),
    CONSTRAINT txn_reversal_uk  UNIQUE (reversal_of),     -- bir işlem yalnız bir kez iptal edilir
    CONSTRAINT txn_reversal_chk CHECK ((txn_type = 'REVERSAL' AND reversal_of IS NOT NULL)
                                    OR (txn_type <> 'REVERSAL' AND reversal_of IS NULL))
);

-- 7) Muhasebe kayıtları: her işlemin borç (D) ve alacak (C) satırları
--    Kural: bir işlemin D toplamı = C toplamı (prosedür ve mutabakat sorgusu denetler)
CREATE TABLE ledger_entry (
    entry_id       NUMBER(15)    GENERATED ALWAYS AS IDENTITY,
    txn_id         NUMBER(14)    NOT NULL,
    account_id     NUMBER(12),                            -- müşteri hesabı ise dolu
    gl_account_id  NUMBER(6),                             -- iç hesap ise dolu
    dc_flag        CHAR(1)       NOT NULL,                -- D borç, C alacak
    amount         NUMBER(18,2)  NOT NULL,
    currency_code  CHAR(3)       NOT NULL,
    entry_at       TIMESTAMP     DEFAULT SYSTIMESTAMP NOT NULL,
    CONSTRAINT ledger_entry_pk       PRIMARY KEY (entry_id),
    CONSTRAINT ledger_txn_fk         FOREIGN KEY (txn_id)        REFERENCES txn (txn_id),
    CONSTRAINT ledger_account_fk     FOREIGN KEY (account_id)    REFERENCES account (account_id),
    CONSTRAINT ledger_gl_account_fk  FOREIGN KEY (gl_account_id) REFERENCES gl_account (gl_account_id),
    CONSTRAINT ledger_currency_fk    FOREIGN KEY (currency_code) REFERENCES currency (currency_code),
    CONSTRAINT ledger_dc_chk         CHECK (dc_flag IN ('D', 'C')),
    CONSTRAINT ledger_amount_chk     CHECK (amount > 0),
    CONSTRAINT ledger_one_target_chk CHECK ((account_id IS NOT NULL AND gl_account_id IS NULL)
                                         OR (account_id IS NULL AND gl_account_id IS NOT NULL))
);

CREATE INDEX ledger_txn_ix     ON ledger_entry (txn_id);
-- hesap ekstresi
CREATE INDEX ledger_account_ix ON ledger_entry (account_id, entry_at);
CREATE INDEX ledger_gl_ix      ON ledger_entry (gl_account_id);

-- 8) Başlangıç verisi
INSERT INTO currency (currency_code, currency_name) VALUES ('TRY', 'Türk Lirası');
INSERT INTO currency (currency_code, currency_name) VALUES ('USD', 'ABD Doları');
INSERT INTO currency (currency_code, currency_name) VALUES ('EUR', 'Euro');

INSERT INTO branch (branch_code, branch_name, city) VALUES ('0001', 'Merkez Şube',  'İstanbul');
INSERT INTO branch (branch_code, branch_name, city) VALUES ('0002', 'Kızılay Şube', 'Ankara');
INSERT INTO branch (branch_code, branch_name, city) VALUES ('0003', 'Merkez Şube',  'Nevşehir');

INSERT INTO gl_account (gl_code, gl_name, gl_type, currency_code) VALUES ('100', 'Kasa',               'A', 'TRY');
INSERT INTO gl_account (gl_code, gl_name, gl_type, currency_code) VALUES ('100', 'Kasa',               'A', 'USD');
INSERT INTO gl_account (gl_code, gl_name, gl_type, currency_code) VALUES ('100', 'Kasa',               'A', 'EUR');
INSERT INTO gl_account (gl_code, gl_name, gl_type, currency_code) VALUES ('102', 'Bankalar (EFT takas)',    'A', 'TRY');
INSERT INTO gl_account (gl_code, gl_name, gl_type, currency_code) VALUES ('336', 'Kart Takas Borçları',     'L', 'TRY');
INSERT INTO gl_account (gl_code, gl_name, gl_type, currency_code) VALUES ('337', 'Fatura Tahsilat Borçları', 'L', 'TRY');
INSERT INTO gl_account (gl_code, gl_name, gl_type, currency_code) VALUES ('640', 'Komisyon Gelirleri', 'I', 'TRY');
INSERT INTO gl_account (gl_code, gl_name, gl_type, currency_code) VALUES ('780', 'Faiz Giderleri',     'E', 'TRY');
COMMIT;
