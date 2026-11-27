# ER diyagramı

Şema: [01_schema/01_tables.sql](../01_schema/01_tables.sql)

![BANKDB ER diyagramı](er_diagram.svg)

## Tasarım kararları

| Karar | Neden |
|---|---|
| Tutarlar `NUMBER(18,2)` | `FLOAT` ikili tabanda yaklaşık değer tutar (0.1 + 0.2 ≠ 0.3); para kuruşu kuruşuna doğru olmalı |
| `TXN` başlık, `LEDGER_ENTRY` satır | Çift taraflı kayıt: her işlemde D toplamı = C toplamı; işlem bilgisi bir kez yazılır (normalizasyon) |
| `LEDGER_ENTRY` ya müşteri hesabına ya iç hesaba bağlı | `ledger_one_target_chk`: tam olarak biri dolu. Müşteri parası ile banka kasası/gelir/gideri aynı defterde |
| Silme ve güncelleme yok, ters kayıt var | Muhasebe kaydı değiştirilmez; hata `REVERSAL` işlemiyle düzeltilir. `reversal_of` UNIQUE: bir işlem bir kez iptal edilir |
| `txn_ref` UNIQUE | Aynı istek (ör. ağ hatasında tekrar gönderim) iki kez işlenmez |
| `balance` kolonu ayrı tutulur | Her sorguda defteri toplamak yavaş olur; doğruluğu [tests/02_ledger_checks.sql](../tests/02_ledger_checks.sql) mutabakatı denetler |
| Sık kullanılan FK kolonlarına index | Oracle FK'ye kendiliğinden index açmaz; index yoksa join yavaşlar ve üst tablodaki silme/güncelleme alt tabloyu kilitler. Az satırlı `CURRENCY`'ye giden FK'lere index açılmadı |
| `TXN` adı | `TRANSACTION` Oracle anahtar kelimesi |
