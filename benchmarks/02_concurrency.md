# Eşzamanlılık testi

Oracle 26ai Free (2 CPU, 2 GB RAM), Python 3.15 + python-oracledb (thin), 2026-11-27.

## 1. Aynı anda 1000 havale

[tests/concurrency/run_transfers.py](../tests/concurrency/run_transfers.py): 50 test hesabı arasında 1000 havale, 20 paralel bağlantı. Üç sürüme aynı havale listesi gönderilir. Havaleler yalnız bu hesaplar arasında olduğundan toplam bakiye değişmemelidir.

| Sürüm | Başarılı | Deadlock | Süre | Toplam bakiye farkı | Defterle uyuşmayan hesap |
|---|---|---|---|---|---|
| Kilitsiz ([`transfer_no_lock`](../02_plsql/02_transfer_demo_pkg.sql)) | 1000 | 0 | 1,1 sn | **-179,21 TL** | **50** |
| Sırasız kilit ([`transfer_unordered_lock`](../02_plsql/02_transfer_demo_pkg.sql)) | 996 | **4** | 14,7 sn | 0,00 TL | 0 |
| Sıralı kilit ([`TRANSFER_PKG.transfer`](../02_plsql/01_transfer_pkg.sql)) | 1000 | 0 | 0,7 sn | **0,00 TL** | 0 |

**Kilitsiz:** bakiye kilitsiz okunur, uygulamada hesaplanır, mutlak değer olarak yazılır (`SET balance = :okunan - :tutar`). İki oturum aynı eski bakiyeyi okursa sonra yazan, öncekinin yazdığını ezer (*lost update*). Muhasebe satırları doğru yazıldığı için mutabakat sorgusu 50 hesabın hepsinde farkı yakalar.

**Sırasız kilit:** `SELECT ... FOR UPDATE` ile kilit alınır ama önce gönderen, sonra alıcı. A→B ile B→A aynı anda gelince ikisi birbirinin kilidini bekler; Oracle birini ORA-00060 ile durdurur. Para doğru kalır ama işlem reddedilir ve deadlock'un fark edilmesi beklemesi süreyi uzatır.

**Sıralı kilit:** iki hesap her zaman küçük `account_id`'den başlanarak kilitlenir, bakiye kilitten sonra okunur. Ne para kaybı ne deadlock.

Not: demo sürümlerinde çakışmayı görünür kılmak için okuma ile yazma arasında 10 ms bekleme var; süreler bu yüzden doğrudan karşılaştırma için değil.

## 2. Sıcak hesap: 26ai Lock-Free Reservations

[tests/concurrency/run_hot_account.py](../tests/concurrency/run_hot_account.py): 20 paralel bağlantı tek satıra toplam 500 güncelleme yapar; her işlem güncellemeden sonra 20 ms başka iş yapıp commit eder. Tablolar: [26ai/01_lock_free_reservations.sql](../26ai/01_lock_free_reservations.sql).

| Kolon | Süre | İşlem/sn | Bakiye doğru |
|---|---|---|---|
| Normal | 10,5 sn | 48 | evet |
| `RESERVABLE` (26ai) | 1,2 sn | 429 | evet |

Normal kolonda `UPDATE` satırı commit'e kadar kilitler; 500 işlem tek sıraya girer (500 × 20 ms ≈ 10 sn). `RESERVABLE` kolonda `balance = balance + x` kilit almaz, değişiklik commit anında uygulanır; `CHECK (balance >= 0)` bekleyen rezervasyonlarla birlikte denetlenir. Kasa ve takas gibi her işlemde güncellenen iç hesaplar için uygundur. Yalnız 23ai/26ai'de vardır; 19c'de karşılığı bu hesapları birden çok alt hesaba bölmektir.
