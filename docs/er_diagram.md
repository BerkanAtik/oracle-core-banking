# ER diyagramı

Şema: [01_schema/01_tables.sql](../01_schema/01_tables.sql)

![BANKDB ER diyagramı](er_diagram.svg)

## Tasarım kararları

| Karar | Neden |
|---|---|
| Tutarlar `NUMBER(18,2)` | `FLOAT` ikili tabanda yaklaşık değer tutar (0.1 + 0.2 ≠ 0.3); para kuruşu kuruşuna doğru olmalı |
| `TXN` başlık, `LEDGER_ENTRY` satır | Çift taraflı kayıt: her işlemde D toplamı = C toplamı; işlem bilgisi bir kez yazılır (normalizasyon) |
| `LEDGER_ENTRY` ya müşteri hesabına ya iç hesaba bağlı | `ledger_one_target_chk`: tam olarak biri dolu. Müşteri parası ile banka kasası/gelir/gideri aynı defterde |
| Silme ve güncelleme yok, ters kayıt var | Muhasebe kaydı değiştirilmez; hata `REVERSAL` işlemiyle düzeltilir ([`TRANSFER_PKG.reverse_txn`](../02_plsql/01_transfer_pkg.sql): satırlar ters yönde yeniden yazılır, asıl işlemin durumu `R` olur). `reversal_of` UNIQUE: bir işlem bir kez iptal edilir |
| `txn_ref` UNIQUE | Aynı istek (ör. ağ hatasında tekrar gönderim) iki kez işlenmez; aynı referansla farklı tutar ya da hesap gelirse istek reddedilir |
| `balance` kolonu ayrı tutulur | Her sorguda defteri toplamak yavaş olur; doğruluğu [tests/02_ledger_checks.sql](../tests/02_ledger_checks.sql) mutabakatı denetler |
| Sık kullanılan FK kolonlarına index | Oracle FK'ye kendiliğinden index açmaz; index yoksa join yavaşlar ve üst tablodaki silme/güncelleme alt tabloyu kilitler. Az satırlı `CURRENCY`'ye giden FK'lere index açılmadı |
| `TXN` adı | `TRANSACTION` Oracle anahtar kelimesi |

## Sonraki aşamaların tabloları

Çekirdek 7 tabloya sonraki aşamalarda eklenen tablolar yabancı anahtarlarla bağlanır: personel şubeye, faiz ve özet tabloları hesap, şube ve para birimine, mutabakat ve AML tabloları hesap, müşteri ve işleme. Çekirdek tablolar burada yalnız birincil anahtarlarıyla görünür; tüm kolonları yukarıdaki diyagramdadır.

```mermaid
erDiagram
    CURRENCY {
        CHAR currency_code PK
    }
    BRANCH {
        NUMBER branch_id PK
    }
    CUSTOMER {
        NUMBER customer_id PK
    }
    ACCOUNT {
        NUMBER account_id PK
    }
    TXN {
        NUMBER txn_id PK
    }

    BRANCH_DAILY_SUMMARY {
        DATE business_date PK
        NUMBER branch_id PK, FK
        CHAR currency_code PK, FK
        NUMBER credit_total
        NUMBER debit_total
    }
    EOD_RUN_LOG {
        NUMBER run_id PK
        DATE business_date
        VARCHAR2 status
        NUMBER rows_written
    }
    AUDIT_LOG {
        NUMBER audit_id PK
        VARCHAR2 table_name
        VARCHAR2 row_key
        CHAR operation
        VARCHAR2 db_user
    }
    STAFF {
        VARCHAR2 username PK
        VARCHAR2 staff_role
        NUMBER branch_id FK
    }
    INTEREST_RATE {
        NUMBER rate_id PK
        CHAR currency_code FK
        CHAR account_type
        NUMBER annual_rate
    }
    INTEREST_ACCRUAL {
        DATE accrual_date PK
        NUMBER account_id PK, FK
        NUMBER eod_balance
        NUMBER accrued_amount
    }
    INTEREST_PAYMENT {
        DATE period_end PK
        NUMBER account_id PK, FK
        NUMBER txn_id UK, FK
        NUMBER net_amount
    }
    BATCH_RUN {
        VARCHAR2 batch_name PK
        DATE business_date PK
        VARCHAR2 status
        NUMBER last_key
    }
    CLEARING_RUN {
        NUMBER run_id PK
        VARCHAR2 file_name UK
        DATE business_date UK
        VARCHAR2 status
    }
    CLEARING_DIFF {
        NUMBER diff_id PK
        NUMBER run_id FK
        NUMBER txn_id FK
        VARCHAR2 diff_type
    }
    CARD_CLEARING_EXT {
        NUMBER line_no
        VARCHAR2 rec_type
        VARCHAR2 f2
    }
    CUSTOMER_LOGIN {
        NUMBER customer_id PK, FK
        NUMBER failed_count
        TIMESTAMP locked_until
    }
    LOGIN_ATTEMPT {
        NUMBER attempt_id PK
        VARCHAR2 customer_no
        VARCHAR2 result
    }
    AML_RULE {
        VARCHAR2 rule_code PK
        VARCHAR2 rule_name
        NUMBER threshold_amount
    }
    AML_ALERT {
        NUMBER alert_id PK
        VARCHAR2 rule_code FK
        NUMBER account_id FK
        NUMBER customer_id FK
        VARCHAR2 status
    }
    AML_SCENARIO {
        VARCHAR2 scenario_code PK
        NUMBER account_id PK, FK
        VARCHAR2 rule_code FK
        CHAR expected_alert
    }

    BRANCH ||--o{ BRANCH_DAILY_SUMMARY : "branch_id"
    CURRENCY ||--o{ BRANCH_DAILY_SUMMARY : "currency_code"
    BRANCH |o--o{ STAFF : "branch_id"
    CURRENCY ||--o{ INTEREST_RATE : "currency_code"
    ACCOUNT ||--o{ INTEREST_ACCRUAL : "account_id"
    ACCOUNT ||--o{ INTEREST_PAYMENT : "account_id"
    TXN |o--o| INTEREST_PAYMENT : "txn_id"
    CLEARING_RUN ||--o{ CLEARING_DIFF : "run_id"
    TXN |o--o{ CLEARING_DIFF : "txn_id"
    CUSTOMER ||--o| CUSTOMER_LOGIN : "customer_id"
    AML_RULE ||--o{ AML_ALERT : "rule_code"
    ACCOUNT ||--o{ AML_ALERT : "account_id"
    CUSTOMER ||--o{ AML_ALERT : "customer_id"
    AML_RULE ||--o{ AML_SCENARIO : "rule_code"
    ACCOUNT ||--o{ AML_SCENARIO : "account_id"
```

Yabancı anahtarı olmayan tablolar bilerek bağlantısızdır:

- `EOD_RUN_LOG` ve `BATCH_RUN`: iş çalışma kayıtlarıdır. İş yarıda kalsa da kayıt durmalı; yalnız tarih ve iş adı tutarlar, başka tabloya bağlanmazlar.
- `AUDIT_LOG`: değiştirilemez (immutable) denetim kaydıdır. Satırın anahtarını `table_name` ve `row_key` ile metin olarak tutar; böylece silinmiş satırların geçmişi de kalır ve kayıt hiçbir tabloya bağımlı olmaz.
- `LOGIN_ATTEMPT`: formda yazılan müşteri numarasını olduğu gibi kaydeder. Var olmayan numaralarla yapılan denemeler de yazıldığı için `CUSTOMER`'a yabancı anahtar yoktur.
- `CARD_CLEARING_EXT`: takas dosyasını okuyan dış tablodur (external table, `ORACLE_LOADER`). Veri veritabanında değil dosyada durduğu için üzerinde kısıt tanımlanamaz.

| Tablo | Aşama | Dosya |
|---|---|---|
| `BRANCH_DAILY_SUMMARY`, `EOD_RUN_LOG` | 4 | [01_schema/05_branch_daily_summary.sql](../01_schema/05_branch_daily_summary.sql) |
| `AUDIT_LOG` | 5 | [01_schema/06_audit_log.sql](../01_schema/06_audit_log.sql) |
| `STAFF` | 5 | [01_schema/07_staff.sql](../01_schema/07_staff.sql) |
| `INTEREST_RATE`, `INTEREST_ACCRUAL`, `INTEREST_PAYMENT`, `BATCH_RUN` | 6 | [01_schema/08_interest.sql](../01_schema/08_interest.sql) |
| `CLEARING_RUN`, `CLEARING_DIFF`, `CARD_CLEARING_EXT` | 6 | [01_schema/09_clearing.sql](../01_schema/09_clearing.sql) |
| `CUSTOMER_LOGIN`, `LOGIN_ATTEMPT` | Demo internet şubesi | [01_schema/10_customer_login.sql](../01_schema/10_customer_login.sql) |
| `AML_RULE`, `AML_ALERT`, `AML_SCENARIO` | 7 | [05_aml/01_aml_schema.sql](../05_aml/01_aml_schema.sql) |
