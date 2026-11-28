-- =====================================================================
-- Faiz ödemesi DENEMESİ (dry run): 1-28 Kasım 2026 dönemi
-- BANKDB ile çalıştırılır. Hiçbir şey kalıcı olmaz: sonda ROLLBACK.
--   sqlplus -S -L "bankdb/<şifre>@localhost:1521/FREEPDB1" "@tests/06_interest_payment_trial.sql"
--
-- Gerçek ödeme günü 31 Ocak 2027 (dönem sonu). Sentetik veride o gün henüz
-- gelmediği için INTEREST_PKG.pay_interest p_commit => FALSE ile çağrılır:
-- dönem sonu şartı aranmaz, paket hiç COMMIT yapmaz. Ödemenin tamamı tek
-- işlemde (transaction) kalır; kontroller aynı işlemin içinden yapılır,
-- sonra ROLLBACK ile her şey ilk haline döner.
--
-- Ön koşul: 1-28 Kasım tahakkukları OK (batch_run ACCRUAL).
-- Dikkat: sqlplus EXIT'te varsayılan olarak COMMIT eder. Bu yüzden
-- EXITCOMMIT OFF ve hata halinde EXIT ROLLBACK kullanılır.
-- =====================================================================

SET EXITCOMMIT OFF
WHENEVER SQLERROR EXIT FAILURE ROLLBACK
SET SERVEROUTPUT ON SIZE UNLIMITED
SET PAGESIZE 100 LINESIZE 200 FEEDBACK OFF TIMING OFF
COLUMN metric FORMAT A40
COLUMN value  FORMAT 999G999G999G990D00

-- Ölçüm başlangıcı: bu oturumun redo/undo/logical read sayaçları
VARIABLE redo0 NUMBER
VARIABLE undo0 NUMBER
VARIABLE lr0   NUMBER
VARIABLE t0    NUMBER
BEGIN
    SELECT SUM(DECODE(n.name, 'redo size', s.value)),
           SUM(DECODE(n.name, 'undo change vector size', s.value)),
           SUM(DECODE(n.name, 'session logical reads', s.value))
      INTO :redo0, :undo0, :lr0
      FROM v$mystat s JOIN v$statname n ON n.statistic# = s.statistic#
     WHERE n.name IN ('redo size', 'undo change vector size', 'session logical reads');
END;
/

PROMPT === Önce ===
SELECT 'GL 381 Gider Tahakkukları' metric, balance value FROM gl_account WHERE gl_code = '381'
UNION ALL SELECT 'GL 360 Ödenecek Vergi (stopaj)', balance FROM gl_account WHERE gl_code = '360'
UNION ALL SELECT 'Vadeli hesap bakiyeleri toplamı', SUM(balance) FROM account WHERE account_type = 'S'
UNION ALL SELECT 'Dönem tahakkuku (1-28 Kasım)', SUM(accrued_amount) FROM interest_accrual
           WHERE accrual_date BETWEEN DATE '2026-11-01' AND DATE '2026-11-28';

PROMPT
PROMPT === Ödeme (COMMIT yok) ===
BEGIN
    :t0 := DBMS_UTILITY.GET_TIME;
    interest_pkg.pay_interest(p_period_end => DATE '2026-11-28', p_commit => FALSE);
    :t0 := (DBMS_UTILITY.GET_TIME - :t0) / 100;
END;
/

PROMPT
PROMPT === Maliyet (tek işlem) ===
SELECT 'Süre (sn)' metric, :t0 value FROM dual
UNION ALL
SELECT DECODE(n.name, 'redo size', 'Redo (MB)',
                      'undo change vector size', 'Undo (MB)',
                      'session logical reads', 'Logical read (bin)'),
       (s.value - DECODE(n.name, 'redo size', :redo0, 'undo change vector size', :undo0, :lr0))
       / DECODE(n.name, 'session logical reads', 1000, 1048576)
  FROM v$mystat s JOIN v$statname n ON n.statistic# = s.statistic#
 WHERE n.name IN ('redo size', 'undo change vector size', 'session logical reads');

PROMPT
PROMPT === Sonra (ROLLBACK öncesi, aynı işlemin içinden) ===
SELECT 'GL 381 (0 olmalı)' metric, balance value FROM gl_account WHERE gl_code = '381'
UNION ALL SELECT 'GL 360 stopaj', balance FROM gl_account WHERE gl_code = '360'
UNION ALL SELECT 'Ödenen hesap sayısı', COUNT(*) FROM interest_payment WHERE period_end = DATE '2026-11-28'
UNION ALL SELECT 'Brüt faiz', SUM(gross_amount) FROM interest_payment WHERE period_end = DATE '2026-11-28'
UNION ALL SELECT 'Stopaj', SUM(tax_amount) FROM interest_payment WHERE period_end = DATE '2026-11-28'
UNION ALL SELECT 'Net (müşteriye)', SUM(net_amount) FROM interest_payment WHERE period_end = DATE '2026-11-28'
UNION ALL SELECT 'Ödenmemiş satır (0 olmalı)', COUNT(*) FROM interest_payment
           WHERE period_end = DATE '2026-11-28' AND txn_id IS NULL
UNION ALL SELECT 'Vadeli hesap bakiyeleri toplamı', SUM(balance) FROM account WHERE account_type = 'S';

PROMPT
PROMPT === Kontroller (hepsi 0 olmalı) ===
-- 1) Ödeme işlemlerinde borç = alacak
SELECT 'Dengesiz ödeme işlemi' metric, COUNT(*) value
  FROM (SELECT le.txn_id
          FROM txn t JOIN ledger_entry le ON le.txn_id = t.txn_id
         WHERE t.txn_ref LIKE 'INT-20261128-%'
           AND t.value_date = DATE '2026-11-28'
         GROUP BY le.txn_id
        HAVING SUM(CASE le.dc_flag WHEN 'D' THEN le.amount ELSE -le.amount END) <> 0)
UNION ALL
-- 2) Brüt = net + stopaj (her hesap)
SELECT 'Brüt <> net + stopaj', COUNT(*)
  FROM interest_payment
 WHERE period_end = DATE '2026-11-28' AND gross_amount <> net_amount + tax_amount
UNION ALL
-- 3) Hesaba geçen net = iş listesindeki net (ledger tarafından)
SELECT 'Müşteri bacağı <> net', COUNT(*)
  FROM interest_payment p
  JOIN ledger_entry le ON le.txn_id = p.txn_id AND le.account_id = p.account_id
 WHERE p.period_end = DATE '2026-11-28' AND le.amount <> p.net_amount
UNION ALL
-- 4) Bir hesaba bir ödeme (idempotency)
SELECT 'Hesaba birden çok ödeme', COUNT(*)
  FROM (SELECT txn_ref FROM txn WHERE txn_ref LIKE 'INT-20261128-%'
         GROUP BY txn_ref HAVING COUNT(*) > 1);

ROLLBACK;

PROMPT
PROMPT === ROLLBACK sonrası (ilk hale dönmeli) ===
SELECT 'GL 381' metric, balance value FROM gl_account WHERE gl_code = '381'
UNION ALL SELECT 'GL 360', balance FROM gl_account WHERE gl_code = '360'
UNION ALL SELECT 'Ödeme iş listesi satırı', COUNT(*) FROM interest_payment
UNION ALL SELECT 'PAYOUT batch_run satırı', COUNT(*) FROM batch_run WHERE batch_name = 'PAYOUT'
UNION ALL SELECT 'INT- işlemi', COUNT(*) FROM txn WHERE txn_ref LIKE 'INT-%'
UNION ALL SELECT 'Vadeli hesap bakiyeleri toplamı', SUM(balance) FROM account WHERE account_type = 'S';

EXIT ROLLBACK
