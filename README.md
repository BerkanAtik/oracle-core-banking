# Mini Çekirdek Bankacılık Veritabanı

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
   | [tests/01_transfer_test.sql](tests/01_transfer_test.sql) | Test hesapları, başarılı ve reddedilmesi gereken işlemler |
   | [tests/02_ledger_checks.sql](tests/02_ledger_checks.sql) | Mutabakat: borç = alacak, bakiye = defter |

## Durum

| Aşama | Konu | Durum |
|---|---|---|
| 0 | Ortam kurulumu | Bitti |
| 1 | Şema ve çift taraflı kayıt ([ER diyagramı](docs/er_diagram.md)) | Bitti |
| 2 | Sentetik veri | Sırada |
