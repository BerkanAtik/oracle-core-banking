"""
Sorgu ölçüm betiği (Aşama 4, performans).

Sabit 6 sorguyu (hesap ekstresi, aylık rapor, şube özeti...) bind değişkenleriyle
çalıştırır; her sorgu için süre, logical/physical read, satır sayısı ve execution
plan kaydeder. Aynı betik şema değişikliklerinden önce ve sonra çalıştırılır
(ör. before / partitioned / compressed); --compare ile sonuçlar yan yana basılır.

Yalnız SELECT çalıştırır, veritabanında hiçbir şeyi değiştirmez.

Çalıştırma (proje klasöründe):
  .venv\\Scripts\\python.exe tests\\perf\\run_benchmarks.py --label before [--runs 5]
  .venv\\Scripts\\python.exe tests\\perf\\run_benchmarks.py --compare before partitioned compressed

Çıktılar:
  benchmarks/results/<label>.json     ölçüm sonuçları
  benchmarks/plans/<label>_Qn.txt     execution plan (ALLSTATS LAST)

Bağlantı şifresi BANKDB_PASSWORD ortam değişkeninden okunur.
Ölçüm için BANKDB'ye v$mystat, v$statname, v$sql, v$session, v$sql_plan ...
okuma yetkisi gerekir (00_setup/02_grant_monitoring.sql).
"""

import argparse
import json
import os
import statistics
import sys
import time
from datetime import datetime
from pathlib import Path

import oracledb

oracledb.defaults.fetch_decimals = True   # NUMBER -> Decimal (float değil)

DSN = "localhost:1521/FREEPDB1"
USER = "bankdb"

ROOT = Path(__file__).resolve().parents[2]
RESULTS_DIR = ROOT / "benchmarks" / "results"
PLANS_DIR = ROOT / "benchmarks" / "plans"

ARRAYSIZE = 1000
SEGMENT_TABLES = ["TXN", "LEDGER_ENTRY"]


def d(y, m, day):
    return datetime(y, m, day)


# Her sorgu: (başlık, SQL, bind'ler). Q6'nın :ref değeri çalışma anında doldurulur.
QUERIES = {
    "Q1": ("Hesap ekstresi (3 ay)", """
        SELECT /*+ gather_plan_statistics */ /* bench:Q1 */
               le.entry_at, t.txn_type, t.description, le.dc_flag, le.amount
          FROM ledger_entry le
          JOIN txn t ON t.txn_id = le.txn_id
         WHERE le.account_id = :acc
           AND le.entry_at >= :d_from
           AND le.entry_at <  :d_to
         ORDER BY le.entry_at""",
           {"acc": 500020, "d_from": d(2026, 8, 1), "d_to": d(2026, 11, 1)}),

    "Q2": ("Aylık işlem raporu (yakın ay)", """
        SELECT /*+ gather_plan_statistics */ /* bench:Q2 */
               txn_type, channel, COUNT(*), SUM(amount)
          FROM txn
         WHERE value_date >= :d_from
           AND value_date <  :d_to
         GROUP BY txn_type, channel
         ORDER BY 1, 2""",
           {"d_from": d(2026, 10, 1), "d_to": d(2026, 11, 1)}),

    "Q3": ("Aylık işlem raporu (eski ay)", """
        SELECT /*+ gather_plan_statistics */ /* bench:Q3 */
               txn_type, channel, COUNT(*), SUM(amount)
          FROM txn
         WHERE value_date >= :d_from
           AND value_date <  :d_to
         GROUP BY txn_type, channel
         ORDER BY 1, 2""",
           {"d_from": d(2025, 6, 1), "d_to": d(2025, 7, 1)}),

    "Q4": ("Şube özeti (1 ay, TRY)", """
        SELECT /*+ gather_plan_statistics */ /* bench:Q4 */
               b.branch_code, b.branch_name,
               SUM(CASE WHEN le.dc_flag = 'C' THEN le.amount ELSE 0 END),
               SUM(CASE WHEN le.dc_flag = 'D' THEN le.amount ELSE 0 END),
               COUNT(*)
          FROM ledger_entry le
          JOIN account a ON a.account_id = le.account_id
          JOIN branch  b ON b.branch_id  = a.branch_id
         WHERE le.entry_at >= :d_from
           AND le.entry_at <  :d_to
           AND le.currency_code = 'TRY'
         GROUP BY b.branch_code, b.branch_name
         ORDER BY 1""",
           {"d_from": d(2026, 10, 1), "d_to": d(2026, 11, 1)}),

    "Q5": ("Kasa günlük hareketi", """
        SELECT /*+ gather_plan_statistics */ /* bench:Q5 */
               dc_flag, COUNT(*), SUM(amount)
          FROM ledger_entry
         WHERE gl_account_id = :gl
           AND entry_at >= :d_from
           AND entry_at <  :d_to
         GROUP BY dc_flag""",
           {"gl": 1, "d_from": d(2026, 10, 15), "d_to": d(2026, 10, 16)}),

    "Q6": ("İşlem referansıyla tek kayıt", """
        SELECT /*+ gather_plan_statistics */ /* bench:Q6 */
               txn_id, amount, status
          FROM txn
         WHERE txn_ref = :ref""",
           {"ref": None}),

    "Q7": ("Şube özeti (gün sonu özetinden)", """
        SELECT /*+ gather_plan_statistics */ /* bench:Q7 */
               b.branch_code, b.branch_name,
               SUM(s.credit_total), SUM(s.debit_total), SUM(s.entry_count)
          FROM branch_daily_summary s
          JOIN branch b ON b.branch_id = s.branch_id
         WHERE s.business_date >= :d_from
           AND s.business_date <  :d_to
           AND s.currency_code = 'TRY'
         GROUP BY b.branch_code, b.branch_name
         ORDER BY 1""",
           {"d_from": d(2026, 10, 1), "d_to": d(2026, 11, 1)}),
}

STAT_SQL = """
    SELECT sn.name, ms.value
      FROM v$mystat ms
      JOIN v$statname sn ON sn.statistic# = ms.statistic#
     WHERE sn.name IN ('session logical reads', 'physical reads')"""

# Desen bind ile verilir; bu sorgunun metninde "bench:Q" geçmediği için kendini yakalamaz.
FIND_CURSOR_SQL = """
    SELECT sql_id, child_number
      FROM v$sql
     WHERE sql_text LIKE :pat
       AND sql_text NOT LIKE '%v$sql%'
     ORDER BY last_active_time DESC
     FETCH FIRST 1 ROWS ONLY"""

PLAN_SQL = """
    SELECT * FROM TABLE(DBMS_XPLAN.DISPLAY_CURSOR(:sql_id, :child,
                        'ALLSTATS LAST +PARTITION +PEEKED_BINDS'))"""

SEGMENT_SQL = """
    SELECT NVL(SUM(bytes), 0) / 1024 / 1024
      FROM user_segments
     WHERE segment_name = :tname"""

INDEX_SEGMENT_SQL = """
    SELECT NVL(SUM(s.bytes), 0) / 1024 / 1024
      FROM user_segments s
      JOIN user_indexes i ON i.index_name = s.segment_name
     WHERE i.table_name = :tname"""


def connect():
    return oracledb.connect(user=USER, password=os.environ["BANKDB_PASSWORD"], dsn=DSN)


def read_stats(cur) -> tuple[int, int]:
    """(logical reads, physical reads) sayaçlarını okur."""
    cur.execute(STAT_SQL)
    values = {name: int(v) for name, v in cur.fetchall()}
    return values["session logical reads"], values["physical reads"]


def stats_overhead(cur) -> int:
    """İki ardışık sayaç okumasının kendi logical read maliyeti (düzeltme için)."""
    diffs = []
    for _ in range(5):
        a, _p = read_stats(cur)
        b, _p = read_stats(cur)
        diffs.append(b - a)
    return int(statistics.median(diffs))


def run_once(cur, sql, binds, overhead):
    """Sorguyu bir kez çalıştırır: (ms, logical, physical, satır sayısı)."""
    lr0, pr0 = read_stats(cur)
    t0 = time.perf_counter()
    cur.execute(sql, binds)
    rows = cur.fetchall()
    elapsed_ms = (time.perf_counter() - t0) * 1000
    lr1, pr1 = read_stats(cur)
    return elapsed_ms, max(lr1 - lr0 - overhead, 0), pr1 - pr0, len(rows)


def get_plan(cur, qid) -> str:
    cur.execute(FIND_CURSOR_SQL, pat=f"%bench:{qid} %")
    row = cur.fetchone()
    if row is None:
        return f"{qid}: v$sql içinde cursor bulunamadı (shared pool'dan düşmüş olabilir)."
    sql_id, child = row
    cur.execute(PLAN_SQL, sql_id=sql_id, child=child)
    return "\n".join(r[0] for r in cur.fetchall())


def get_segments(cur) -> dict:
    out = {}
    for table in SEGMENT_TABLES:
        cur.execute(SEGMENT_SQL, tname=table)
        table_mb = float(cur.fetchone()[0])
        cur.execute(INDEX_SEGMENT_SQL, tname=table)
        index_mb = float(cur.fetchone()[0])
        out[table] = {"table_mb": round(table_mb, 1), "index_mb": round(index_mb, 1)}
    return out


def benchmark(label: str, runs: int):
    conn = connect()
    cur = conn.cursor()
    cur.arraysize = ARRAYSIZE

    try:
        read_stats(cur)
    except oracledb.DatabaseError as exc:
        sys.exit(f"v$mystat okunamadı (yetki eksik olabilir): {exc}")

    overhead = stats_overhead(cur)

    # Q6 için sabit bir işlem referansı al
    cur.execute("SELECT txn_ref FROM txn WHERE txn_id = 5000000")
    ref = cur.fetchone()[0]
    QUERIES["Q6"][2]["ref"] = ref

    RESULTS_DIR.mkdir(parents=True, exist_ok=True)
    PLANS_DIR.mkdir(parents=True, exist_ok=True)

    result = {
        "label": label,
        "measured_at": datetime.now().isoformat(timespec="seconds"),
        "runs": runs,
        "queries": {},
        "segments": {},
    }

    print(f"Etiket: {label}   ölçülen çalıştırma: {runs}   sayaç düzeltmesi: {overhead} LR")
    print(f"{'Sorgu':<5}{'Başlık':<34}{'Satır':>8}{'ms (medyan)':>14}{'Logical':>12}{'Physical':>12}")

    for qid, (title, sql, binds) in QUERIES.items():
        run_once(cur, sql, binds, overhead)          # ısınma (sonuç sayılmaz)
        times, lrs, prs, nrows = [], [], [], 0
        for _ in range(runs):
            ms, lr, pr, nrows = run_once(cur, sql, binds, overhead)
            times.append(ms)
            lrs.append(lr)
            prs.append(pr)

        result["queries"][qid] = {
            "title": title,
            "rows": nrows,
            "elapsed_ms_median": round(statistics.median(times), 2),
            "elapsed_ms_all": [round(t, 2) for t in times],
            "logical_reads_median": int(statistics.median(lrs)),
            "physical_reads_median": int(statistics.median(prs)),
        }
        q = result["queries"][qid]
        print(f"{qid:<5}{title:<34}{q['rows']:>8}{q['elapsed_ms_median']:>14.1f}"
              f"{q['logical_reads_median']:>12}{q['physical_reads_median']:>12}")

        plan = get_plan(cur, qid)
        (PLANS_DIR / f"{label}_{qid}.txt").write_text(plan + "\n", encoding="utf-8")

    result["segments"] = get_segments(cur)
    print()
    for table, s in result["segments"].items():
        print(f"{table:<14} tablo {s['table_mb']:>9.1f} MB   index {s['index_mb']:>9.1f} MB")

    path = RESULTS_DIR / f"{label}.json"
    path.write_text(json.dumps(result, ensure_ascii=False, indent=2), encoding="utf-8")
    print(f"\nKaydedildi: {path}")
    conn.close()


def compare(labels: list[str]):
    """JSON sonuçlarını markdown tablosu olarak basar (veritabanına bağlanmaz)."""
    data = []
    for label in labels:
        path = RESULTS_DIR / f"{label}.json"
        if not path.exists():
            sys.exit(f"Sonuç dosyası yok: {path}")
        data.append(json.loads(path.read_text(encoding="utf-8")))

    head = "| Sorgu |" + "".join(f" {lb} ms | {lb} LR |" for lb in labels)
    sep = "|---|" + "---:|---:|" * len(labels)
    print("### Sorgu süreleri (medyan ms) ve logical reads (LR)\n")
    print(head)
    print(sep)
    for qid, (title, _sql, _binds) in QUERIES.items():
        cells = []
        for r in data:
            q = r["queries"].get(qid)
            if q is None:
                cells.append(" - | - |")
            else:
                cells.append(f" {q['elapsed_ms_median']:.1f} | {q['logical_reads_median']:,} |")
        print(f"| {qid} {title} |" + "".join(cells))

    print("\n### Segment boyutları (MB)\n")
    print("| Tablo / tür |" + "".join(f" {lb} |" for lb in labels))
    print("|---|" + "---:|" * len(labels))
    for table in SEGMENT_TABLES:
        for key, name in (("table_mb", "tablo"), ("index_mb", "index")):
            cells = []
            for r in data:
                seg = r.get("segments", {}).get(table)
                cells.append(f" {seg[key]:,.1f} |" if seg else " - |")
            print(f"| {table} {name} |" + "".join(cells))


def main():
    sys.stdout.reconfigure(encoding="utf-8")
    parser = argparse.ArgumentParser(description="Sorgu ölçüm betiği (yalnız SELECT)")
    parser.add_argument("--label", help="ölçüm etiketi (ör. before, partitioned)")
    parser.add_argument("--runs", type=int, default=5, help="ölçülen çalıştırma sayısı")
    parser.add_argument("--compare", nargs="+", metavar="LABEL",
                        help="kayıtlı etiketleri markdown tablosunda karşılaştır")
    args = parser.parse_args()

    if args.compare:
        compare(args.compare)
    elif args.label:
        benchmark(args.label, args.runs)
    else:
        parser.error("--label ya da --compare gerekli")


if __name__ == "__main__":
    main()
