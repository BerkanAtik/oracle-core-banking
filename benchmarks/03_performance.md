# Performans: partition, sıkıştırma, gün sonu özeti

Oracle 26ai Free (2 CPU, 2 GB RAM), ~1,5M hesap, ~9,6M işlem (`TXN`), ~19,1M muhasebe satırı (`LEDGER_ENTRY`), 2026-11-27.

## Yöntem

[tests/perf/run_benchmarks.py](../tests/perf/run_benchmarks.py) yedi sorguyu bind değişkenleriyle çalıştırır. Her sorgu önce bir kez ısınmak için, sonra 5 kez ölçülerek çalışır.

- **Süre:** 5 ölçümün ortancası (medyan).
- **Logical reads (LR):** okunan blok sayısı, `v$mystat` farkından. Süre makinenin o anki yüküne göre oynar (Q4 aynı planla 650–1016 ms arası ölçüldü). LR aynı planda her seferinde aynı çıkar. Karşılaştırmada asıl ölçüt LR'dir.
- **Plan:** gerçek çalışma planı, `DBMS_XPLAN.DISPLAY_CURSOR(..., 'ALLSTATS LAST +PARTITION')` ile. Bu çıktıda optimizer'ın satır tahmini (E-Rows) ile gerçekte okunan satır sayısı (A-Rows) yan yana görünür.

Ham sonuçlar [results/](results/) klasöründe, her adımın planları [plans/](plans/) klasöründedir.

| Sorgu | Ne yapar | Kim kullanır |
|---|---|---|
| Q1 | Bir hesabın 3 aylık hareketleri | İnternet şubesi, hesap ekstresi |
| Q2 | Yakın bir ayın işlem türü raporu | Operasyon |
| Q3 | 1,5 yıl önceki bir ayın aynı raporu | Denetim, geçmişe dönük sorgu |
| Q4 | Bir ayda şube başına TRY alacak/borç toplamı | Şube performans raporu |
| Q5 | Kasa iç hesabının tek günlük hareketi | Gün sonu kasa mutabakatı |
| Q6 | İşlem referansıyla tek kayıt | Müşteri şikâyeti, çağrı merkezi |
| Q7 | Q4'ün aynısı, gün sonu özet tablosundan | Şube performans raporu |

## Adımlar

| Adım | Dosya |
|---|---|
| Başlangıç: bölünmemiş tablolar | [01_schema/01_tables.sql](../01_schema/01_tables.sql) |
| 1. Aylık partition (canlı tabloda, `ONLINE`) | [01_schema/02_partitioning.sql](../01_schema/02_partitioning.sql) |
| 2. Eski ayları sıkıştırma | [01_schema/03_compress_old_partitions.sql](../01_schema/03_compress_old_partitions.sql) |
| 3. Global index'leri yeniden kurma | [01_schema/04_rebuild_global_indexes.sql](../01_schema/04_rebuild_global_indexes.sql) |
| 4. Gün sonu özeti | [01_schema/05_branch_daily_summary.sql](../01_schema/05_branch_daily_summary.sql), [02_plsql/03_eod_pkg.sql](../02_plsql/03_eod_pkg.sql), [02_plsql/04_eod_job_and_backfill.sql](../02_plsql/04_eod_job_and_backfill.sql) |

## Sonuçlar

| Sorgu | Başlangıç ms | Başlangıç LR | Partition ms | Partition LR | Sıkıştırma ms | Sıkıştırma LR | Son durum ms | Son durum LR |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| Q1 Hesap ekstresi | 0,2 | 79 | 0,4 | 85 | 0,2 | 85 | 0,4 | 85 |
| Q2 Yakın ay raporu | 489,9 | 117.676 | 78,7 | 5.678 | 52,8 | 5.678 | 59,6 | 5.678 |
| Q3 Eski ay raporu | 472,5 | 117.676 | 59,4 | 5.089 | 63,3 | **2.101** | 69,4 | 2.101 |
| Q4 Şube özeti (canlı) | 1.458,7 | 120.952 | 1.015,7 | 18.362 | 906,3 | 18.362 | 785,6 | 18.362 |
| Q5 Kasa günlük hareketi | 520,3 | 107.740 | **0,5** | **102** | 0,7 | 102 | 1,1 | 102 |
| Q6 Referansla tek kayıt | 0,2 | 4 | 0,1 | 4 | 0,1 | 4 | 0,2 | 4 |
| Q7 Şube özeti (özetten) | – | – | – | – | – | – | **0,8** | **31** |

"Son durum", 3. ve 4. adımlardan sonraki ölçümdür.

| Segment (MB) | Başlangıç | Partition | Sıkıştırma | Son durum |
|---|---:|---:|---:|---:|
| TXN tablo | 924 | 952 | **437** | 437 |
| TXN index | 412 | 543 | 543 | 544 |
| LEDGER_ENTRY tablo | 858 | 863 | **577** | 577 |
| LEDGER_ENTRY index | 1.378 | 1.803 | 2.216 | **1.806** |

Özet: aylık raporlar 117 bin bloktan 2–6 bin bloğa, kasa sorgusu 108 bin bloktan 102 bloğa indi. Şube raporu, gün sonu özetinden okununca 121 bin blok yerine 31 blokla bitiyor. Tablolar %33–53 küçüldü. Tek tek kayıt okuyan Q1 ve Q6 kötüleşmedi.

## Kararlar ve gerekçeleri

### 1. Aylık interval partition

- `TXN` tablosu valör tarihine (`value_date`), `LEDGER_ENTRY` tablosu kayıt zamanına (`entry_at`) göre aylık bölündü (`INTERVAL (NUMTOYMINTERVAL(1,'MONTH'))`). Bankada raporlar, kapanışlar ve arşivleme ay ay yürür. Interval partition'da yeni ayın partition'ı ilk kayıt geldiğinde kendiliğinden açılır, elle partition eklemek gerekmez.
- Dolu tablolar `ALTER TABLE ... MODIFY PARTITION BY ... ONLINE` ile çevrildi. Çevirme sırasında tabloya yazma sürer, havale durmaz.
- Partition'lar aya göre adlandırıldı (`P_2026_10`). Oracle'ın verdiği `SYS_P1234` gibi adlar bakım işinde hangi ayın hangisi olduğunu göstermez.
- **Etki:** Q2, Q3 ve Q5'in planında `PARTITION RANGE ITERATOR` adımı görünüyor ve Pstart/Pstop sütunu `KEY` diyor. Bu, okunacak partition'ın sorgu anında bind değerinden bulunduğu anlamına gelir (*partition pruning*). Sorgu 25 ayın yerine yalnız bir ayı okur. Başlangıçta Q2 her çalıştırmada 117 bin bloğu diskten okuyordu, çünkü Oracle büyük tabloyu baştan sona okurken bloklarını belleğe almaz (*direct path read*). Bir aylık partition küçük olduğu için bellekte kalıyor, diskten okuma 0'a indi.

### 2. Hangi index global, hangisi local

| Index | Tür | Neden |
|---|---|---|
| `TXN_PK`, `TXN_REF_UK`, `TXN_REVERSAL_UK`, `LEDGER_ENTRY_PK` | Global | Tekil (unique) index. Local yapılırsa her partition'ın index parçası ayrı olur ve tekilliği yalnız kendi ayı içinde denetler. Oracle bu yüzden partition kolonunu içermeyen tekil index'in local olmasına izin vermez. |
| `LEDGER_TXN_IX` (txn_id) | Global | "Bu işlemin muhasebe satırları" sorgusunda tarih yoktur. Index local olsaydı 25 partition'ın her birine ayrı bakmak gerekirdi. |
| `LEDGER_ACCOUNT_IX` (account_id, entry_at) | Local | Ekstre sorgusunda tarih her zaman vardır. Eski ay sıkıştırılırken ya da arşivlenirken yalnız o ayın index parçası etkilenir. |
| `LEDGER_GL_IX` (gl_account_id, entry_at) | Local | Eskiden yalnız `gl_account_id` üzerindeydi. Bu yüzden Q5 kasa hesabının iki yıllık hareketini taramak zorundaydı. Tarihin eklenmesiyle Q5 tek günün satırlarına doğrudan gidiyor: 107.740 bloktan 102 bloğa. |

**Bedeli:**

- Q1'in okuduğu blok 79'dan 85'e çıktı. Local index'te 3 aylık aralık için 3 ayrı index parçasına bakılıyor; tek bir global index'te bu tek arama olurdu. 6 blokluk fark, eski ayların sıkıştırılabilmesi ve arşivlenebilmesi için kabul edildi.
- Global index'ler bölünmüş tabloda satır adresini (ROWID) daha uzun tutar, çünkü adres satırın hangi partition'da olduğunu da içerir (6 yerine 10 bayt). TXN index'lerinin 412 MB'tan 543 MB'a çıkmasının sebebi bu. Yeniden kurduktan sonra da küçülmediği için bunun bir şişme olmadığı anlaşılıyor.
- Bilinen bir maliyet var. Oracle, kolonlarının **hepsi** NULL olan satırı index'e koymaz. Eski tek kolonlu `LEDGER_GL_IX`'te `gl_account_id` NULL olan müşteri satırları dışarıda kalıyordu. Yeni iki kolonlu index'te `entry_at` hep dolu olduğu için bu satırlar da index'e giriyor: 9,0M satır yerine 19,1M satır. `LEDGER_ACCOUNT_IX`'te de aynı durum var (10,1M yerine 19,1M). Bu girişleri dışarıda bırakmanın tek yolu, index'i ve onu kullanan bütün sorguları özel bir ifadeyle (fonksiyon tabanlı index) yazmaktır. Bu yazım karmaşası, yaklaşık 450 MB'lık yere değer görülmedi.

### 3. Eski ayları sıkıştırma

- İçinde bulunulan ay ve önceki iki ay sıkıştırılmaz, çünkü bu aylara düzeltme ya da ters kayıt gelebilir. Daha eski 23'er ay `ALTER TABLE ... MOVE PARTITION ... ROW STORE COMPRESS BASIC UPDATE INDEXES` ile yeniden yazıldı.
- `BASIC` sıkıştırma Enterprise Edition'a dahildir, ek lisans gerektirmez. `ADVANCED` sıkıştırma ayrı lisanslıdır ve sürekli güncellenen veri içindir. Kapanmış bir aya güncelleme gelmediği için `BASIC` yeterli.
- **Etki:** TXN 952 MB'tan 437 MB'a (%54), LEDGER_ENTRY 863 MB'tan 577 MB'a (%33) indi. Eski ayı okuyan Q3 5.089 bloktan 2.101 bloğa düştü. Sıkıştırmanın açmaya harcadığı işlemci süresi ölçülebilir bir yavaşlama yaratmadı.

### 4. Sıkıştırma global index'i şişirdi, yeniden kuruldu

`MOVE` satırların fiziksel adresini değiştirir. `UPDATE INDEXES` seçeneği, global index'teki eski adresi siler ve yenisini ekler. Silinen girişlerin yeri blokta boş kalır. Sıkıştırmadan sonra `LEDGER_TXN_IX` 853 MB'a çıktı. `ALTER INDEX ... REBUILD ONLINE` ile yeniden kurulunca 440 MB'a indi; LEDGER_ENTRY index'lerinin toplamı da 2.216 MB'tan 1.806 MB'a düştü. Local index'lerde bu sorun olmaz, çünkü taşınan partition'ın index parçası baştan kurulur. Kural: **toplu MOVE işleminden sonra global index'ler yeniden kurulur.**

### 5. Şube raporu için gün sonu özeti

Partition'dan sonra Q4 hâlâ yaklaşık 0,8–1 sn sürüyordu. Planı:

```
| Operation                  | Name         | A-Rows | Buffers | Reads |
| HASH JOIN                  |              |   477K |  18356  | 13202 |
|  TABLE ACCESS FULL         | ACCOUNT      |  1500K |  13205  | 13202 |
|  PARTITION RANGE ITERATOR  |              |   477K |   5151  |     0 |
|   TABLE ACCESS FULL        | LEDGER_ENTRY |   477K |   5151  |     0 |
```

LEDGER_ENTRY tarafı artık yalnız Ekim'i okuyor. Kalan yük iki yerde:

- Şubeyi bulmak için 1,5M hesabın hepsi okunuyor ve her çalıştırmada diskten okunuyor (*direct path read*).
- Süre asıl, 477 bin hareketin 1,5M hesapla eşleştirilmesinde (*hash join*) geçiyor.

Bunu daha fazla index ile çözmek mümkün değil, çünkü sorgu ayın bütün hareketlerini toplamak zorunda.

Bankalardaki çözüm uygulandı: **gün sonu (end-of-day) özeti.**

- `EOD_PKG.CLOSE_DAY(gün)` kapanan günün şube ve döviz bazındaki toplamlarını `BRANCH_DAILY_SUMMARY` tablosuna yazar. `EOD_CLOSE_DAY_JOB` adlı scheduler işi bunu her gece 00:30'da bir önceki gün için çalıştırır. Geçmiş 756 gün yaklaşık 3 dakikada dolduruldu.
- **Tekrar çalıştırılabilir (idempotent):** önce o günün özeti silinir, sonra yeniden yazılır. Yarıda kalan bir gün sorunsuzca yeniden kapatılabilir. Bugün kapatılamaz, çünkü gün bitmedi.
- **İş kaydı:** her çalışma `EOD_RUN_LOG` tablosuna yazılır (başlangıç, bitiş, durum, satır sayısı, hata). Hata kaydı ayrı bir işlemde (*autonomous transaction*) yazılır. Böylece asıl iş geri alınsa da kayıt kalır.
- **Mutabakat:** `EOD_PKG.RECONCILE_DAY(gün)`, özeti canlı tablodan yeniden hesaplananla karşılaştırır. Kurulumda son 3 gün ve Ekim ayının tamamı karşılaştırıldı: fark 0. Q4 ve Q7'nin sonuçları da birebir aynı.
- **Neden materialized view değil:** kendini anında güncelleyen (*fast refresh*) bir materialized view için `LEDGER_ENTRY` üzerinde bir değişiklik günlüğü (*materialized view log*) gerekir. Bu da her havaleye fazladan bir yazma ekler. Gün sonu işi havaleye dokunmaz.
- **Özetin anlamı:** kapanmış bir günün rakamı sonradan değişmez. Bir hesap başka şubeye taşınırsa eski günler eski şubede kalır. Muhasebede istenen de budur. İçinde bulunulan günün rakamı için canlı sorgu kullanılır.
- **Tablo türü:** özet tablo, verinin doğrudan birincil anahtarın (PK) B-tree'sinde tutulduğu bir tablo (*index-organized table*). PK'nin ilk kolonu tarih olduğu için bir aylık rapor, ardışık birkaç bloğu okuyarak biter.

**Sonuç:** Q7, Q4'ün verdiği raporun aynısını **0,8 ms ve 31 blokla** veriyor. Q4 785–1016 ms sürüyor ve 18.362 blok okuyor.

**Ölçerken çıkan ders: istatistik.** Toplu doldurmadan hemen sonra Q7 31 yerine 635 blok okuyordu. Plan, aralık okuması (*INDEX RANGE SCAN*) yerine bütün tabloyu tarıyordu (*INDEX FAST FULL SCAN*). Sebep, yeni tabloda optimizer istatistiğinin hiç olmamasıydı. İstatistik toplandıktan sonra da plan hemen değişmedi. Oracle, istatistik değişince eski planları hemen atmaz, zamana yayarak geçersiz kılar (`AUTO_INVALIDATE`). Bu yüzden istatistik `no_invalidate => FALSE` ile yeniden toplandı. Ondan sonra satır tahmini (E-Rows 873) gerçeğe (A-Rows 870) oturdu ve plan aralık okumasına döndü. Doldurma betiğine istatistik adımı eklendi.
