# Bilgisayarı kapatmadan önce Oracle'ı düzgün kapatır.
# Windows kapanırken servis bazen zaman aşımına uğrar; o zaman bir sonraki
# açılışta crash recovery gerekir. SHUTDOWN IMMEDIATE açık işlemleri geri
# alır ve dosyaları tutarlı kapatır.
#   powershell -File 00_setup/stop_oracle.ps1

$ErrorActionPreference = 'Stop'
$env:ORACLE_SID = 'FREE'
$sql = Join-Path $env:TEMP 'oracle_shutdown.sql'
"`nSHUTDOWN IMMEDIATE`nEXIT" | Out-File -Encoding ascii $sql
sqlplus -S -L "/ as sysdba" "@$sql"
Remove-Item $sql
Stop-Service OracleServiceFREE
Stop-Service OracleOraDB23Home1TNSListener
Get-Service OracleServiceFREE, OracleOraDB23Home1TNSListener | Select-Object Name, Status
