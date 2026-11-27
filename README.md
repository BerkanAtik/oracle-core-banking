# Oracle Çekirdek Bankacılık Veritabanı

Oracle üzerinde, bir bankanın çekirdek sisteminde karşılaşılan veritabanı sorunlarını çözen portföy projesi: çift taraflı muhasebe kaydı, eşzamanlı havale, performans, denetim izi, gün sonu ve şüpheli işlem tespiti.

Tüm veriler sentetiktir; gerçek kişi ya da banka verisi içermez.

> Proje geliştirme aşamasında.

## Ortam

| | |
|---|---|
| Veritabanı | Oracle AI Database 26ai Free (23.26.2); ana kod 19c uyumlu |
| Bağlantı | `localhost:1521/FREEPDB1` |
| Şema | `BANKDB` |

## Kurulum

1. Tablespace, kullanıcı ve yetkiler (SYSDBA ile, şifre gizli sorulur):
   ```powershell
   $env:ORACLE_SID='FREE'; sqlplus / as sysdba "@00_setup/01_create_tablespace_user.sql"
   ```
2. Sonraki dosyalar BANKDB ile, bu sırayla çalıştırılır:

   | Dosya | Ne yapar |
   |---|---|
   | [01_schema/01_tables.sql](01_schema/01_tables.sql) | 7 tabloyu siler, yeniden kurar, başlangıç verisini ekler |
   | [02_plsql/01_transfer_pkg.sql](02_plsql/01_transfer_pkg.sql) | `TRANSFER_PKG`: para yatırma ve havale |
   | [03_data/01_generate_data.sql](03_data/01_generate_data.sql) | `GENERATE_DATA` prosedürü; sonra `EXEC generate_data;` (1M müşteri, ~10M işlem) |
   | [tests/01_transfer_test.sql](tests/01_transfer_test.sql) | Test hesapları, başarılı ve reddedilmesi gereken işlemler |
   | [tests/02_ledger_checks.sql](tests/02_ledger_checks.sql) | Mutabakat: borç = alacak, bakiye = defter |
   | [02_plsql/02_transfer_demo_pkg.sql](02_plsql/02_transfer_demo_pkg.sql) | Bilerek hatalı iki havale (eşzamanlılık testi için) |
   | [26ai/01_lock_free_reservations.sql](26ai/01_lock_free_reservations.sql) | 26ai: RESERVABLE kolonlu sıcak hesap tabloları |

3. Eşzamanlılık testleri (Python 3.15, proje klasöründe):
   ```powershell
   py -3.15 -m venv .venv; .venv\Scripts\pip install oracledb
   .venv\Scripts\python.exe tests\concurrency\run_transfers.py     # 1000 paralel havale
   .venv\Scripts\python.exe tests\concurrency\run_hot_account.py   # sıcak hesap, 26ai
   ```

## Durum

| Aşama | Konu | Durum |
|---|---|---|
| 0 | Ortam kurulumu | Bitti |
| 1 | Şema ve çift taraflı kayıt ([ER diyagramı](docs/er_diagram.md)) | Bitti |
| 2 | Sentetik veri ([ölçüm](benchmarks/01_data_generation.md)) | Bitti |
| 3 | Eşzamanlılık ([sonuçlar](benchmarks/02_concurrency.md)) | Bitti |
| 4 | Performans | Sırada |

## Yapay zekâ kullanımı

Aşağıdaki işler bir yapay zekâ kodlama asistanıyla üretildi:

- Sentetik veri üretici ([03_data](03_data/)): isim listeleri, TCKN/IBAN üretimi, işlem örüntüleri
- Python test ve ölçüm betikleri ([tests/concurrency](tests/concurrency/))
- ER diyagramının çizimi ([docs/er_diagram.svg](docs/er_diagram.svg)) ve belgelerin biçimi

Ölçüm sonuçları ([benchmarks](benchmarks/)) bu betiklerin bu makinede gerçekten çalıştırılmasıyla elde edildi.
