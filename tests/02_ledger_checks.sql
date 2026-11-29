-- =====================================================================
-- Muhasebe doğrulama sorguları (mutabakat)
-- İlk üç sorgu 0 satır dönmeli. Dördüncü her para birimi için fark = 0
-- göstermeli. Satır dönerse defter ile bakiyeler uyuşmuyor demektir.
-- =====================================================================

-- Büyük toplamlar 1.2375E+11 gibi bilimsel gösterimle değil, tam yazılsın
COLUMN total_debit  FORMAT 9G999G999G999G990D00
COLUMN total_credit FORMAT 9G999G999G999G990D00
COLUMN difference   FORMAT 9G999G999G999G990D00

PROMPT 1) Dengesiz ya da eksik işlemler (0 satır dönmeli)
SELECT t.txn_id, t.txn_ref, t.amount,
       SUM(CASE l.dc_flag WHEN 'D' THEN l.amount END) AS total_debit,
       SUM(CASE l.dc_flag WHEN 'C' THEN l.amount END) AS total_credit,
       COUNT(l.entry_id)                              AS entry_count
  FROM txn t
  LEFT JOIN ledger_entry l ON l.txn_id = t.txn_id
 GROUP BY t.txn_id, t.txn_ref, t.amount, t.currency_code
HAVING COUNT(l.entry_id) < 2
    OR NVL(SUM(CASE l.dc_flag WHEN 'D' THEN l.amount END), 0)
       <> NVL(SUM(CASE l.dc_flag WHEN 'C' THEN l.amount END), 0)
    OR NVL(SUM(CASE l.dc_flag WHEN 'D' THEN l.amount END), 0) <> t.amount
    OR COUNT(DISTINCT l.currency_code) > 1
    OR MAX(l.currency_code) <> t.currency_code;

PROMPT 2) Bakiyesi defterle uyuşmayan müşteri hesapları (0 satır dönmeli)
--    Müşteri hesabı bankanın borcudur: C bakiyeyi artırır, D azaltır
SELECT a.account_id, a.iban, a.balance,
       NVL(l.ledger_balance, 0) AS ledger_balance
  FROM account a
  LEFT JOIN (SELECT account_id,
                    SUM(CASE dc_flag WHEN 'C' THEN amount ELSE -amount END) AS ledger_balance
               FROM ledger_entry
              WHERE account_id IS NOT NULL
              GROUP BY account_id) l
         ON l.account_id = a.account_id
 WHERE a.balance <> NVL(l.ledger_balance, 0);

PROMPT 3) Bakiyesi defterle uyuşmayan iç hesaplar (0 satır dönmeli)
--    Varlık (A) ve gider (E) hesaplarında D artırır; diğerlerinde C artırır
SELECT gl_account_id, gl_code, gl_name, currency_code, balance, ledger_balance
  FROM (SELECT g.gl_account_id, g.gl_code, g.gl_name, g.currency_code, g.balance,
               NVL(CASE WHEN g.gl_type IN ('A', 'E') THEN d.debit_minus_credit
                        ELSE -d.debit_minus_credit END, 0) AS ledger_balance
          FROM gl_account g
          LEFT JOIN (SELECT gl_account_id,
                            SUM(CASE dc_flag WHEN 'D' THEN amount ELSE -amount END) AS debit_minus_credit
                       FROM ledger_entry
                      WHERE gl_account_id IS NOT NULL
                      GROUP BY gl_account_id) d
                 ON d.gl_account_id = g.gl_account_id)
 WHERE balance <> ledger_balance;

PROMPT 4) Para birimine göre tüm borçlar ve alacaklar (fark 0 olmalı)
SELECT currency_code,
       SUM(CASE dc_flag WHEN 'D' THEN amount ELSE 0 END) AS total_debit,
       SUM(CASE dc_flag WHEN 'C' THEN amount ELSE 0 END) AS total_credit,
       SUM(CASE dc_flag WHEN 'D' THEN amount ELSE -amount END) AS difference
  FROM ledger_entry
 GROUP BY currency_code
 ORDER BY currency_code;
