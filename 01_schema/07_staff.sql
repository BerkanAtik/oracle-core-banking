-- =====================================================================
-- Aşama 5: personel tablosu
-- BANKDB ile çalıştırılır. Önce 00_setup/03_security_setup.sql (SYS)
-- kullanıcıları açmış olmalı.
--
-- Hangi veritabanı kullanıcısının hangi şubede, hangi görevde çalıştığı
-- burada durur. VPD (satır filtresi) şube bilgisini buradan alır:
-- oturum açılınca SEC_CTX_PKG bu tabloyu okuyup BANK_CTX'e yazar.
--
-- Yeniden çalıştırılabilir. Tablo silinince üzerindeki denetim
-- tetikleyicisi de gider; sonra 02_plsql/06_security_policies.sql
-- yeniden çalıştırılmalıdır.
-- =====================================================================

SET SERVEROUTPUT ON

BEGIN
    EXECUTE IMMEDIATE 'DROP TABLE staff PURGE';
EXCEPTION
    WHEN OTHERS THEN
        -- ORA-00942: tablo yok, ilk kurulum
        IF SQLCODE != -942 THEN RAISE; END IF;
END;
/

CREATE TABLE staff (
    username    VARCHAR2(128) NOT NULL,
    full_name   VARCHAR2(100) NOT NULL,
    staff_role  VARCHAR2(20)  NOT NULL,
    branch_id   NUMBER(6),
    is_active   CHAR(1)       DEFAULT 'Y' NOT NULL,
    created_at  TIMESTAMP     DEFAULT SYSTIMESTAMP NOT NULL,
    CONSTRAINT staff_pk          PRIMARY KEY (username),
    CONSTRAINT staff_branch_fk   FOREIGN KEY (branch_id) REFERENCES branch (branch_id),
    CONSTRAINT staff_role_chk    CHECK (staff_role IN ('TELLER', 'BRANCH_MANAGER', 'AUDITOR')),
    -- Oracle kullanıcı adlarını büyük harfle saklar; eşleşme kaçmasın
    CONSTRAINT staff_user_chk    CHECK (username = UPPER(username)),
    -- Denetçi genel müdürlükte çalışır (şubesi yok); diğerlerinin şubesi zorunlu
    CONSTRAINT staff_branch_chk  CHECK ((staff_role =  'AUDITOR' AND branch_id IS NULL)
                                     OR (staff_role <> 'AUDITOR' AND branch_id IS NOT NULL)),
    CONSTRAINT staff_active_chk  CHECK (is_active IN ('Y', 'N'))
);

CREATE INDEX staff_branch_ix ON staff (branch_id);

-- Demo personeli (adlar uydurma)
INSERT INTO staff (username, full_name, staff_role, branch_id)
SELECT 'TELLER_0001', 'Deniz Kaya', 'TELLER', branch_id FROM branch WHERE branch_code = '0001';

INSERT INTO staff (username, full_name, staff_role, branch_id)
SELECT 'TELLER_0002', 'Ece Demir', 'TELLER', branch_id FROM branch WHERE branch_code = '0002';

INSERT INTO staff (username, full_name, staff_role, branch_id)
SELECT 'MGR_0001', 'Murat Aydın', 'BRANCH_MANAGER', branch_id FROM branch WHERE branch_code = '0001';

INSERT INTO staff (username, full_name, staff_role, branch_id)
VALUES ('AUDITOR_01', 'Selin Öztürk', 'AUDITOR', NULL);

COMMIT;

COL username   FORMAT A12
COL staff_role FORMAT A15
SELECT s.username, s.staff_role, b.branch_code
  FROM staff s LEFT JOIN branch b ON b.branch_id = s.branch_id
 ORDER BY s.username;
