# =====================================================================
# Aşama 8: veri dosyası kaybı -> RMAN ile geri yükleme (restore) ve kurtarma (recover)
# PowerShell'den çalıştırılır (SYSDBA + BANKDB kullanır):
#   powershell -File 06_recovery/04_datafile_restore_demo.ps1
# Ön koşul: 01_enable_archivelog.sql (ARCHIVELOG + FRA), BANKDB_PASSWORD ortam değişkeni.
#
# Gerçek veriye dokunmaz: ayrı, küçük bir tablespace (RECOVERY_DEMO, 20 MB)
# açılır, yalnız onun dosyası silinir, sonda tablespace kaldırılır.
#
# Senaryo (disk arızası):
#   1. Tablespace + tablo, 1.000 satır
#   2. RMAN ile tablespace yedeği
#   3. Yedekten SONRA 500 satır daha (yalnız redo/arşivde var)
#   4. Veri dosyası offline + diskten silinir
#   5. Sorgu hata verir (ORA-00376 / ORA-01110)
#   6. RMAN: RESTORE (yedekten dosyayı geri koy) + RECOVER (arşivleri uygula)
#   7. Dosya online; 1.500 satırın hepsi yerinde: yedekten sonraki işlemler
#      arşivlerden geri geldi -> kayıp yok (RPO = 0). Geçen süre ~ RTO.
# NOARCHIVELOG'da 6. adımda yalnız RESTORE yapılabilirdi; 500 satır kaybolurdu.
#
# Yeniden çalıştırılabilir: başta eski demo tablespace'i varsa kaldırılır.
# =====================================================================

$ErrorActionPreference = 'Stop'
$env:NLS_LANG   = 'AMERICAN_AMERICA.AL32UTF8'
$env:ORACLE_SID = 'FREE'
if (-not $env:BANKDB_PASSWORD) { throw 'BANKDB_PASSWORD ortam değişkeni tanımlı değil.' }

$df  = 'C:\app\berka\product\26ai\oradata\FREE\FREEPDB1\RECOVERY_DEMO01.DBF'
$tmp = Join-Path $env:TEMP 'recovery_demo'
New-Item -ItemType Directory -Force $tmp | Out-Null

# sqlplus'a geçici .sql dosyasıyla komut verir. Dosya BOM'suz UTF-8 yazılır:
# Out-File -Encoding utf8 (PowerShell 5.1) başa BOM koyar, sqlplus onu komut sanar.
function Invoke-DemoSql([string]$Connect, [string]$Sql) {
    $f = Join-Path $tmp ('s' + [guid]::NewGuid().ToString('N') + '.sql')
    [IO.File]::WriteAllText($f, "`nSET FEEDBACK OFF PAGESIZE 50 LINESIZE 200 HEADING ON`n$Sql`nEXIT", (New-Object Text.UTF8Encoding $false))
    $out = & sqlplus -S -L $Connect "@$f"
    Remove-Item $f
    $out | Where-Object { $_.Trim() -ne '' } | ForEach-Object { "   $_" }
}
function Invoke-SysPdbSql([string]$Sql) {
    Invoke-DemoSql '/ as sysdba' "ALTER SESSION SET CONTAINER = FREEPDB1;`n$Sql"
}
function Invoke-BankSql([string]$Sql) {
    Invoke-DemoSql "bankdb/$($env:BANKDB_PASSWORD)@localhost:1521/FREEPDB1" $Sql
}
function Invoke-DemoRman([string]$Cmd) {
    $f = Join-Path $tmp ('r' + [guid]::NewGuid().ToString('N') + '.rman')
    [IO.File]::WriteAllText($f, $Cmd, (New-Object Text.UTF8Encoding $false))
    $out = & rman target / "cmdfile='$f'"
    Remove-Item $f
    $out | Select-String -Pattern 'Starting|Finished|restor|recover|archived log|media recovery|RMAN-|ORA-|channel ORA_DISK_1: (starting|backup set complete|restore complete)' |
        ForEach-Object { "   $($_.Line.Trim())" }
}

Write-Output '== 1) Demo tablespace ve 1.000 satır'
Invoke-SysPdbSql @"
BEGIN
    EXECUTE IMMEDIATE 'DROP TABLESPACE recovery_demo INCLUDING CONTENTS AND DATAFILES';
EXCEPTION WHEN OTHERS THEN IF SQLCODE <> -959 THEN RAISE; END IF;
END;
/
CREATE TABLESPACE recovery_demo DATAFILE '$df' SIZE 20M;
ALTER USER bankdb QUOTA UNLIMITED ON recovery_demo;
"@
Invoke-BankSql @"
CREATE TABLE recovery_demo_txn (id NUMBER PRIMARY KEY, phase VARCHAR2(20), created_at TIMESTAMP DEFAULT SYSTIMESTAMP)
    TABLESPACE recovery_demo;
INSERT INTO recovery_demo_txn (id, phase) SELECT LEVEL, 'yedekten önce' FROM dual CONNECT BY LEVEL <= 1000;
COMMIT;
SELECT phase, COUNT(*) adet FROM recovery_demo_txn GROUP BY phase;
"@

Write-Output '== 2) RMAN: tablespace yedeği'
Invoke-DemoRman "BACKUP TABLESPACE FREEPDB1:RECOVERY_DEMO TAG 'DEMO_TS';"

Write-Output '== 3) Yedekten sonra 500 satır (yalnız redo/arşivde)'
Invoke-BankSql @"
INSERT INTO recovery_demo_txn (id, phase) SELECT 1000 + LEVEL, 'yedekten sonra' FROM dual CONNECT BY LEVEL <= 500;
COMMIT;
SELECT phase, COUNT(*) adet FROM recovery_demo_txn GROUP BY phase ORDER BY phase;
"@
# Değişiklik içeren redo log'u arşive yazdır (kurtarma arşivden yapılsın)
Invoke-DemoSql '/ as sysdba' 'ALTER SYSTEM ARCHIVE LOG CURRENT;'

Write-Output '== 4) Disk arızası: dosya offline + diskten siliniyor'
Invoke-SysPdbSql "ALTER DATABASE DATAFILE '$df' OFFLINE;"
Remove-Item -LiteralPath $df
Write-Output "   silindi: $df -> var mı: $(Test-Path -LiteralPath $df)"

Write-Output '== 5) Tabloyu okuma denemesi (hata beklenir)'
Invoke-BankSql 'SELECT COUNT(*) FROM recovery_demo_txn;'

Write-Output '== 6) RMAN: RESTORE + RECOVER'
$sw = [System.Diagnostics.Stopwatch]::StartNew()
Invoke-DemoRman @"
RESTORE DATAFILE '$df';
RECOVER DATAFILE '$df';
"@
Invoke-SysPdbSql "ALTER DATABASE DATAFILE '$df' ONLINE;"
$sw.Stop()
Write-Output ("   geri yükleme + kurtarma + online: {0:N1} sn" -f $sw.Elapsed.TotalSeconds)

Write-Output '== 7) Sonuç: 1.500 satırın hepsi yerinde olmalı'
Invoke-BankSql 'SELECT phase, COUNT(*) adet FROM recovery_demo_txn GROUP BY phase ORDER BY phase;'

Write-Output '== Temizlik: demo tablespace kaldırılıyor'
# Kota kaydı tablespace ile birlikte kalkar
Invoke-SysPdbSql 'DROP TABLESPACE recovery_demo INCLUDING CONTENTS AND DATAFILES;'
Remove-Item -Recurse -Force $tmp
Write-Output '== Bitti'
