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
   | [01_schema/02_partitioning.sql](01_schema/02_partitioning.sql) | `TXN` ve `LEDGER_ENTRY`'yi canlıyken aylık partition'a çevirir (`ONLINE`) |
   | [01_schema/03_compress_old_partitions.sql](01_schema/03_compress_old_partitions.sql) | 2 aydan eski partition'ları sıkıştırır (`COMPRESS BASIC`) |
   | [01_schema/04_rebuild_global_indexes.sql](01_schema/04_rebuild_global_indexes.sql) | Sıkıştırmadan sonra şişen global index'leri yeniden kurar |
   | [01_schema/05_branch_daily_summary.sql](01_schema/05_branch_daily_summary.sql) | Gün sonu özet tablosu ve iş kaydı tablosu |
   | [02_plsql/03_eod_pkg.sql](02_plsql/03_eod_pkg.sql) | `EOD_PKG`: günü kapatma, geçmişi doldurma, mutabakat |
   | [02_plsql/04_eod_job_and_backfill.sql](02_plsql/04_eod_job_and_backfill.sql) | Gece çalışan gün sonu işi, geçmiş günlerin özeti, kontroller |
   | [00_setup/03_security_setup.sql](00_setup/03_security_setup.sql) | SYSDBA ile: roller, demo personel, `BANK_CTX`, politika yetkileri (aşağıdaki komut) |
   | [01_schema/06_audit_log.sql](01_schema/06_audit_log.sql) | `AUDIT_LOG`: silinemez, değiştirilemez (immutable) denetim tablosu |
   | [01_schema/07_staff.sql](01_schema/07_staff.sql) | `STAFF`: kullanıcı, rol ve şube eşlemesi |
   | [02_plsql/05_audit_pkg.sql](02_plsql/05_audit_pkg.sql) | `AUDIT_PKG` ve müşteri/hesap denetim tetikleyicileri |
   | [02_plsql/06_security_policies.sql](02_plsql/06_security_policies.sql) | Oturum bilgisi, VPD şube filtresi, TCKN maskeleme, rol yetkileri |
   | [tests/03_role_demo.sql](tests/03_role_demo.sql) | Aynı sorgu dört kullanıcıda: gişe, müdür, denetçi, şema sahibi |
   | [26ai/02_schema_privileges.sql](26ai/02_schema_privileges.sql) | 26ai: denetçiye tek komutla şema düzeyinde okuma yetkisi |
   | [01_schema/08_interest.sql](01_schema/08_interest.sql) | Faiz tarifesi, günlük tahakkuk, ödeme iş listesi, toplu iş checkpoint'i (`BATCH_RUN`) |
   | [02_plsql/07_interest_pkg.sql](02_plsql/07_interest_pkg.sql) | `INTEREST_PKG`: parçalı tahakkuk (kaldığı yerden devam), dönem sonu ödeme ve stopaj |
   | [02_plsql/08_eod_batch_pkg.sql](02_plsql/08_eod_batch_pkg.sql) | `EOD_BATCH_PKG`: gece işinin adımları, kaçırılan günleri tamamlama |
   | [tests/04_accrual_restart_demo.sql](tests/04_accrual_restart_demo.sql) | Tahakkuk yarıda bilerek durdurulur, kaldığı yerden tamamlanır |
   | [02_plsql/09_eod_batch_job.sql](02_plsql/09_eod_batch_job.sql) | Gece işini `run_eod`'a bağlar, faiz döneminin geçmiş günlerini doldurur |
   | [tests/05_row_vs_bulk_benchmark.sql](tests/05_row_vs_bulk_benchmark.sql) | Satır satır, `FORALL` ve tek `INSERT-SELECT` ölçümü |
   | [tests/06_interest_payment_trial.sql](tests/06_interest_payment_trial.sql) | Faiz ödemesi denemesi; sonda `ROLLBACK` |
   | [00_setup/04_clearing_directory.sql](00_setup/04_clearing_directory.sql) | SYSDBA ile: takas dosyası klasörü (`CLEARING_DIR`) |
   | [01_schema/09_clearing.sql](01_schema/09_clearing.sql) | Takas sonuç ve fark tabloları, external table |
   | [02_plsql/10_clearing_pkg.sql](02_plsql/10_clearing_pkg.sql) | `CLEARING_PKG`: takas dosyası üretimi ve mutabakatı |
   | [tests/07_clearing_demo.sql](tests/07_clearing_demo.sql) | Takas mutabakatı demosu: farklar, kontrol toplamı, reddedilen dosyalar |

3. Eşzamanlılık testleri (Python 3.15, proje klasöründe):
   ```powershell
   py -3.15 -m venv .venv; .venv\Scripts\pip install oracledb
   .venv\Scripts\python.exe tests\concurrency\run_transfers.py     # 1000 paralel havale
   .venv\Scripts\python.exe tests\concurrency\run_hot_account.py   # sıcak hesap, 26ai
   ```
4. Performans ölçümü. Gerçek çalışma planını okuyabilmek için önce SYSDBA ile izleme yetkileri verilir:
   ```powershell
   $env:ORACLE_SID='FREE'; sqlplus / as sysdba "@00_setup/02_grant_monitoring.sql"
   .venv\Scripts\python.exe tests\perf\run_benchmarks.py --label before        # her adımdan sonra yeni etiketle
   .venv\Scripts\python.exe tests\perf\run_benchmarks.py --compare before eod_summary
   ```

5. Denetim ve güvenlik (Aşama 5). Demo kullanıcıların şifresi `BANK_DEMO_PASSWORD` ortam değişkeninden argüman olarak verilir; dosyalara yazılmaz. Sıra: SYS betiği, sonra BANKDB dosyaları (tabloda yukarıdaki sırayla), sonra demo:
   ```powershell
   $env:ORACLE_SID='FREE'; sqlplus -S -L "/ as sysdba" "@00_setup/03_security_setup.sql" $env:BANK_DEMO_PASSWORD
   sqlplus -S -L /nolog "@tests/03_role_demo.sql" $env:BANK_DEMO_PASSWORD $env:BANKDB_PASSWORD
   ```
   Kısa anlatım ve demo sonuçları: [docs/05_security_audit.md](docs/05_security_audit.md). `26ai/02_schema_privileges.sql` aynı iki ortam değişkeniyle çalışır.

## Bilgisayarı kapatmadan önce

Windows kapanırken Oracle servisi zaman aşımına uğrayabilir. Önce düzgün kapat:

```powershell
powershell -File 00_setup/stop_oracle.ps1
```

Kapatma sorunlu geçerse ve veritabanı açılmazsa: [olay raporu (ORA-12954, Free 12 GB sınırı)](docs/incident_2026-11-28_ora12954.md).

## Durum

| Aşama | Konu | Durum |
|---|---|---|
| 0 | Ortam kurulumu | Bitti |
| 1 | Şema ve çift taraflı kayıt ([ER diyagramı](docs/er_diagram.md)) | Bitti |
| 2 | Sentetik veri ([ölçüm](benchmarks/01_data_generation.md)) | Bitti |
| 3 | Eşzamanlılık ([sonuçlar](benchmarks/02_concurrency.md)) | Bitti |
| 4 | Performans ve gün sonu özeti ([sonuçlar](benchmarks/03_performance.md)) | Bitti |
| 5 | Denetim ve KVKK: immutable denetim izi, VPD, Data Redaction, roller ([belge](docs/05_security_audit.md)) | Bitti |
| 6 | Gün sonu: faiz tahakkuku ve ödemesi, kaldığı yerden devam, kart takası mutabakatı ([sonuçlar](benchmarks/04_eod_batch.md)) | Bitti |

## Yapay zekâ kullanımı

Aşağıdaki işler bir yapay zekâ kodlama asistanıyla üretildi:

- Sentetik veri üretici ([03_data](03_data/)): isim listeleri, TCKN/IBAN üretimi, işlem örüntüleri
- Python test ve ölçüm betikleri ([tests/concurrency](tests/concurrency/), [tests/perf](tests/perf/))
- ER diyagramının çizimi ([docs/er_diagram.svg](docs/er_diagram.svg)) ve belgelerin biçimi

Ölçüm sonuçları ([benchmarks](benchmarks/)) bu betiklerin bu makinede gerçekten çalıştırılmasıyla elde edildi.
