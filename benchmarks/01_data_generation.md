# Veri üretimi ölçümü

`EXEC generate_data;` — Oracle 26ai Free (2 CPU, 2 GB RAM), tek oturum, 2026-11-27.

## Sonuç

| | Satır |
|---|---|
| Müşteri | 1.000.000 |
| Hesap | 1.500.346 |
| İşlem (TXN) | 9.552.490 |
| Muhasebe satırı (LEDGER_ENTRY) | 19.104.980 |

| Adım | Süre |
|---|---|
| Müşteriler | 31 sn |
| Hesaplar | 25 sn |
| İşlemler (24 ay, ay başına 6-11 sn) | 194 sn |
| Bakiyeleri defterden hesaplama (MERGE) | 19 sn |
| FK'leri açma (tüm satırların doğrulanması) | 23 sn |
| Optimizer istatistikleri | 36 sn |
| **Toplam** | **5 dk 28 sn** |

Disk: toplam 3,9 GB (LEDGER_ENTRY 2,2 GB, TXN 1,3 GB, ACCOUNT 237 MB, CUSTOMER 158 MB; index'ler dahil).

## İşlem dağılımı

| Tür | Adet | Ortalama tutar |
|---|---|---|
| CARD | 2.363.512 | 6.503,08 |
| DEPOSIT | 1.455.310 | 31.965,44 |
| BILL | 1.283.892 | 2.476,49 |
| SALARY | 1.080.864 | 47.007,99 |
| FEE | 1.080.864 | 4,90 |
| INTEREST | 928.226 | 2.726,39 |
| WITHDRAW | 820.325 | 1.728,14 |
| TRANSFER | 539.497 | 7.050,08 |

## Doğrulama

- TCKN algoritmasına uymayan kimlik no: 0
- IBAN mod-97 kontrolü tutmayan hesap: 0
- 24 ay içinde herhangi bir anda eksi bakiyeye düşen hesap: 0
- [tests/02_ledger_checks.sql](../tests/02_ledger_checks.sql): 4 kontrolün hepsi temiz; her para biriminde borç = alacak

## Neden hızlı

- **Direct-path insert** (`INSERT /*+ APPEND */`): satırlar buffer cache'e uğramadan doğrudan yeni bloklara yazılır, tablo için undo üretilmez.
- **FK'ler yükleme sırasında kapalı**: açık FK varken Oracle direct-path'i sessizce normal insert'e çevirir. Sonda `ENABLE` tüm satırları tek seferde doğrular.
- **Tek geçişte iki tablo**: `INSERT ALL` aynı SELECT'ten TXN başlığını ve iki LEDGER_ENTRY satırını birlikte yazar.
- **Satır satır değil küme halinde**: döngü yalnız ay başına (24 tur); her tur tek SQL cümlesi.
